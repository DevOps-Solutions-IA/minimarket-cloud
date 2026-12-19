BEGIN;
CREATE TABLE retail.supplier_return (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,order_id uuid NOT NULL,receipt_id uuid NOT NULL,product_id uuid NOT NULL,actor_id uuid NOT NULL,
 quantity bigint NOT NULL CHECK(quantity>0),credit_minor bigint NOT NULL CHECK(credit_minor>=0),carrying_cost_minor bigint NOT NULL CHECK(carrying_cost_minor>=0),
 credit_reference text NOT NULL CHECK(length(btrim(credit_reference)) BETWEEN 1 AND 100),reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),UNIQUE(tenant_id,store_id,credit_reference),
 FOREIGN KEY(tenant_id,store_id,order_id,product_id) REFERENCES retail.purchase_line(tenant_id,store_id,order_id,product_id),
 FOREIGN KEY(tenant_id,store_id,receipt_id) REFERENCES retail.purchase_receipt(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
 FOREIGN KEY(tenant_id,store_id,id) REFERENCES retail.stock_movement(tenant_id,store_id,request_id) DEFERRABLE INITIALLY DEFERRED
);
CREATE INDEX supplier_return_receipt ON retail.supplier_return(tenant_id,store_id,receipt_id);
CREATE INDEX supplier_return_order ON retail.supplier_return(tenant_id,store_id,order_id);
CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.supplier_return FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.supplier_return FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE OR REPLACE FUNCTION retail.value_stock_movement() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE v retail.stock_value; r retail.purchase_receipt; l retail.stock_lot;
 need bigint; take bigint; delta bigint; new_value bigint;
 supplier_return retail.supplier_return; refund retail.sale_refund; counted retail.inventory_count; original_request uuid; allocation record; previously bigint;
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
CREATE OR REPLACE FUNCTION retail.api_reconcile_command(p_hash text,p_request uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; old retail.admin_command; result jsonb; pid uuid; oid uuid; sid uuid; shiftid uuid; lotid uuid;
 sh retail.cash_shift; sl retail.sale_line; b retail.stock_balance; l retail.stock_lot;
 qty bigint; prior_qty bigint; prior_refund bigint; prior_cost bigint; original_cost bigint; amount bigint; cost bigint; change_qty bigint; counted bigint; added bigint; available numeric; reason text; receipt retail.purchase_receipt; valuation retail.stock_value; credit bigint;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='RECONCILE_ADMIN_REQUIRED'; END IF;
 IF p_request IS NULL OR p_action IS NULL OR p_input IS NULL OR jsonb_typeof(p_input)<>'object' THEN
   RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_RECONCILE_COMMAND';
 END IF;
 -- Same namespace and durable command journal as existing supply commands.
 PERFORM pg_advisory_xact_lock(hashtextextended('supply:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 SELECT * INTO old FROM retail.admin_command WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 IF FOUND THEN
   IF ROW(old.actor_id,old.action,old.input) IS DISTINCT FROM ROW(a.staff_id,p_action,p_input) THEN
     RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT';
   END IF; RETURN old.result;
 END IF;
 CASE p_action
 WHEN 'refund' THEN
   sid:=(p_input->>'saleId')::uuid;pid:=(p_input->>'productId')::uuid;shiftid:=(p_input->>'shiftId')::uuid;
   qty:=(p_input->>'quantity')::bigint;reason:=p_input->>'reason';lotid:=(p_input->>'lotId')::uuid;
   IF qty IS NULL OR qty<=0 OR (p_input->>'resellable') IS DISTINCT FROM 'true' THEN
     RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_REFUND';
   END IF;
   SELECT * INTO sh FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=shiftid FOR UPDATE;
   IF NOT FOUND OR sh.closed_at IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_CLOSED'; END IF;
   SELECT * INTO sl FROM retail.sale_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND sale_id=sid AND product_id=pid FOR UPDATE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='REFUND_SALE_UNAVAILABLE'; END IF;
   IF EXISTS(SELECT 1 FROM retail.sale WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=sid AND noncash_minor>0) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='MIXED_REFUND_UNSUPPORTED'; END IF;
   SELECT -cost_delta INTO original_cost FROM retail.stock_valuation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=sl.stock_request_id;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='REFUND_UNKNOWN_COST'; END IF;
   SELECT coalesce(sum(quantity),0)::bigint,coalesce(sum(refund_minor),0)::bigint,coalesce(sum(cost_minor),0)::bigint
    INTO prior_qty,prior_refund,prior_cost FROM retail.sale_refund WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND sale_id=sid AND product_id=pid;
   IF qty>sl.quantity-prior_qty THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='REFUND_EXCEEDS_SALE'; END IF;
   SELECT la.quantity-coalesce((SELECT sum(r.quantity) FROM retail.sale_refund r WHERE r.tenant_id=a.tenant_id AND r.store_id=a.store_id AND r.sale_id=sid AND r.product_id=pid AND r.lot_id=lotid),0)
    INTO available FROM retail.lot_allocation la WHERE la.tenant_id=a.tenant_id AND la.store_id=a.store_id AND la.request_id=sl.stock_request_id AND la.lot_id=lotid;
   IF NOT FOUND OR qty>available THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='REFUND_EXCEEDS_LOT'; END IF;
   -- Physical resale attestation is explicit; expired original lots are never returned to saleable stock.
   PERFORM 1 FROM retail.stock_lot WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=lotid AND product_id=pid AND (expires_on IS NULL OR expires_on>=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date);
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='REFUND_LOT_EXPIRED'; END IF;
   amount:=retail.round_cost(sl.line_total_minor::numeric*(prior_qty+qty),sl.quantity)-prior_refund;
   cost:=retail.round_cost(original_cost::numeric*(prior_qty+qty),sl.quantity)-prior_cost;
   SELECT sh.opening_minor::numeric+coalesce(sum(CASE WHEN kind IN ('SALE','ENTRY') THEN amount_minor ELSE -amount_minor END),0)
    -(SELECT coalesce(sum(coalesce(cash_refund_minor,refund_minor)),0) FROM retail.sale_refund WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND shift_id=shiftid)
    INTO available FROM retail.cash_movement WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND shift_id=shiftid;
   IF amount>available THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='REFUND_CASH_INSUFFICIENT'; END IF;
   INSERT INTO retail.sale_refund(tenant_id,store_id,id,sale_id,product_id,lot_id,shift_id,actor_id,quantity,refund_minor,cost_minor,reason)
   VALUES(a.tenant_id,a.store_id,p_request,sid,pid,lotid,shiftid,a.staff_id,qty,amount,cost,reason);
   PERFORM retail.apply_stock_movement(a.tenant_id,a.store_id,pid,p_request,a.staff_id,'RETURN',qty,'refund:'||sid);
   PERFORM 1 FROM retail.stock_valuation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request AND product_id=pid AND quantity_delta=qty AND cost_delta=cost;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
   result:=jsonb_build_object('id',p_request,'quantity',qty::text,'refundMinor',amount::text,'costMinor',cost::text,'remaining',(sl.quantity-prior_qty-qty)::text);
 WHEN 'count' THEN
   pid:=(p_input->>'productId')::uuid;lotid:=(p_input->>'lotId')::uuid;counted:=(p_input->>'countedQuantity')::bigint;added:=(p_input->>'addedCostMinor')::bigint;
   PERFORM 1 FROM retail.product WHERE tenant_id=a.tenant_id AND id=pid FOR SHARE;
   SELECT * INTO b FROM retail.stock_balance WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid FOR UPDATE;
   IF NOT FOUND OR b.version IS DISTINCT FROM (p_input->>'expectedVersion')::bigint THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='STALE_STOCK_COUNT'; END IF;
   SELECT * INTO l FROM retail.stock_lot WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=lotid AND product_id=pid FOR UPDATE;
   IF NOT FOUND OR counted IS NULL OR counted<0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STOCK_COUNT'; END IF;
   change_qty:=counted-l.remaining;
   IF (change_qty>0 AND (added IS NULL OR added<0)) OR (change_qty<=0 AND added IS NOT NULL) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STOCK_COUNT'; END IF;
   INSERT INTO retail.inventory_count(tenant_id,store_id,id,product_id,lot_id,actor_id,expected_version,prior_quantity,counted_quantity,quantity_delta,added_cost_minor,reason)
   VALUES(a.tenant_id,a.store_id,p_request,pid,lotid,a.staff_id,b.version,l.remaining,counted,change_qty,added,p_input->>'reason');
   cost:=0;
   IF change_qty<>0 THEN
     PERFORM retail.apply_stock_movement(a.tenant_id,a.store_id,pid,p_request,a.staff_id,'ADJUST',change_qty,'count:'||lotid);
     SELECT cost_delta INTO STRICT cost FROM retail.stock_valuation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request AND product_id=pid AND quantity_delta=change_qty;
   END IF;
   result:=jsonb_build_object('id',p_request,'quantityDelta',change_qty::text,'costDeltaMinor',cost::text,'version',(b.version+CASE WHEN change_qty=0 THEN 0 ELSE 1 END)::text);
 WHEN 'supplier-return' THEN
   lotid:=(p_input->>'receiptId')::uuid;qty:=(p_input->>'quantity')::bigint;
   IF qty IS NULL OR qty<=0 OR p_input->>'creditReference' IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLIER_RETURN'; END IF;
   SELECT * INTO receipt FROM retail.purchase_receipt WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=lotid;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLIER_RETURN'; END IF;
   oid:=receipt.order_id;pid:=receipt.product_id;
   -- Same order lock as supplier payment, then canonical product/balance order.
   PERFORM 1 FROM retail.purchase_order WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=oid FOR UPDATE;
   PERFORM 1 FROM retail.product WHERE tenant_id=a.tenant_id AND id=pid FOR SHARE;
   SELECT * INTO STRICT b FROM retail.stock_balance WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid FOR UPDATE;
   SELECT * INTO STRICT valuation FROM retail.stock_value WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid FOR UPDATE;
   SELECT * INTO STRICT l FROM retail.stock_lot WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=lotid FOR UPDATE;
   SELECT coalesce(sum(quantity),0)::bigint,coalesce(sum(credit_minor),0)::bigint INTO prior_qty,prior_refund FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND receipt_id=lotid;
   IF qty>receipt.quantity-prior_qty OR qty>l.remaining-l.reserved OR qty>valuation.quantity THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='SUPPLIER_RETURN_EXCEEDS_AVAILABLE'; END IF;
   credit:=retail.round_cost(receipt.cost_minor::numeric*(prior_qty+qty),receipt.quantity)-prior_refund;
   cost:=retail.round_cost(valuation.value_minor::numeric*qty,valuation.quantity);
   SELECT coalesce(sum(received_cost_minor),0)-(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_payment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid)-(SELECT coalesce(sum(credit_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid)
     INTO available FROM retail.purchase_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid;
   IF credit>available THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='SUPPLIER_RETURN_EXCEEDS_LIABILITY'; END IF;
   INSERT INTO retail.supplier_return(tenant_id,store_id,id,order_id,receipt_id,product_id,actor_id,quantity,credit_minor,carrying_cost_minor,credit_reference,reason)
    VALUES(a.tenant_id,a.store_id,p_request,oid,lotid,pid,a.staff_id,qty,credit,cost,p_input->>'creditReference',p_input->>'reason');
   PERFORM retail.apply_stock_movement(a.tenant_id,a.store_id,pid,p_request,a.staff_id,'ADJUST',-qty,'supplier-return:'||lotid);
   result:=jsonb_build_object('id',p_request,'quantity',qty::text,'creditMinor',credit::text,'costMinor',cost::text,'outstandingMinor',(available-credit)::text);
 WHEN 'supplier-payment' THEN
   oid:=(p_input->>'orderId')::uuid;amount:=(p_input->>'amountMinor')::bigint;
   PERFORM 1 FROM retail.purchase_order WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=oid FOR UPDATE;
   IF NOT FOUND OR amount IS NULL OR amount<=0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLIER_PAYMENT'; END IF;
   SELECT coalesce(sum(received_cost_minor),0)-(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_payment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid)-(SELECT coalesce(sum(credit_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid)
     INTO available FROM retail.purchase_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid;
   IF amount>available THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='PAYMENT_EXCEEDS_LIABILITY'; END IF;
   INSERT INTO retail.supplier_payment(tenant_id,store_id,id,order_id,actor_id,amount_minor,reference)
    VALUES(a.tenant_id,a.store_id,p_request,oid,a.staff_id,amount,p_input->>'reference');
   result:=jsonb_build_object('id',p_request,'amountMinor',amount::text,'outstandingMinor',(available-amount)::text);
 ELSE RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_RECONCILE_COMMAND';
 END CASE;
 INSERT INTO retail.admin_command(tenant_id,store_id,request_id,actor_id,action,input,result)
 VALUES(a.tenant_id,a.store_id,p_request,a.staff_id,p_action,p_input,result);
 RETURN result;
END $$;
CREATE OR REPLACE FUNCTION retail.api_liability(p_hash text,p_order uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; received numeric; paid numeric; credits numeric; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='RECONCILE_ADMIN_REQUIRED'; END IF;
 PERFORM 1 FROM retail.purchase_order WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_order;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PURCHASE_UNAVAILABLE'; END IF;
 SELECT coalesce(sum(received_cost_minor),0),(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_payment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order),(SELECT coalesce(sum(credit_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order)
 INTO received,paid,credits FROM retail.purchase_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order;
 result:=jsonb_build_object('orderId',p_order,'receivedMinor',received::text,'paidMinor',paid::text,'outstandingMinor',(received-paid-credits)::text);
 IF credits<>0 THEN result:=result||jsonb_build_object('supplierCreditMinor',credits::text); END IF;
 RETURN result;
END $$;
CREATE OR REPLACE FUNCTION retail.api_finance_period(p_hash text,p_from date,p_to date)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; start_at timestamptz; end_at timestamptz; rev numeric; cost numeric; unknowns bigint;
 refunds numeric; reversed_cost numeric; waste numeric; adjustment numeric; expenses numeric; receipts numeric; payments numeric; credits numeric; returned_value numeric; result jsonb;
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
 SELECT coalesce(sum(-v.cost_delta) FILTER(WHERE m.kind='WASTE'),0) AS waste_total,coalesce(sum(v.cost_delta) FILTER(WHERE m.kind='ADJUST' AND NOT EXISTS(SELECT 1 FROM retail.supplier_return sr WHERE sr.tenant_id=m.tenant_id AND sr.store_id=m.store_id AND sr.id=m.request_id)),0) AS adjustment_total
 FROM retail.stock_valuation v JOIN retail.stock_movement m USING(tenant_id,store_id,request_id)
 WHERE v.tenant_id=a.tenant_id AND v.store_id=a.store_id AND m.created_at>=start_at AND m.created_at<end_at
 )
 SELECT revenue,cogs,unknown_count,refund_total,reversed,waste_total,adjustment_total,
 (SELECT coalesce(sum(amount_minor),0) FROM retail.cash_movement WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND kind='EXPENSE' AND created_at>=start_at AND created_at<end_at),
 (SELECT coalesce(sum(cost_minor),0) FROM retail.purchase_receipt WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at),
 (SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_payment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at),
 (SELECT coalesce(sum(credit_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at),
 (SELECT coalesce(sum(carrying_cost_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at)
 INTO rev,cost,unknowns,refunds,reversed_cost,waste,adjustment,expenses,receipts,payments,credits,returned_value
 FROM sales CROSS JOIN returns CROSS JOIN valuation;
 result:=jsonb_build_object('from',p_from,'to',p_to,'grossSalesMinor',rev::text,'refundMinor',refunds::text,'netSalesMinor',(rev-refunds)::text,
 'knownCostMinor',(cost-reversed_cost)::text,'unknownCostLines',unknowns::text,'grossMarginMinor',CASE WHEN unknowns=0 THEN (rev-refunds-cost+reversed_cost)::text ELSE NULL END,
 'wasteCostMinor',waste::text,'inventoryAdjustmentMinor',adjustment::text,'cashExpenseMinor',expenses::text,'receiptsMinor',receipts::text,'recordedSupplierPaymentsMinor',payments::text);
 IF credits<>0 OR returned_value<>0 THEN result:=result||jsonb_build_object('supplierCreditMinor',credits::text,'supplierReturnCostMinor',returned_value::text,'supplierReturnVarianceMinor',(credits-returned_value)::text); END IF;
 RETURN result;
END $$;
CREATE OR REPLACE FUNCTION retail.api_supply_command(p_hash text,p_request uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; old retail.admin_command; result jsonb; pid uuid; oid uuid; sid uuid; cid uuid;
 b retail.stock_balance; pl retail.purchase_line; unit retail.base_unit; ver bigint; qty bigint;
 price bigint; cost bigint; expiry date; line jsonb; active_product boolean; imported jsonb:='[]'::jsonb; code_row jsonb; scaled numeric; divisor bigint;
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
 WHEN 'receive','receive-converted' THEN
   oid:=(p_input->>'orderId')::uuid;pid:=(p_input->>'productId')::uuid;qty:=(p_input->>'quantity')::bigint;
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
