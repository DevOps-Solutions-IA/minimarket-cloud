BEGIN;
-- Explicit source evidence for an opening balance; never a fictitious purchase.
CREATE TABLE retail.legacy_stock_opening (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,product_id uuid NOT NULL,actor_id uuid NOT NULL,
 quantity bigint NOT NULL CHECK(quantity>0),cost_minor bigint NOT NULL CHECK(cost_minor>=0),observed_version bigint NOT NULL CHECK(observed_version>=0),
 batch text NOT NULL CHECK(length(btrim(batch)) BETWEEN 1 AND 100),expires_on date,
 reference text NOT NULL CHECK(length(btrim(reference)) BETWEEN 1 AND 100),reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),UNIQUE(tenant_id,store_id,product_id),
 FOREIGN KEY(tenant_id,store_id,product_id) REFERENCES retail.stock_value(tenant_id,store_id,product_id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE TABLE retail.stock_transfer (
 tenant_id uuid NOT NULL,id uuid NOT NULL,source_store_id uuid NOT NULL,target_store_id uuid NOT NULL,
 product_id uuid NOT NULL,source_lot_id uuid NOT NULL,actor_id uuid NOT NULL,
 quantity bigint NOT NULL CHECK(quantity>0),cost_minor bigint NOT NULL CHECK(cost_minor>=0),
 reference text NOT NULL CHECK(length(btrim(reference)) BETWEEN 1 AND 100),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,id),UNIQUE(tenant_id,source_store_id,id),UNIQUE(tenant_id,source_store_id,reference),UNIQUE(tenant_id,target_store_id,id),
 CHECK(source_store_id<>target_store_id),
 FOREIGN KEY(tenant_id,source_store_id,source_lot_id) REFERENCES retail.stock_lot(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,source_store_id,product_id) REFERENCES retail.stock_value(tenant_id,store_id,product_id),
 FOREIGN KEY(tenant_id,target_store_id,product_id) REFERENCES retail.stock_value(tenant_id,store_id,product_id),
 FOREIGN KEY(tenant_id,source_store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
 FOREIGN KEY(tenant_id,target_store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
 FOREIGN KEY(tenant_id,source_store_id,id) REFERENCES retail.stock_movement(tenant_id,store_id,request_id) DEFERRABLE INITIALLY DEFERRED,
 FOREIGN KEY(tenant_id,target_store_id,id) REFERENCES retail.stock_movement(tenant_id,store_id,request_id) DEFERRABLE INITIALLY DEFERRED
);
CREATE TABLE retail.stock_lot_origin (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,product_id uuid NOT NULL,
 receipt_id uuid,opening_id uuid,transfer_id uuid,
 PRIMARY KEY(tenant_id,store_id,id),
 CHECK(num_nonnulls(receipt_id,opening_id,transfer_id)=1 AND id=coalesce(receipt_id,opening_id,transfer_id)),
 FOREIGN KEY(tenant_id,store_id,product_id) REFERENCES retail.stock_value(tenant_id,store_id,product_id),
 FOREIGN KEY(tenant_id,store_id,receipt_id) REFERENCES retail.purchase_receipt(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,opening_id) REFERENCES retail.legacy_stock_opening(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,transfer_id) REFERENCES retail.stock_transfer(tenant_id,target_store_id,id)
);
-- Replace only the receipt-only origin FK after an equivalent provenance FK is validated.
INSERT INTO retail.stock_lot_origin(tenant_id,store_id,id,product_id,receipt_id)
 SELECT tenant_id,store_id,id,product_id,id FROM retail.stock_lot;
ALTER TABLE retail.stock_lot ADD CONSTRAINT stock_lot_origin_fk FOREIGN KEY(tenant_id,store_id,id) REFERENCES retail.stock_lot_origin(tenant_id,store_id,id);
ALTER TABLE retail.stock_lot DROP CONSTRAINT stock_lot_tenant_id_store_id_id_fkey;
CREATE FUNCTION retail.ensure_lot_origin() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM retail.stock_lot_origin WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=NEW.id) THEN
   INSERT INTO retail.stock_lot_origin(tenant_id,store_id,id,product_id,receipt_id)
   SELECT tenant_id,store_id,id,product_id,id FROM retail.purchase_receipt WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=NEW.id AND product_id=NEW.product_id;
 END IF;
 IF NOT EXISTS(SELECT 1 FROM retail.stock_lot_origin WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=NEW.id AND product_id=NEW.product_id) THEN
   RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='LOT_ORIGIN_REQUIRED';
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER stock_lot_origin_guard BEFORE INSERT ON retail.stock_lot FOR EACH ROW EXECUTE FUNCTION retail.ensure_lot_origin();
DO $$ DECLARE t text; BEGIN
 FOREACH t IN ARRAY ARRAY['legacy_stock_opening','stock_transfer','stock_lot_origin'] LOOP
 EXECUTE format('CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.%I FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 EXECUTE format('CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.%I FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 END LOOP;
END $$;
CREATE OR REPLACE FUNCTION retail.value_stock_movement() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE v retail.stock_value; r retail.purchase_receipt; l retail.stock_lot;
 need bigint; take bigint; delta bigint; new_value bigint;
 supplier_return retail.supplier_return; transfer retail.stock_transfer; refund retail.sale_refund; counted retail.inventory_count; original_request uuid; allocation record; previously bigint;
 today date:=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date;
BEGIN
 SELECT * INTO v FROM retail.stock_value WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND product_id=NEW.product_id FOR UPDATE;
 IF NOT FOUND THEN RETURN NEW; END IF;
 IF v.quantity::numeric+NEW.physical_delta<>NEW.physical_after THEN
   RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED';
 END IF;
 IF NEW.kind IN ('RESERVE','RELEASE') THEN
   PERFORM retail.apply_cart_stock_event(NEW.tenant_id,NEW.store_id,NEW.product_id,NEW.request_id,NEW.actor_id,NEW.kind,NEW.quantity);
   RETURN NEW;
 ELSIF NEW.kind='RECEIVE' THEN
   SELECT * INTO r FROM retail.purchase_receipt WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=NEW.request_id;
   IF NOT FOUND OR r.product_id<>NEW.product_id OR r.quantity<>NEW.quantity OR r.actor_id<>NEW.actor_id THEN
     RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='RECEIPT_REQUIRED';
   END IF;
   delta:=r.cost_minor;
   INSERT INTO retail.stock_lot(tenant_id,store_id,id,product_id,batch,expires_on,remaining)
   VALUES(NEW.tenant_id,NEW.store_id,r.id,r.product_id,r.batch,r.expires_on,r.quantity);
 ELSIF NEW.kind='RETURN' THEN
   SELECT * INTO refund FROM retail.sale_refund WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=NEW.request_id;
   IF NOT FOUND OR refund.product_id<>NEW.product_id OR refund.quantity<>NEW.quantity OR refund.actor_id<>NEW.actor_id THEN
     RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='REFUND_REQUIRED';
   END IF;
   SELECT stock_request_id INTO STRICT original_request FROM retail.sale_line WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND sale_id=refund.sale_id AND product_id=NEW.product_id;
   need:=NEW.quantity;
   FOR allocation IN SELECT la.lot_id,la.quantity FROM retail.lot_allocation la JOIN retail.stock_lot sl ON sl.tenant_id=la.tenant_id AND sl.store_id=la.store_id AND sl.id=la.lot_id
     WHERE la.tenant_id=NEW.tenant_id AND la.store_id=NEW.store_id AND la.request_id=original_request AND la.lot_id=refund.lot_id
     ORDER BY sl.expires_on NULLS LAST,sl.received_at,sl.id
   LOOP
     SELECT coalesce(sum(la.quantity),0)::bigint INTO previously FROM retail.lot_allocation la JOIN retail.sale_refund sr ON sr.tenant_id=la.tenant_id AND sr.store_id=la.store_id AND sr.id=la.request_id
       WHERE sr.tenant_id=NEW.tenant_id AND sr.store_id=NEW.store_id AND sr.sale_id=refund.sale_id AND sr.product_id=NEW.product_id AND la.lot_id=allocation.lot_id;
     take:=least(need,allocation.quantity-previously);
     IF take<0 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
     IF take>0 THEN
       UPDATE retail.stock_lot SET remaining=remaining+take WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=allocation.lot_id AND product_id=NEW.product_id;
       IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
       INSERT INTO retail.lot_allocation VALUES(NEW.tenant_id,NEW.store_id,NEW.request_id,allocation.lot_id,take);
       need:=need-take; EXIT WHEN need=0;
     END IF;
   END LOOP;
   IF need<>0 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
   delta:=refund.cost_minor;
 ELSIF NEW.kind='ADJUST' AND EXISTS(SELECT 1 FROM retail.stock_transfer WHERE tenant_id=NEW.tenant_id AND id=NEW.request_id AND NEW.store_id IN(source_store_id,target_store_id)) THEN
   SELECT * INTO STRICT transfer FROM retail.stock_transfer WHERE tenant_id=NEW.tenant_id AND id=NEW.request_id;
   IF transfer.product_id<>NEW.product_id OR transfer.actor_id<>NEW.actor_id THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
   IF NEW.store_id=transfer.source_store_id THEN
    IF NEW.physical_delta<>-transfer.quantity OR retail.round_cost(v.value_minor::numeric*transfer.quantity,v.quantity)<>transfer.cost_minor THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
    UPDATE retail.stock_lot SET remaining=remaining-transfer.quantity WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=transfer.source_lot_id AND product_id=NEW.product_id AND remaining-reserved>=transfer.quantity AND (expires_on IS NULL OR expires_on>=today);
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='TRANSFER_EXCEEDS_AVAILABLE'; END IF;
    INSERT INTO retail.lot_allocation VALUES(NEW.tenant_id,NEW.store_id,NEW.request_id,transfer.source_lot_id,transfer.quantity);
    delta:=-transfer.cost_minor;
   ELSE
    IF NEW.physical_delta<>transfer.quantity THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
    SELECT * INTO STRICT l FROM retail.stock_lot WHERE tenant_id=NEW.tenant_id AND store_id=transfer.source_store_id AND id=transfer.source_lot_id;
    INSERT INTO retail.stock_lot_origin(tenant_id,store_id,id,product_id,transfer_id) VALUES(NEW.tenant_id,NEW.store_id,transfer.id,NEW.product_id,transfer.id);
    INSERT INTO retail.stock_lot(tenant_id,store_id,id,product_id,batch,expires_on,received_at,remaining)
     VALUES(NEW.tenant_id,NEW.store_id,transfer.id,NEW.product_id,l.batch,l.expires_on,l.received_at,transfer.quantity);
    delta:=transfer.cost_minor;
   END IF;
 ELSIF NEW.kind='ADJUST' AND EXISTS(SELECT 1 FROM retail.supplier_return WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=NEW.request_id) THEN
   SELECT * INTO STRICT supplier_return FROM retail.supplier_return WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=NEW.request_id;
   IF supplier_return.product_id<>NEW.product_id OR supplier_return.actor_id<>NEW.actor_id OR NEW.physical_delta<>-supplier_return.quantity THEN
     RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
   UPDATE retail.stock_lot SET remaining=remaining-supplier_return.quantity WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=supplier_return.receipt_id AND product_id=NEW.product_id AND remaining-reserved>=supplier_return.quantity;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='SUPPLIER_RETURN_EXCEEDS_AVAILABLE'; END IF;
   delta:=-retail.round_cost(v.value_minor::numeric*supplier_return.quantity,v.quantity);
   IF -delta<>supplier_return.carrying_cost_minor THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
   INSERT INTO retail.lot_allocation VALUES(NEW.tenant_id,NEW.store_id,NEW.request_id,supplier_return.receipt_id,supplier_return.quantity);
 ELSIF NEW.kind='ADJUST' THEN
   SELECT * INTO counted FROM retail.inventory_count WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=NEW.request_id;
   IF NOT FOUND OR counted.product_id<>NEW.product_id OR counted.actor_id<>NEW.actor_id OR counted.quantity_delta<>NEW.physical_delta THEN
     RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='TRACKED_MOVEMENT_UNSUPPORTED';
   END IF;
   IF EXISTS(SELECT 1 FROM retail.stock_lot WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=counted.lot_id AND reserved>counted.counted_quantity) THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='LOT_RESERVED'; END IF;
   UPDATE retail.stock_lot SET remaining=counted.counted_quantity WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=counted.lot_id AND product_id=NEW.product_id AND remaining=counted.prior_quantity;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
   delta:=CASE WHEN NEW.physical_delta>0 THEN counted.added_cost_minor ELSE -retail.round_cost(v.value_minor::numeric*(-NEW.physical_delta),v.quantity) END;
   INSERT INTO retail.lot_allocation VALUES(NEW.tenant_id,NEW.store_id,NEW.request_id,counted.lot_id,abs(NEW.physical_delta));
 ELSIF NEW.kind IN ('SELL','WASTE') THEN
   need:=NEW.quantity;
   FOR l IN SELECT * FROM retail.stock_lot WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND product_id=NEW.product_id
     AND remaining>reserved AND (NEW.kind='WASTE' OR expires_on IS NULL OR expires_on>=today)
     ORDER BY expires_on NULLS LAST,received_at,id FOR UPDATE
   LOOP
     take:=least(need,l.remaining-l.reserved);
     UPDATE retail.stock_lot SET remaining=remaining-take WHERE tenant_id=l.tenant_id AND store_id=l.store_id AND id=l.id;
     INSERT INTO retail.lot_allocation VALUES(NEW.tenant_id,NEW.store_id,NEW.request_id,l.id,take);
     need:=need-take; EXIT WHEN need=0;
   END LOOP;
   IF need<>0 THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='INSUFFICIENT_UNEXPIRED_STOCK'; END IF;
   -- Rounded proportional value; final depletion consumes the exact residual.
   delta:=-retail.round_cost(v.value_minor::numeric*NEW.quantity,v.quantity);
 ELSE
   RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='TRACKED_MOVEMENT_UNSUPPORTED';
 END IF;
 new_value:=v.value_minor+delta;
 UPDATE retail.stock_value SET quantity=NEW.physical_after,value_minor=new_value
 WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND product_id=NEW.product_id;
 INSERT INTO retail.stock_valuation VALUES(NEW.tenant_id,NEW.store_id,NEW.request_id,NEW.product_id,NEW.physical_delta,delta,new_value);
 RETURN NEW;
END $$;
CREATE OR REPLACE FUNCTION retail.api_supply_command(p_hash text,p_request uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; old retail.admin_command; result jsonb; pid uuid; oid uuid; sid uuid; cid uuid;
 b retail.stock_balance; pl retail.purchase_line; unit retail.base_unit; ver bigint; qty bigint;
 price bigint; cost bigint; expiry date; line jsonb; active_product boolean; imported jsonb:='[]'::jsonb; code_row jsonb; scaled numeric; divisor bigint; factor retail.purchase_conversion; due date; terms_version bigint; original_terms retail.purchase_credit_terms; target uuid; src_lot retail.stock_lot; source_value retail.stock_value;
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
CREATE OR REPLACE FUNCTION retail.api_finance_period(p_hash text,p_from date,p_to date)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; start_at timestamptz; end_at timestamptz; rev numeric; cost numeric; unknowns bigint;
 refunds numeric; reversed_cost numeric; waste numeric; adjustment numeric; expenses numeric; receipts numeric; payments numeric; credits numeric; returned_value numeric; outside_expense numeric; recovered numeric; offsets numeric; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='RECONCILE_ADMIN_REQUIRED'; END IF;
 IF p_from IS NULL OR p_to IS NULL OR p_to<p_from OR p_to-p_from>365 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_FINANCE_PERIOD'; END IF;
 start_at:=p_from::timestamp AT TIME ZONE 'America/Bogota';end_at:=(p_to+1)::timestamp AT TIME ZONE 'America/Bogota';
 WITH sales AS (
 SELECT coalesce(sum(c.line_total_minor),0) AS revenue,coalesce(sum(c.cost_minor),0) AS cogs,count(*) FILTER(WHERE c.cost_minor IS NULL) AS unknown_count
 FROM retail.sale_cost c JOIN retail.sale s ON s.tenant_id=c.tenant_id AND s.store_id=c.store_id AND s.id=c.sale_id
 WHERE c.tenant_id=a.tenant_id AND c.store_id=a.store_id AND s.created_at>=start_at AND s.created_at<end_at
 ), returns AS (
 SELECT coalesce(sum(refund_minor),0) AS refund_total,coalesce(sum(cost_minor),0) AS reversed FROM retail.sale_refund
 WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at
 ), valuation AS (
 SELECT coalesce(sum(-v.cost_delta) FILTER(WHERE m.kind='WASTE'),0) AS waste_total,coalesce(sum(v.cost_delta) FILTER(WHERE m.kind='ADJUST' AND NOT EXISTS(SELECT 1 FROM retail.supplier_return sr WHERE sr.tenant_id=m.tenant_id AND sr.store_id=m.store_id AND sr.id=m.request_id) AND NOT EXISTS(SELECT 1 FROM retail.stock_transfer tr WHERE tr.tenant_id=m.tenant_id AND tr.id=m.request_id AND m.store_id IN(tr.source_store_id,tr.target_store_id))),0) AS adjustment_total
 FROM retail.stock_valuation v JOIN retail.stock_movement m USING(tenant_id,store_id,request_id)
 WHERE v.tenant_id=a.tenant_id AND v.store_id=a.store_id AND m.created_at>=start_at AND m.created_at<end_at
 )
 SELECT revenue,cogs,unknown_count,refund_total,reversed,waste_total,adjustment_total,
 (SELECT coalesce(sum(amount_minor),0) FROM retail.cash_movement WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND kind='EXPENSE' AND created_at>=start_at AND created_at<end_at),
 (SELECT coalesce(sum(cost_minor),0) FROM retail.purchase_receipt WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at),
 (SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_payment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at),
 (SELECT coalesce(sum(credit_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at),
 (SELECT coalesce(sum(carrying_cost_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at),
 (SELECT coalesce(sum(amount_minor),0) FROM retail.operating_expense e WHERE e.tenant_id=a.tenant_id AND e.store_id=a.store_id AND e.incurred_on BETWEEN p_from AND p_to AND NOT EXISTS(SELECT 1 FROM retail.operating_expense_reversal r WHERE r.tenant_id=e.tenant_id AND r.store_id=e.store_id AND r.expense_id=e.id)),
 (SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_credit_recovery WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at),
 (SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_credit_offset WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at)
 INTO rev,cost,unknowns,refunds,reversed_cost,waste,adjustment,expenses,receipts,payments,credits,returned_value,outside_expense,recovered,offsets
 FROM sales CROSS JOIN returns CROSS JOIN valuation;
 result:=jsonb_build_object('from',p_from,'to',p_to,'grossSalesMinor',rev::text,'refundMinor',refunds::text,'netSalesMinor',(rev-refunds)::text,
 'knownCostMinor',(cost-reversed_cost)::text,'unknownCostLines',unknowns::text,'grossMarginMinor',CASE WHEN unknowns=0 THEN (rev-refunds-cost+reversed_cost)::text ELSE NULL END,
 'wasteCostMinor',waste::text,'inventoryAdjustmentMinor',adjustment::text,'cashExpenseMinor',expenses::text,'receiptsMinor',receipts::text,'recordedSupplierPaymentsMinor',payments::text);
 IF credits<>0 OR returned_value<>0 THEN result:=result||jsonb_build_object('supplierCreditMinor',credits::text,'supplierReturnCostMinor',returned_value::text,'supplierReturnVarianceMinor',(credits-returned_value)::text); END IF;
 IF outside_expense<>0 THEN result:=result||jsonb_build_object('outsideCashExpenseMinor',outside_expense::text); END IF;
 IF recovered<>0 THEN result:=result||jsonb_build_object('supplierRecoveryMinor',recovered::text); END IF;
 IF offsets<>0 THEN result:=result||jsonb_build_object('supplierOffsetMinor',offsets::text); END IF;
 RETURN result;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
