BEGIN;
-- Mixed legacy opening: no historical movement rewritten, no fictional receipt.
CREATE TABLE retail.legacy_opening_group (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,product_id uuid NOT NULL,actor_id uuid NOT NULL,
 quantity bigint NOT NULL CHECK(quantity>0),cost_minor bigint NOT NULL CHECK(cost_minor>=0),observed_version bigint NOT NULL CHECK(observed_version>=0),
 reference text NOT NULL CHECK(length(btrim(reference)) BETWEEN 1 AND 100),reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),UNIQUE(tenant_id,store_id,product_id),UNIQUE(tenant_id,store_id,id,product_id),
 FOREIGN KEY(tenant_id,store_id,product_id) REFERENCES retail.stock_value(tenant_id,store_id,product_id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE TABLE retail.legacy_opening_item (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,group_id uuid NOT NULL,product_id uuid NOT NULL,
 quantity bigint NOT NULL CHECK(quantity>0),cost_minor bigint NOT NULL CHECK(cost_minor>=0),
 batch text NOT NULL CHECK(length(btrim(batch)) BETWEEN 1 AND 100),expires_on date,
 evidence_reference text NOT NULL CHECK(length(btrim(evidence_reference)) BETWEEN 1 AND 100),
 PRIMARY KEY(tenant_id,store_id,id),UNIQUE(tenant_id,store_id,id,product_id),
 FOREIGN KEY(tenant_id,store_id,group_id,product_id) REFERENCES retail.legacy_opening_group(tenant_id,store_id,id,product_id)
);
ALTER TABLE retail.stock_lot_origin ADD COLUMN mixed_opening_id uuid;
ALTER TABLE retail.stock_lot_origin ADD CONSTRAINT stock_lot_origin_mixed_fk
 FOREIGN KEY(tenant_id,store_id,mixed_opening_id,product_id) REFERENCES retail.legacy_opening_item(tenant_id,store_id,id,product_id);
-- Validate equivalent provenance invariant with the additional origin before replacing the old one.
ALTER TABLE retail.stock_lot_origin ADD CONSTRAINT stock_lot_origin_exactly_one
 CHECK(num_nonnulls(receipt_id,opening_id,transfer_id,mixed_opening_id)=1 AND id=coalesce(receipt_id,opening_id,transfer_id,mixed_opening_id));
ALTER TABLE retail.stock_lot_origin DROP CONSTRAINT stock_lot_origin_check;
DO $$ DECLARE t text; BEGIN
 FOREACH t IN ARRAY ARRAY['legacy_opening_group','legacy_opening_item'] LOOP
 EXECUTE format('CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.%I FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 EXECUTE format('CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.%I FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 END LOOP;
END $$;
CREATE OR REPLACE FUNCTION retail.api_supply_command(p_hash text,p_request uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; old retail.admin_command; result jsonb; pid uuid; oid uuid; sid uuid; cid uuid;
 b retail.stock_balance; pl retail.purchase_line; unit retail.base_unit; ver bigint; qty bigint;
 price bigint; cost bigint; expiry date; line jsonb; active_product boolean; imported jsonb:='[]'::jsonb; code_row jsonb; scaled numeric; aggregate_cost numeric; divisor bigint; factor retail.purchase_conversion; due date; terms_version bigint; original_terms retail.purchase_credit_terms; target uuid; src_lot retail.stock_lot; source_value retail.stock_value;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SUPPLY_ADMIN_REQUIRED'; END IF;
 IF p_request IS NULL OR p_action IS NULL OR p_input IS NULL OR jsonb_typeof(p_input)<>'object' THEN
   RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLY_COMMAND';
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('supply:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 SELECT * INTO old FROM retail.admin_command WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 IF FOUND THEN
   IF ROW(old.actor_id,old.action,old.input) IS DISTINCT FROM ROW(a.staff_id,p_action,p_input) THEN
     RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT';
   END IF; RETURN old.result;
 END IF;
 CASE p_action
 WHEN 'weight-label-profile' THEN
   INSERT INTO retail.weight_label_profile VALUES(a.tenant_id,a.store_id,p_input->>'prefix',a.staff_id);
   result:=jsonb_build_object('id',p_request);
 WHEN 'conversion-version' THEN
   sid:=(p_input->>'supplierId')::uuid;pid:=(p_input->>'productId')::uuid;
   PERFORM 1 FROM retail.supplier WHERE tenant_id=a.tenant_id AND id=sid FOR UPDATE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLIER_UNAVAILABLE'; END IF;
   SELECT coalesce(max(version),0) INTO ver FROM retail.purchase_conversion WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND supplier_id=sid AND product_id=pid AND source_unit=p_input->>'sourceUnit';
   IF ver IS DISTINCT FROM (p_input->>'expectedVersion')::bigint THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='STALE_CONVERSION'; END IF;
   INSERT INTO retail.purchase_conversion VALUES(a.tenant_id,a.store_id,sid,pid,p_input->>'sourceUnit',ver+1,(p_input->>'numerator')::bigint,(p_input->>'denominator')::bigint,a.staff_id);
   result:=jsonb_build_object('id',pid,'version',(ver+1)::text);
 WHEN 'credit-terms-amend' THEN
   oid:=(p_input->>'orderId')::uuid;due:=(p_input->>'dueDate')::date;
   PERFORM 1 FROM retail.purchase_order WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=oid AND due>=(created_at AT TIME ZONE 'America/Bogota')::date FOR UPDATE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PURCHASE_UNAVAILABLE'; END IF;
   SELECT * INTO original_terms FROM retail.purchase_credit_terms WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CREDIT_TERMS_REQUIRED'; END IF;
   SELECT coalesce(max(version),1) INTO terms_version FROM retail.purchase_credit_terms_amendment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid;
   IF terms_version IS DISTINCT FROM (p_input->>'expectedVersion')::bigint THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='STALE_CREDIT_TERMS'; END IF;
   INSERT INTO retail.purchase_credit_terms_amendment(tenant_id,store_id,order_id,version,id,actor_id,due_date,reference,reason)
   VALUES(a.tenant_id,a.store_id,oid,terms_version+1,p_request,a.staff_id,due,p_input->>'reference',p_input->>'reason');
   result:=jsonb_build_object('id',oid,'version',(terms_version+1)::text);
 WHEN 'credit-terms' THEN
   oid:=(p_input->>'orderId')::uuid;due:=(p_input->>'dueDate')::date;
   PERFORM 1 FROM retail.purchase_order WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=oid AND due>=(created_at AT TIME ZONE 'America/Bogota')::date FOR UPDATE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PURCHASE_UNAVAILABLE'; END IF;
   INSERT INTO retail.purchase_credit_terms VALUES(a.tenant_id,a.store_id,oid,a.staff_id,due,p_input->>'reference');
   result:=jsonb_build_object('id',oid);
 WHEN 'catalog-import' THEN
   IF jsonb_typeof(p_input->'rows') IS DISTINCT FROM 'array' OR jsonb_array_length(p_input->'rows') NOT BETWEEN 1 AND 50 THEN
     RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLY_COMMAND';
   END IF;
   -- A single transaction; no opening stock is invented by import.
   FOR line IN SELECT value FROM jsonb_array_elements(p_input->'rows') ORDER BY value->>'sku' LOOP
    IF jsonb_typeof(line) IS DISTINCT FROM 'object'
    OR NOT (line ?& ARRAY['productId','categoryId','sku','name','unit','priceMinor','minimum','maximum','codes'])
    OR (line-ARRAY['productId','categoryId','sku','name','unit','priceMinor','minimum','maximum','codes'])<>'{}'::jsonb
    OR jsonb_typeof(line->'codes') IS DISTINCT FROM 'array' OR jsonb_array_length(line->'codes')>5
    THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLY_COMMAND'; END IF;
    pid:=(line->>'productId')::uuid;cid:=(line->>'categoryId')::uuid;
    INSERT INTO retail.product(tenant_id,id,sku,name,base_unit,category_id)
      VALUES(a.tenant_id,pid,line->>'sku',line->>'name',(line->>'unit')::retail.base_unit,cid);
    INSERT INTO retail.product_price(tenant_id,store_id,product_id,version,price_minor)
      VALUES(a.tenant_id,a.store_id,pid,1,(line->>'priceMinor')::bigint);
    INSERT INTO retail.current_price VALUES(a.tenant_id,a.store_id,pid,1);
    INSERT INTO retail.stock_balance(tenant_id,store_id,product_id) VALUES(a.tenant_id,a.store_id,pid);
    INSERT INTO retail.stock_value(tenant_id,store_id,product_id,minimum,maximum)
      VALUES(a.tenant_id,a.store_id,pid,(line->>'minimum')::bigint,(line->>'maximum')::bigint);
    FOR code_row IN SELECT value FROM jsonb_array_elements(line->'codes') ORDER BY value->>'code' LOOP
      INSERT INTO retail.product_code VALUES(a.tenant_id,pid,code_row->>'code',code_row->>'kind');
    END LOOP;
    imported:=imported||jsonb_build_array(pid);
   END LOOP;
   result:=jsonb_build_object('id',p_request,'importedIds',imported);
 WHEN 'cancel-pending-purchase' THEN
   oid:=(p_input->>'orderId')::uuid;
   -- Serialize against every line receipt in stable order.
   PERFORM 1 FROM retail.purchase_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid ORDER BY product_id FOR UPDATE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PURCHASE_UNAVAILABLE'; END IF;
   IF EXISTS(SELECT 1 FROM retail.purchase_cancellation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid)
   OR NOT EXISTS(SELECT 1 FROM retail.purchase_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid AND received<ordered) THEN
     RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='PURCHASE_NOT_CANCELLABLE';
   END IF;
   INSERT INTO retail.purchase_cancellation(tenant_id,store_id,order_id,request_id,actor_id,reason)
     VALUES(a.tenant_id,a.store_id,oid,p_request,a.staff_id,p_input->>'reason');
   result:=jsonb_build_object('id',oid,'status','CANCELLED_PENDING');
 WHEN 'category' THEN
   INSERT INTO retail.category VALUES(a.tenant_id,p_request,p_input->>'name');
   result:=jsonb_build_object('id',p_request);
 WHEN 'supplier' THEN
   INSERT INTO retail.supplier(tenant_id,id,name) VALUES(a.tenant_id,p_request,p_input->>'name');
   result:=jsonb_build_object('id',p_request);
 WHEN 'product' THEN
   cid:=(p_input->>'categoryId')::uuid;
   INSERT INTO retail.product(tenant_id,id,sku,name,base_unit,category_id)
   VALUES(a.tenant_id,p_request,p_input->>'sku',p_input->>'name',(p_input->>'unit')::retail.base_unit,cid);
   result:=jsonb_build_object('id',p_request);
 WHEN 'product-update' THEN
   pid:=(p_input->>'productId')::uuid;cid:=(p_input->>'categoryId')::uuid;
   UPDATE retail.product SET name=p_input->>'name',category_id=cid,active=(p_input->>'active')::boolean WHERE tenant_id=a.tenant_id AND id=pid;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLY_PRODUCT_UNAVAILABLE'; END IF;
   result:=jsonb_build_object('id',pid);
 WHEN 'code' THEN
   pid:=(p_input->>'productId')::uuid;
   INSERT INTO retail.product_code VALUES(a.tenant_id,pid,p_input->>'code',p_input->>'kind');
   result:=jsonb_build_object('id',pid);
 WHEN 'price' THEN
   pid:=(p_input->>'productId')::uuid; price:=(p_input->>'priceMinor')::bigint;
   SELECT active INTO active_product FROM retail.product WHERE tenant_id=a.tenant_id AND id=pid FOR UPDATE;
   IF NOT FOUND OR NOT active_product THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLY_PRODUCT_UNAVAILABLE'; END IF;
   SELECT version INTO ver FROM retail.current_price WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid;
   ver:=coalesce(ver,0);
   IF ver IS DISTINCT FROM (p_input->>'expectedVersion')::bigint THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='STALE_PRICE'; END IF;
   ver:=ver+1;
   INSERT INTO retail.product_price(tenant_id,store_id,product_id,version,price_minor) VALUES(a.tenant_id,a.store_id,pid,ver,price);
   INSERT INTO retail.current_price VALUES(a.tenant_id,a.store_id,pid,ver)
    ON CONFLICT(tenant_id,store_id,product_id) DO UPDATE SET version=EXCLUDED.version;
   result:=jsonb_build_object('id',pid,'version',ver::text,'priceMinor',price::text);
 WHEN 'legacy-opening-mixed' THEN
   pid:=(p_input->>'productId')::uuid;
   IF jsonb_typeof(p_input->'lots') IS DISTINCT FROM 'array' THEN
     RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLY_COMMAND'; END IF;
   IF jsonb_array_length(p_input->'lots') NOT BETWEEN 2 AND 100 THEN
     RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLY_COMMAND'; END IF;
   IF EXISTS(SELECT 1 FROM jsonb_array_elements(p_input->'lots') e WHERE jsonb_typeof(e) IS DISTINCT FROM 'object'
     OR jsonb_typeof(e->'quantity') IS DISTINCT FROM 'string' OR jsonb_typeof(e->'costMinor') IS DISTINCT FROM 'string'
     OR (e->>'quantity') !~ '^[1-9][0-9]{0,18}$' OR (e->>'costMinor') !~ '^(0|[1-9][0-9]{0,18})$'
     OR jsonb_typeof(e->'lotId') IS DISTINCT FROM 'string' OR (e->>'lotId')::uuid=p_request
     OR jsonb_typeof(e->'batch') IS DISTINCT FROM 'string' OR jsonb_typeof(e->'evidenceReference') IS DISTINCT FROM 'string'
     OR coalesce(length(btrim(e->>'batch')),0) NOT BETWEEN 1 AND 100
     OR coalesce(length(btrim(e->>'evidenceReference')),0) NOT BETWEEN 1 AND 100
     OR coalesce(jsonb_typeof(e->'expiresOn'),'missing') NOT IN ('null','string'))
     OR (SELECT count(DISTINCT (e->>'lotId')::uuid) FROM jsonb_array_elements(p_input->'lots') e)<>jsonb_array_length(p_input->'lots') THEN
     RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLY_COMMAND'; END IF;
   SELECT sum((e->>'quantity')::bigint),sum((e->>'costMinor')::bigint) INTO scaled,aggregate_cost FROM jsonb_array_elements(p_input->'lots') e;
   IF scaled>9223372036854775807 OR aggregate_cost>9223372036854775807 OR scaled<=0 OR aggregate_cost<0 THEN
     RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLY_COMMAND'; END IF;
   qty:=scaled::bigint;cost:=aggregate_cost::bigint;
   PERFORM 1 FROM retail.product WHERE tenant_id=a.tenant_id AND id=pid AND active FOR SHARE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLY_PRODUCT_UNAVAILABLE'; END IF;
   SELECT * INTO b FROM retail.stock_balance WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid FOR UPDATE;
   IF NOT FOUND OR b.reserved<>0 OR b.on_hand<=0 OR b.on_hand IS DISTINCT FROM qty OR b.version IS DISTINCT FROM (p_input->>'expectedVersion')::bigint OR EXISTS(SELECT 1 FROM retail.stock_value WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid) OR NOT EXISTS(SELECT 1 FROM retail.stock_reconciliation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid AND reconciled) THEN
     RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='LEGACY_OPENING_CONFLICT'; END IF;
   INSERT INTO retail.stock_value(tenant_id,store_id,product_id,quantity,value_minor,minimum,maximum)
    VALUES(a.tenant_id,a.store_id,pid,qty,cost,(p_input->>'minimum')::bigint,(p_input->>'maximum')::bigint);
   INSERT INTO retail.legacy_opening_group(tenant_id,store_id,id,product_id,actor_id,quantity,cost_minor,observed_version,reference,reason)
    VALUES(a.tenant_id,a.store_id,p_request,pid,a.staff_id,qty,cost,b.version,p_input->>'reference',p_input->>'reason');
   FOR line IN SELECT value FROM jsonb_array_elements(p_input->'lots') LOOP
     cid:=(line->>'lotId')::uuid;
     INSERT INTO retail.legacy_opening_item(tenant_id,store_id,id,group_id,product_id,quantity,cost_minor,batch,expires_on,evidence_reference)
       VALUES(a.tenant_id,a.store_id,cid,p_request,pid,(line->>'quantity')::bigint,(line->>'costMinor')::bigint,line->>'batch',(line->>'expiresOn')::date,line->>'evidenceReference');
     INSERT INTO retail.stock_lot_origin(tenant_id,store_id,id,product_id,mixed_opening_id)
       VALUES(a.tenant_id,a.store_id,cid,pid,cid);
     INSERT INTO retail.stock_lot(tenant_id,store_id,id,product_id,batch,expires_on,remaining)
       VALUES(a.tenant_id,a.store_id,cid,pid,line->>'batch',(line->>'expiresOn')::date,(line->>'quantity')::bigint);
   END LOOP;
   result:=jsonb_build_object('id',p_request,'quantity',qty::text,'costMinor',cost::text);
 WHEN 'legacy-opening' THEN
   pid:=(p_input->>'productId')::uuid;qty:=(p_input->>'quantity')::bigint;cost:=(p_input->>'costMinor')::bigint;
   PERFORM 1 FROM retail.product WHERE tenant_id=a.tenant_id AND id=pid AND active FOR SHARE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLY_PRODUCT_UNAVAILABLE'; END IF;
   SELECT * INTO b FROM retail.stock_balance WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid FOR UPDATE;
   IF NOT FOUND OR b.reserved<>0 OR b.on_hand<=0 OR b.on_hand IS DISTINCT FROM qty OR b.version IS DISTINCT FROM (p_input->>'expectedVersion')::bigint OR EXISTS(SELECT 1 FROM retail.stock_value WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid) OR NOT EXISTS(SELECT 1 FROM retail.stock_reconciliation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid AND reconciled) THEN
     RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='LEGACY_OPENING_CONFLICT'; END IF;
   INSERT INTO retail.stock_value(tenant_id,store_id,product_id,quantity,value_minor,minimum,maximum) VALUES(a.tenant_id,a.store_id,pid,qty,cost,(p_input->>'minimum')::bigint,(p_input->>'maximum')::bigint);
   INSERT INTO retail.legacy_stock_opening(tenant_id,store_id,id,product_id,actor_id,quantity,cost_minor,observed_version,batch,expires_on,reference,reason)
     VALUES(a.tenant_id,a.store_id,p_request,pid,a.staff_id,qty,cost,b.version,p_input->>'batch',(p_input->>'expiresOn')::date,p_input->>'reference',p_input->>'reason');
   INSERT INTO retail.stock_lot_origin(tenant_id,store_id,id,product_id,opening_id) VALUES(a.tenant_id,a.store_id,p_request,pid,p_request);
   INSERT INTO retail.stock_lot(tenant_id,store_id,id,product_id,batch,expires_on,remaining) VALUES(a.tenant_id,a.store_id,p_request,pid,p_input->>'batch',(p_input->>'expiresOn')::date,qty);
   result:=jsonb_build_object('id',p_request,'quantity',qty::text,'costMinor',cost::text);
 WHEN 'stock-transfer' THEN
   target:=(p_input->>'targetStoreId')::uuid;cid:=(p_input->>'lotId')::uuid;qty:=(p_input->>'quantity')::bigint;
   IF target IS NULL OR target=a.store_id OR qty IS NULL OR qty<=0 OR p_input->>'confirmedHandover' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STOCK_TRANSFER'; END IF;
   PERFORM 1 FROM retail.staff_store WHERE tenant_id=a.tenant_id AND store_id=target AND staff_id=a.staff_id AND active FOR SHARE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
   SELECT product_id INTO pid FROM retail.stock_lot WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=cid;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STOCK_TRANSFER'; END IF;
   -- Match canonical movement request and product/balance lock order.
   PERFORM pg_advisory_xact_lock(hashtextextended(a.tenant_id::text||':'||st::text||':'||p_request::text,0)) FROM unnest(ARRAY[a.store_id,target]) st ORDER BY st;
   PERFORM 1 FROM retail.product WHERE tenant_id=a.tenant_id AND id=pid AND active FOR SHARE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLY_PRODUCT_UNAVAILABLE'; END IF;
   PERFORM 1 FROM retail.stock_balance WHERE tenant_id=a.tenant_id AND store_id IN(a.store_id,target) AND product_id=pid ORDER BY store_id FOR UPDATE;
   PERFORM 1 FROM retail.stock_value WHERE tenant_id=a.tenant_id AND store_id IN(a.store_id,target) AND product_id=pid ORDER BY store_id FOR UPDATE;
   IF NOT EXISTS(SELECT 1 FROM retail.stock_value WHERE tenant_id=a.tenant_id AND store_id=target AND product_id=pid) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='TRANSFER_TARGET_NOT_TRACKED'; END IF;
   SELECT * INTO STRICT src_lot FROM retail.stock_lot WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=cid FOR UPDATE;
   SELECT * INTO STRICT source_value FROM retail.stock_value WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid;
   IF qty>src_lot.remaining-src_lot.reserved OR qty>source_value.quantity OR (src_lot.expires_on IS NOT NULL AND src_lot.expires_on<(clock_timestamp() AT TIME ZONE 'America/Bogota')::date) THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='TRANSFER_EXCEEDS_AVAILABLE'; END IF;
   IF EXISTS(SELECT 1 FROM retail.stock_movement WHERE tenant_id=a.tenant_id AND store_id IN(a.store_id,target) AND request_id=p_request) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
   cost:=retail.round_cost(source_value.value_minor::numeric*qty,source_value.quantity);
   INSERT INTO retail.stock_transfer(tenant_id,id,source_store_id,target_store_id,product_id,source_lot_id,actor_id,quantity,cost_minor,reference)
    VALUES(a.tenant_id,p_request,a.store_id,target,pid,cid,a.staff_id,qty,cost,p_input->>'reference');
   PERFORM retail.apply_stock_movement(a.tenant_id,a.store_id,pid,p_request,a.staff_id,'ADJUST',-qty,'transfer-out:'||p_request);
   PERFORM retail.apply_stock_movement(a.tenant_id,target,pid,p_request,a.staff_id,'ADJUST',qty,'transfer-in:'||p_request);
   result:=jsonb_build_object('id',p_request,'quantity',qty::text,'costMinor',cost::text);
 WHEN 'track' THEN
   pid:=(p_input->>'productId')::uuid;
   INSERT INTO retail.stock_balance(tenant_id,store_id,product_id) VALUES(a.tenant_id,a.store_id,pid) ON CONFLICT DO NOTHING;
   SELECT * INTO STRICT b FROM retail.stock_balance WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid FOR UPDATE;
   IF b.on_hand<>0 OR b.reserved<>0 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='LEGACY_STOCK_RECONCILIATION_REQUIRED'; END IF;
   INSERT INTO retail.stock_value(tenant_id,store_id,product_id,minimum,maximum)
   VALUES(a.tenant_id,a.store_id,pid,(p_input->>'minimum')::bigint,(p_input->>'maximum')::bigint);
   result:=jsonb_build_object('id',pid);
 WHEN 'order' THEN
   sid:=(p_input->>'supplierId')::uuid;
   PERFORM 1 FROM retail.supplier WHERE tenant_id=a.tenant_id AND id=sid AND active FOR SHARE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLIER_UNAVAILABLE'; END IF;
   IF jsonb_typeof(p_input->'lines') IS DISTINCT FROM 'array' OR jsonb_array_length(p_input->'lines') NOT BETWEEN 1 AND 50 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLY_COMMAND';
   END IF;
   INSERT INTO retail.purchase_order(tenant_id,store_id,id,supplier_id,actor_id) VALUES(a.tenant_id,a.store_id,p_request,sid,a.staff_id);
   FOR line IN SELECT value FROM jsonb_array_elements(p_input->'lines') LOOP
    pid:=(line->>'productId')::uuid;
    SELECT base_unit INTO unit FROM retail.product WHERE tenant_id=a.tenant_id AND id=pid AND active FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLY_PRODUCT_UNAVAILABLE'; END IF;
    -- Reject orders whose full line cost cannot fit before any receipt is made.
    PERFORM retail.round_cost((line->>'unitCostMinor')::numeric*(line->>'quantity')::bigint,CASE WHEN unit='GRAM' THEN 1000 ELSE 1 END);
    INSERT INTO retail.purchase_line(tenant_id,store_id,order_id,product_id,ordered,unit_cost_minor)
    VALUES(a.tenant_id,a.store_id,p_request,pid,(line->>'quantity')::bigint,(line->>'unitCostMinor')::bigint);
   END LOOP;
   result:=jsonb_build_object('id',p_request);
 WHEN 'receive','receive-converted','receive-versioned' THEN
   oid:=(p_input->>'orderId')::uuid;pid:=(p_input->>'productId')::uuid;qty:=(p_input->>'quantity')::bigint;
   IF p_action='receive-versioned' THEN
    SELECT o.supplier_id INTO sid FROM retail.purchase_order o WHERE o.tenant_id=a.tenant_id AND o.store_id=a.store_id AND o.id=oid;
    PERFORM 1 FROM retail.supplier WHERE tenant_id=a.tenant_id AND id=sid FOR SHARE;
    SELECT * INTO factor FROM retail.purchase_conversion WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND supplier_id=sid AND product_id=pid AND source_unit=p_input->>'sourceUnit' ORDER BY version DESC LIMIT 1;
    IF NOT FOUND OR factor.version IS DISTINCT FROM (p_input->>'conversionVersion')::bigint THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='STALE_CONVERSION'; END IF;
    scaled:=qty::numeric*factor.numerator;
    IF mod(scaled,factor.denominator::numeric)<>0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INEXACT_CONVERSION'; END IF;
    qty:=div(scaled,factor.denominator::numeric)::bigint;
   END IF;
   IF p_action='receive-converted' THEN
    divisor:=(p_input->>'denominator')::bigint;
    IF qty IS NULL OR qty<=0 OR divisor IS NULL OR divisor<=0 OR coalesce((p_input->>'numerator')::bigint,0)<=0 OR nullif(btrim(p_input->>'sourceUnit'),'') IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_RECEIPT'; END IF;
    scaled:=qty::numeric*(p_input->>'numerator')::bigint;
    IF mod(scaled,divisor::numeric)<>0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INEXACT_CONVERSION'; END IF;
    qty:=div(scaled,divisor::numeric)::bigint;
   END IF;
   expiry:=(p_input->>'expiresOn')::date;
   IF qty IS NULL OR qty<=0 OR (expiry IS NOT NULL AND expiry<(clock_timestamp() AT TIME ZONE 'America/Bogota')::date) THEN
     RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_RECEIPT';
   END IF;
   SELECT * INTO pl FROM retail.purchase_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid AND product_id=pid FOR UPDATE;
   IF NOT FOUND OR qty>pl.ordered-pl.received THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='RECEIPT_EXCEEDS_ORDER'; END IF;
   IF EXISTS(SELECT 1 FROM retail.purchase_cancellation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid) THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='PURCHASE_NOT_CANCELLABLE';
   END IF;
   SELECT base_unit INTO STRICT unit FROM retail.product WHERE tenant_id=a.tenant_id AND id=pid;
   -- Cumulative rounding prevents partial receipts from changing total cost.
   cost:=retail.round_cost(pl.unit_cost_minor::numeric*(pl.received+qty),CASE WHEN unit='GRAM' THEN 1000 ELSE 1 END)-pl.received_cost_minor;
   INSERT INTO retail.purchase_receipt(tenant_id,store_id,id,order_id,product_id,actor_id,quantity,cost_minor,batch,expires_on)
   VALUES(a.tenant_id,a.store_id,p_request,oid,pid,a.staff_id,qty,cost,p_input->>'batch',expiry);
   PERFORM retail.apply_stock_movement(a.tenant_id,a.store_id,pid,p_request,a.staff_id,'RECEIVE',qty,'purchase:'||oid);
   PERFORM 1 FROM retail.stock_valuation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request AND product_id=pid AND quantity_delta=qty AND cost_delta=cost;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
   UPDATE retail.purchase_line SET received=received+qty,received_cost_minor=received_cost_minor+cost
    WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid AND product_id=pid;
   result:=jsonb_build_object('id',p_request,'quantity',qty::text,'costMinor',cost::text,'remaining',(pl.ordered-pl.received-qty)::text);
 WHEN 'waste' THEN
   pid:=(p_input->>'productId')::uuid;qty:=(p_input->>'quantity')::bigint;
   PERFORM 1 FROM retail.stock_value WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLY_PRODUCT_UNAVAILABLE'; END IF;
   PERFORM retail.apply_stock_movement(a.tenant_id,a.store_id,pid,p_request,a.staff_id,'WASTE',qty,p_input->>'reason');
   SELECT jsonb_build_object('id',request_id,'costMinor',(-cost_delta)::text) INTO STRICT result FROM retail.stock_valuation
   WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 ELSE RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLY_COMMAND';
 END CASE;
 INSERT INTO retail.admin_command(tenant_id,store_id,request_id,actor_id,action,input,result)
 VALUES(a.tenant_id,a.store_id,p_request,a.staff_id,p_action,p_input,result);
 RETURN result;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
