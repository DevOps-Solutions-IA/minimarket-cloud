BEGIN;
CREATE TABLE retail.purchase_credit_terms_amendment (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,order_id uuid NOT NULL,version bigint NOT NULL CHECK(version>=2),id uuid NOT NULL,actor_id uuid NOT NULL,
 due_date date NOT NULL,reference text NOT NULL CHECK(length(btrim(reference)) BETWEEN 1 AND 100),reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,order_id,version),UNIQUE(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,order_id) REFERENCES retail.purchase_credit_terms(tenant_id,store_id,order_id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.purchase_credit_terms_amendment FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.purchase_credit_terms_amendment FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE OR REPLACE FUNCTION retail.api_supply_command(p_hash text,p_request uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; old retail.admin_command; result jsonb; pid uuid; oid uuid; sid uuid; cid uuid;
 b retail.stock_balance; pl retail.purchase_line; unit retail.base_unit; ver bigint; qty bigint;
 price bigint; cost bigint; expiry date; line jsonb; active_product boolean; imported jsonb:='[]'::jsonb; code_row jsonb; scaled numeric; divisor bigint; factor retail.purchase_conversion; due date; terms_version bigint; original_terms retail.purchase_credit_terms;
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
CREATE OR REPLACE FUNCTION retail.api_liability(p_hash text,p_order uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; received numeric; paid numeric; credits numeric; recoverable numeric; recovered numeric; offset_in numeric; offset_out numeric; terms retail.purchase_credit_terms; amended retail.purchase_credit_terms_amendment; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='RECONCILE_ADMIN_REQUIRED'; END IF;
 PERFORM 1 FROM retail.purchase_order WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_order;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PURCHASE_UNAVAILABLE'; END IF;
 SELECT coalesce(sum(received_cost_minor),0),(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_payment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order),(SELECT coalesce(sum(credit_minor-recoverable_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order)
 ,(SELECT coalesce(sum(recoverable_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order),(SELECT coalesce(sum(cr.amount_minor),0) FROM retail.supplier_credit_recovery cr JOIN retail.supplier_return sr ON sr.tenant_id=cr.tenant_id AND sr.store_id=cr.store_id AND sr.id=cr.return_id WHERE sr.tenant_id=a.tenant_id AND sr.store_id=a.store_id AND sr.order_id=p_order)
,(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_credit_offset WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND target_order_id=p_order),(SELECT coalesce(sum(o.amount_minor),0) FROM retail.supplier_credit_offset o JOIN retail.supplier_return sr ON sr.tenant_id=o.tenant_id AND sr.store_id=o.store_id AND sr.id=o.return_id WHERE sr.tenant_id=a.tenant_id AND sr.store_id=a.store_id AND sr.order_id=p_order)
 INTO received,paid,credits,recoverable,recovered,offset_in,offset_out FROM retail.purchase_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order;
 result:=jsonb_build_object('orderId',p_order,'receivedMinor',received::text,'paidMinor',paid::text,'outstandingMinor',(received-paid-credits-offset_in)::text);
 IF credits<>0 THEN result:=result||jsonb_build_object('supplierCreditMinor',credits::text); END IF;
 IF recoverable<>0 THEN result:=result||jsonb_build_object('recoverableMinor',(recoverable-recovered-offset_out)::text,'recoveredMinor',recovered::text); END IF;
 IF offset_in<>0 THEN result:=result||jsonb_build_object('offsetReceivedMinor',offset_in::text); END IF;
 IF offset_out<>0 THEN result:=result||jsonb_build_object('offsetAppliedMinor',offset_out::text); END IF;
 SELECT * INTO terms FROM retail.purchase_credit_terms WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order;
 IF FOUND THEN
  SELECT * INTO amended FROM retail.purchase_credit_terms_amendment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order ORDER BY version DESC LIMIT 1;
  IF FOUND THEN result:=result||jsonb_build_object('dueDate',amended.due_date,'creditReference',amended.reference,'creditTermsVersion',amended.version::text);
  ELSE result:=result||jsonb_build_object('dueDate',terms.due_date,'creditReference',terms.reference,'creditTermsVersion','1'); END IF;
 END IF;
 RETURN result;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
