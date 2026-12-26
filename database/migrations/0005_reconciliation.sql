-- Additive reconciliation: historical cash refunds, lot counts and supplier liabilities.
BEGIN;
CREATE TABLE retail.sale_refund (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,
 sale_id uuid NOT NULL,product_id uuid NOT NULL,lot_id uuid NOT NULL,shift_id uuid NOT NULL,actor_id uuid NOT NULL,
 quantity bigint NOT NULL CHECK(quantity>0),refund_minor bigint NOT NULL CHECK(refund_minor>=0),
 cost_minor bigint NOT NULL CHECK(cost_minor>=0),reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,sale_id,product_id) REFERENCES retail.sale_line(tenant_id,store_id,sale_id,product_id),
 FOREIGN KEY(tenant_id,store_id,lot_id) REFERENCES retail.stock_lot(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,shift_id) REFERENCES retail.cash_shift(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
 FOREIGN KEY(tenant_id,store_id,id) REFERENCES retail.stock_movement(tenant_id,store_id,request_id) DEFERRABLE INITIALLY DEFERRED
);
CREATE INDEX refund_sale_line ON retail.sale_refund(tenant_id,store_id,sale_id,product_id);
CREATE INDEX refund_shift ON retail.sale_refund(tenant_id,store_id,shift_id);
CREATE TABLE retail.inventory_count (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,
 product_id uuid NOT NULL,lot_id uuid NOT NULL,actor_id uuid NOT NULL,
 expected_version bigint NOT NULL CHECK(expected_version>=0),prior_quantity bigint NOT NULL CHECK(prior_quantity>=0),
 counted_quantity bigint NOT NULL CHECK(counted_quantity>=0),quantity_delta bigint NOT NULL,
 added_cost_minor bigint CHECK(added_cost_minor>=0),
 reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,product_id) REFERENCES retail.stock_value(tenant_id,store_id,product_id),
 FOREIGN KEY(tenant_id,store_id,lot_id) REFERENCES retail.stock_lot(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
 CHECK(quantity_delta=counted_quantity-prior_quantity),
 CHECK((quantity_delta>0 AND added_cost_minor IS NOT NULL) OR (quantity_delta<=0 AND added_cost_minor IS NULL))
);
CREATE TABLE retail.supplier_payment (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,order_id uuid NOT NULL,actor_id uuid NOT NULL,
 amount_minor bigint NOT NULL CHECK(amount_minor>0),reference text NOT NULL CHECK(length(btrim(reference)) BETWEEN 1 AND 100),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),UNIQUE(tenant_id,store_id,reference),
 FOREIGN KEY(tenant_id,store_id,order_id) REFERENCES retail.purchase_order(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE INDEX supplier_payment_order ON retail.supplier_payment(tenant_id,store_id,order_id);
DO $$ DECLARE t text; BEGIN
 FOREACH t IN ARRAY ARRAY['sale_refund','inventory_count','supplier_payment'] LOOP
 EXECUTE format('CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.%I FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 EXECUTE format('CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.%I FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 END LOOP;
END $$;
-- Replacements of the two existing functions are appended below by the canonical migration.
CREATE OR REPLACE FUNCTION retail.value_stock_movement() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE v retail.stock_value; r retail.purchase_receipt; l retail.stock_lot;
 need bigint; take bigint; delta bigint; new_value bigint;
 refund retail.sale_refund; counted retail.inventory_count; original_request uuid; allocation record; previously bigint;
 today date:=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date;
BEGIN
 SELECT * INTO v FROM retail.stock_value WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND product_id=NEW.product_id FOR UPDATE;
 IF NOT FOUND THEN RETURN NEW; END IF;
 IF v.quantity::numeric+NEW.physical_delta<>NEW.physical_after THEN
   RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED';
 END IF;
 IF NEW.kind='RECEIVE' THEN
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
 ELSIF NEW.kind='ADJUST' THEN
   SELECT * INTO counted FROM retail.inventory_count WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=NEW.request_id;
   IF NOT FOUND OR counted.product_id<>NEW.product_id OR counted.actor_id<>NEW.actor_id OR counted.quantity_delta<>NEW.physical_delta THEN
     RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='TRACKED_MOVEMENT_UNSUPPORTED';
   END IF;
   UPDATE retail.stock_lot SET remaining=counted.counted_quantity WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=counted.lot_id AND product_id=NEW.product_id AND remaining=counted.prior_quantity;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
   delta:=CASE WHEN NEW.physical_delta>0 THEN counted.added_cost_minor ELSE -retail.round_cost(v.value_minor::numeric*(-NEW.physical_delta),v.quantity) END;
   INSERT INTO retail.lot_allocation VALUES(NEW.tenant_id,NEW.store_id,NEW.request_id,counted.lot_id,abs(NEW.physical_delta));
 ELSIF NEW.kind IN ('SELL','WASTE') THEN
   need:=NEW.quantity;
   FOR l IN SELECT * FROM retail.stock_lot WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND product_id=NEW.product_id
     AND remaining>0 AND (NEW.kind='WASTE' OR expires_on IS NULL OR expires_on>=today)
     ORDER BY expires_on NULLS LAST,received_at,id FOR UPDATE
   LOOP
     take:=least(need,l.remaining);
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
CREATE OR REPLACE FUNCTION retail.close_cash_shift(p_tenant uuid,p_store uuid,p_shift uuid,p_actor uuid,p_request uuid,p_counted bigint)
RETURNS retail.cash_shift LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE v retail.cash_shift; r retail.staff_role; expected bigint;
BEGIN
  r:=retail.require_actor(p_tenant,p_store,p_actor);
  IF p_request IS NULL OR p_counted IS NULL OR p_counted<0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SHIFT_CLOSE'; END IF;
  SELECT * INTO v FROM retail.cash_shift WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_shift FOR UPDATE;
  IF NOT FOUND OR (v.actor_id<>p_actor AND r<>'ADMIN') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SHIFT_FORBIDDEN'; END IF;
  IF v.closed_at IS NOT NULL THEN
    IF ROW(v.close_request_id,v.close_actor_id,v.counted_minor) IS DISTINCT FROM ROW(p_request,p_actor,p_counted) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SHIFT_ALREADY_CLOSED';
    END IF;
    RETURN v;
  END IF;
  SELECT (v.opening_minor::numeric+COALESCE(sum(CASE WHEN kind IN ('SALE','ENTRY') THEN amount_minor ELSE -amount_minor END),0)
    -(SELECT coalesce(sum(refund_minor),0) FROM retail.sale_refund WHERE tenant_id=p_tenant AND store_id=p_store AND shift_id=p_shift))::bigint
  INTO expected FROM retail.cash_movement WHERE tenant_id=p_tenant AND store_id=p_store AND shift_id=p_shift;
  UPDATE retail.cash_shift SET close_request_id=p_request,closed_at=clock_timestamp(),close_actor_id=p_actor,expected_minor=expected,counted_minor=p_counted,difference_minor=p_counted-expected
  WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_shift RETURNING * INTO v;
  INSERT INTO retail.outbox(tenant_id,store_id,event_type,aggregate_id,payload)
  VALUES(p_tenant,p_store,'cash.shift.closed.v1',p_shift,jsonb_build_object('shift_id',p_shift,'expected_minor',v.expected_minor::text,'counted_minor',v.counted_minor::text,'difference_minor',v.difference_minor::text,'closed_at',v.closed_at));
  RETURN v;
END $$;
CREATE FUNCTION retail.api_reconcile_command(p_hash text,p_request uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; old retail.admin_command; result jsonb; pid uuid; oid uuid; sid uuid; shiftid uuid; lotid uuid;
 sh retail.cash_shift; sl retail.sale_line; b retail.stock_balance; l retail.stock_lot;
 qty bigint; prior_qty bigint; prior_refund bigint; prior_cost bigint; original_cost bigint; amount bigint; cost bigint; change_qty bigint; counted bigint; added bigint; available numeric; reason text;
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
    -(SELECT coalesce(sum(refund_minor),0) FROM retail.sale_refund WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND shift_id=shiftid)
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
 WHEN 'supplier-payment' THEN
   oid:=(p_input->>'orderId')::uuid;amount:=(p_input->>'amountMinor')::bigint;
   PERFORM 1 FROM retail.purchase_order WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=oid FOR UPDATE;
   IF NOT FOUND OR amount IS NULL OR amount<=0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLIER_PAYMENT'; END IF;
   SELECT coalesce(sum(received_cost_minor),0)-(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_payment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid)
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
CREATE FUNCTION retail.api_liability(p_hash text,p_order uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; received numeric; paid numeric; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='RECONCILE_ADMIN_REQUIRED'; END IF;
 PERFORM 1 FROM retail.purchase_order WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_order;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PURCHASE_UNAVAILABLE'; END IF;
 SELECT coalesce(sum(received_cost_minor),0),(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_payment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order)
 INTO received,paid FROM retail.purchase_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order;
 result:=jsonb_build_object('orderId',p_order,'receivedMinor',received::text,'paidMinor',paid::text,'outstandingMinor',(received-paid)::text);
 RETURN result;
END $$;
CREATE FUNCTION retail.api_finance_period(p_hash text,p_from date,p_to date)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; start_at timestamptz; end_at timestamptz; rev numeric; cost numeric; unknowns bigint;
 refunds numeric; reversed_cost numeric; waste numeric; adjustment numeric; expenses numeric; receipts numeric; payments numeric;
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
 SELECT coalesce(sum(-v.cost_delta) FILTER(WHERE m.kind='WASTE'),0) AS waste_total,coalesce(sum(v.cost_delta) FILTER(WHERE m.kind='ADJUST'),0) AS adjustment_total
 FROM retail.stock_valuation v JOIN retail.stock_movement m USING(tenant_id,store_id,request_id)
 WHERE v.tenant_id=a.tenant_id AND v.store_id=a.store_id AND m.created_at>=start_at AND m.created_at<end_at
 )
 SELECT revenue,cogs,unknown_count,refund_total,reversed,waste_total,adjustment_total,
 (SELECT coalesce(sum(amount_minor),0) FROM retail.cash_movement WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND kind='EXPENSE' AND created_at>=start_at AND created_at<end_at),
 (SELECT coalesce(sum(cost_minor),0) FROM retail.purchase_receipt WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at),
 (SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_payment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at)
 INTO rev,cost,unknowns,refunds,reversed_cost,waste,adjustment,expenses,receipts,payments
 FROM sales CROSS JOIN returns CROSS JOIN valuation;
 RETURN jsonb_build_object('from',p_from,'to',p_to,'grossSalesMinor',rev::text,'refundMinor',refunds::text,'netSalesMinor',(rev-refunds)::text,
 'knownCostMinor',(cost-reversed_cost)::text,'unknownCostLines',unknowns::text,'grossMarginMinor',CASE WHEN unknowns=0 THEN (rev-refunds-cost+reversed_cost)::text ELSE NULL END,
 'wasteCostMinor',waste::text,'inventoryAdjustmentMinor',adjustment::text,'cashExpenseMinor',expenses::text,'receiptsMinor',receipts::text,'recordedSupplierPaymentsMinor',payments::text);
END $$;
CREATE OR REPLACE FUNCTION retail.api_supply_report(p_hash text,p_product uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SUPPLY_ADMIN_REQUIRED'; END IF;
 SELECT jsonb_build_object('id',p.id,'sku',p.sku,'quantity',coalesce(b.on_hand,0)::text,'valuationKnown',v.product_id IS NOT NULL,'stockVersion',coalesce(b.version,0)::text,
   'valueMinor',v.value_minor::text,'minimum',v.minimum::text,'maximum',v.maximum::text,
   'sellable',CASE WHEN v.product_id IS NULL THEN NULL ELSE (SELECT coalesce(sum(l.remaining),0)::text FROM retail.stock_lot l WHERE l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND l.product_id=p.id AND (l.expires_on IS NULL OR l.expires_on>=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date)) END,
   'alert',CASE WHEN v.product_id IS NULL THEN 'UNKNOWN' WHEN COALESCE(q.sellable,0)=0 THEN 'OUT' WHEN q.sellable<v.minimum THEN 'LOW' WHEN q.sellable>v.maximum THEN 'EXCESS' ELSE 'NORMAL' END,
   'lotCount',(SELECT count(*)::text FROM retail.stock_lot l WHERE l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND l.product_id=p.id AND l.remaining>0),
   'lots',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',l.id,'batch',l.batch,'expiresOn',l.expires_on,'remaining',l.remaining::text) ORDER BY l.expires_on NULLS LAST,l.received_at,l.id),'[]'::jsonb) FROM (SELECT * FROM retail.stock_lot lot WHERE lot.tenant_id=a.tenant_id AND lot.store_id=a.store_id AND lot.product_id=p.id AND lot.remaining>0 ORDER BY lot.expires_on NULLS LAST,lot.received_at,lot.id LIMIT 100) l),
   'sales',(SELECT jsonb_build_object('revenueMinor',coalesce(sum(c.line_total_minor),0)::text,'knownCostMinor',coalesce(sum(c.cost_minor),0)::text,'unknownCostLines',(count(*) FILTER(WHERE c.cost_minor IS NULL))::text,'grossMarginMinor',CASE WHEN count(*) FILTER(WHERE c.cost_minor IS NULL)=0 THEN coalesce(sum(c.gross_margin_minor),0)::text ELSE NULL END) FROM retail.sale_cost c WHERE c.tenant_id=a.tenant_id AND c.store_id=a.store_id AND c.product_id=p.id),
   'refundMinor',(SELECT coalesce(sum(refund_minor),0)::text FROM retail.sale_refund WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=p.id),
   'returnedCostMinor',(SELECT coalesce(sum(cost_minor),0)::text FROM retail.sale_refund WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=p.id),
   'wasteCostMinor',(SELECT coalesce(sum(-sv.cost_delta),0)::text FROM retail.stock_valuation sv JOIN retail.stock_movement sm USING(tenant_id,store_id,request_id) WHERE sv.tenant_id=a.tenant_id AND sv.store_id=a.store_id AND sv.product_id=p.id AND sm.kind='WASTE'))
 INTO result FROM retail.product p LEFT JOIN retail.stock_balance b ON b.tenant_id=p.tenant_id AND b.product_id=p.id AND b.store_id=a.store_id
 LEFT JOIN retail.stock_value v ON v.tenant_id=p.tenant_id AND v.product_id=p.id AND v.store_id=a.store_id
 LEFT JOIN LATERAL (SELECT coalesce(sum(l.remaining),0) AS sellable FROM retail.stock_lot l WHERE l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND l.product_id=p.id AND (l.expires_on IS NULL OR l.expires_on>=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date)) q ON true
 WHERE p.tenant_id=a.tenant_id AND p.id=p_product;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLY_PRODUCT_UNAVAILABLE'; END IF;
 RETURN result;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
