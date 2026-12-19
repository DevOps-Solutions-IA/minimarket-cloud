BEGIN;
CREATE TABLE retail.sale_cancellation (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,sale_id uuid NOT NULL,shift_id uuid NOT NULL,actor_id uuid NOT NULL,
 reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),UNIQUE(tenant_id,store_id,sale_id),
 FOREIGN KEY(tenant_id,store_id,sale_id) REFERENCES retail.sale(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,shift_id) REFERENCES retail.cash_shift(tenant_id,store_id,id)
);
CREATE TABLE retail.completed_payment_refund (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,confirmation_id uuid NOT NULL,cancellation_id uuid NOT NULL,
 provider text NOT NULL,reference text NOT NULL CHECK(length(btrim(reference)) BETWEEN 1 AND 200),
 evidence_sha256 text NOT NULL CHECK(evidence_sha256 ~ '^[a-f0-9]{64}$'),
 amount_minor bigint NOT NULL CHECK(amount_minor>0),refunded_at timestamptz NOT NULL,
 PRIMARY KEY(tenant_id,store_id,confirmation_id),UNIQUE(provider,reference),
 FOREIGN KEY(tenant_id,store_id,confirmation_id) REFERENCES retail.sale_payment(tenant_id,store_id,confirmation_id)
);
ALTER TABLE retail.sale_refund ADD COLUMN cash_refund_minor bigint CHECK(cash_refund_minor>=0 AND cash_refund_minor<=refund_minor), ADD COLUMN cancellation_id uuid;
CREATE TABLE retail.daily_closure (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,day date NOT NULL,id uuid NOT NULL,actor_id uuid NOT NULL,
 snapshot jsonb NOT NULL,created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,day),UNIQUE(tenant_id,store_id,id)
);
DO $$ DECLARE t text; BEGIN
 FOREACH t IN ARRAY ARRAY['sale_cancellation','completed_payment_refund','daily_closure'] LOOP
 EXECUTE format('CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.%I FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 EXECUTE format('CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.%I FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 END LOOP;
END $$;
CREATE FUNCTION retail.record_completed_refund(p_tenant uuid,p_store uuid,p_confirmation uuid,p_cancel uuid,p_amount bigint,p_ref text,p_digest text,p_at timestamptz)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE c retail.payment_confirmation; old retail.completed_payment_refund; sid uuid;
BEGIN
 SELECT pc.* INTO c FROM retail.payment_confirmation pc JOIN retail.sale_payment sp ON sp.tenant_id=pc.tenant_id AND sp.store_id=pc.store_id AND sp.confirmation_id=pc.id WHERE pc.tenant_id=p_tenant AND pc.store_id=p_store AND pc.id=p_confirmation;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PAYMENT_NOT_CONFIRMED'; END IF;
 SELECT sale_id INTO STRICT sid FROM retail.sale_payment WHERE tenant_id=p_tenant AND store_id=p_store AND confirmation_id=p_confirmation;
 IF p_cancel IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMPLETED_REFUND'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('cancel-id:'||p_tenant||':'||p_store||':'||p_cancel,0));
 PERFORM pg_advisory_xact_lock(hashtextextended('cancel:'||p_tenant||':'||p_store||':'||sid,0));
 SELECT * INTO old FROM retail.completed_payment_refund WHERE tenant_id=p_tenant AND store_id=p_store AND confirmation_id=p_confirmation;
 IF FOUND THEN
  IF ROW(old.cancellation_id,old.amount_minor,old.reference,old.evidence_sha256,old.refunded_at) IS DISTINCT FROM ROW(p_cancel,p_amount,p_ref,p_digest,p_at) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  RETURN p_confirmation;
 END IF;
 IF EXISTS(SELECT 1 FROM retail.sale_cancellation WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_cancel AND sale_id<>sid) OR EXISTS(SELECT 1 FROM retail.completed_payment_refund r JOIN retail.sale_payment sp USING(tenant_id,store_id,confirmation_id) WHERE r.tenant_id=p_tenant AND r.store_id=p_store AND r.cancellation_id=p_cancel AND sp.sale_id<>sid) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 IF p_cancel IS NULL OR p_amount IS DISTINCT FROM c.amount_minor OR p_at IS NULL OR p_at<c.confirmed_at OR p_at>clock_timestamp()+interval '1 minute' OR EXISTS(SELECT 1 FROM retail.sale_cancellation WHERE tenant_id=p_tenant AND store_id=p_store AND sale_id=sid) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMPLETED_REFUND'; END IF;
 INSERT INTO retail.completed_payment_refund VALUES(p_tenant,p_store,p_confirmation,p_cancel,c.provider,p_ref,p_digest,p_amount,p_at);
 RETURN p_confirmation;
END $$;
CREATE OR REPLACE FUNCTION retail.guard_cash_refund_tender() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
BEGIN
 IF NEW.cancellation_id IS NOT NULL THEN
  IF NOT EXISTS(SELECT 1 FROM retail.sale_cancellation c WHERE c.tenant_id=NEW.tenant_id AND c.store_id=NEW.store_id AND c.id=NEW.cancellation_id AND c.sale_id=NEW.sale_id AND c.shift_id=NEW.shift_id AND c.actor_id=NEW.actor_id) OR NEW.cash_refund_minor IS NULL THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='INVALID_CANCELLATION'; END IF;
 ELSIF NEW.cash_refund_minor IS NOT NULL OR EXISTS(SELECT 1 FROM retail.sale WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=NEW.sale_id AND noncash_minor>0) THEN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='MIXED_REFUND_UNSUPPORTED';
 END IF;
 RETURN NEW;
END $$;
CREATE FUNCTION retail.api_cancel_sale(p_hash text,p_request uuid,p_sale uuid,p_shift uuid,p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;s retail.sale;sh retail.cash_shift;old retail.sale_cancellation;l retail.sale_line;al record;
 original_cost bigint; running_qty bigint; line_refund bigint; line_cost bigint; total_refunded bigint:=0; cash_refunded bigint:=0; cash_part bigint; amount bigint; cost bigint; req uuid; available numeric; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_request IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CANCELLATION'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('cancel-id:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 PERFORM pg_advisory_xact_lock(hashtextextended('cancel:'||a.tenant_id||':'||a.store_id||':'||p_sale,0));
 IF EXISTS(SELECT 1 FROM retail.completed_payment_refund r JOIN retail.sale_payment sp USING(tenant_id,store_id,confirmation_id) WHERE r.tenant_id=a.tenant_id AND r.store_id=a.store_id AND r.cancellation_id=p_request AND sp.sale_id<>p_sale) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 SELECT * INTO s FROM retail.sale WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_sale;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='REFUND_SALE_UNAVAILABLE'; END IF;
 SELECT * INTO old FROM retail.sale_cancellation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND sale_id=p_sale;
 result:=jsonb_build_object('id',p_request,'saleId',p_sale,'refundMinor',s.total_minor::text,'cashRefundMinor',(s.total_minor-s.noncash_minor)::text,'electronicRefundMinor',s.noncash_minor::text);
 IF FOUND THEN
  IF ROW(old.id,old.shift_id,old.actor_id,old.reason) IS DISTINCT FROM ROW(p_request,p_shift,a.staff_id,p_reason) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  RETURN result;
 END IF;
 SELECT * INTO sh FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_shift FOR UPDATE;
 IF NOT FOUND OR sh.closed_at IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_CLOSED'; END IF;
 PERFORM 1 FROM retail.sale_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND sale_id=p_sale ORDER BY product_id FOR UPDATE;
 IF EXISTS(SELECT 1 FROM retail.sale_refund WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND sale_id=p_sale) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SALE_ALREADY_PARTIALLY_REFUNDED'; END IF;
 IF EXISTS(SELECT 1 FROM retail.sale_payment sp JOIN retail.payment_confirmation pc ON pc.tenant_id=sp.tenant_id AND pc.store_id=sp.store_id AND pc.id=sp.confirmation_id LEFT JOIN retail.completed_payment_refund pr ON pr.tenant_id=sp.tenant_id AND pr.store_id=sp.store_id AND pr.confirmation_id=sp.confirmation_id AND pr.cancellation_id=p_request AND pr.amount_minor=pc.amount_minor WHERE sp.tenant_id=a.tenant_id AND sp.store_id=a.store_id AND sp.sale_id=p_sale AND pr.confirmation_id IS NULL) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='ELECTRONIC_REFUND_REQUIRED'; END IF;
 SELECT sh.opening_minor::numeric+coalesce(sum(CASE WHEN kind IN ('SALE','ENTRY') THEN amount_minor ELSE -amount_minor END),0)-(SELECT coalesce(sum(coalesce(cash_refund_minor,refund_minor)),0) FROM retail.sale_refund WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND shift_id=p_shift) INTO available FROM retail.cash_movement WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND shift_id=p_shift;
 IF s.total_minor-s.noncash_minor>available THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='REFUND_CASH_INSUFFICIENT'; END IF;
 INSERT INTO retail.sale_cancellation(tenant_id,store_id,id,sale_id,shift_id,actor_id,reason) VALUES(a.tenant_id,a.store_id,p_request,p_sale,p_shift,a.staff_id,p_reason);
 FOR l IN SELECT * FROM retail.sale_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND sale_id=p_sale ORDER BY product_id LOOP
  SELECT -cost_delta INTO original_cost FROM retail.stock_valuation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=l.stock_request_id;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='REFUND_UNKNOWN_COST'; END IF;
  running_qty:=0;line_refund:=0;line_cost:=0;
  FOR al IN SELECT la.lot_id,la.quantity,sl.expires_on FROM retail.lot_allocation la JOIN retail.stock_lot sl ON sl.tenant_id=la.tenant_id AND sl.store_id=la.store_id AND sl.id=la.lot_id WHERE la.tenant_id=a.tenant_id AND la.store_id=a.store_id AND la.request_id=l.stock_request_id ORDER BY la.lot_id LOOP
   IF al.expires_on<(clock_timestamp() AT TIME ZONE 'America/Bogota')::date THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='REFUND_LOT_EXPIRED'; END IF;
   running_qty:=running_qty+al.quantity;
   amount:=retail.round_cost(l.line_total_minor::numeric*running_qty,l.quantity)-line_refund;
   cost:=retail.round_cost(original_cost::numeric*running_qty,l.quantity)-line_cost;
   line_refund:=line_refund+amount;line_cost:=line_cost+cost;total_refunded:=total_refunded+amount;
   cash_part:=CASE WHEN s.total_minor=0 THEN 0 ELSE retail.round_cost((s.total_minor-s.noncash_minor)::numeric*total_refunded,s.total_minor)-cash_refunded END;
   cash_refunded:=cash_refunded+cash_part;req:=gen_random_uuid();
   INSERT INTO retail.sale_refund(tenant_id,store_id,id,sale_id,product_id,lot_id,shift_id,actor_id,quantity,refund_minor,cost_minor,reason,cash_refund_minor,cancellation_id)
   VALUES(a.tenant_id,a.store_id,req,p_sale,l.product_id,al.lot_id,p_shift,a.staff_id,al.quantity,amount,cost,p_reason,cash_part,p_request);
   PERFORM retail.apply_stock_movement(a.tenant_id,a.store_id,l.product_id,req,a.staff_id,'RETURN',al.quantity,'cancel:'||p_sale);
  END LOOP;
  IF running_qty<>l.quantity OR line_refund<>l.line_total_minor OR line_cost<>original_cost THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
 END LOOP;
 IF total_refunded<>s.total_minor OR cash_refunded<>s.total_minor-s.noncash_minor THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
 RETURN result;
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
  IF EXISTS(SELECT 1 FROM retail.suspended_cart WHERE tenant_id=p_tenant AND store_id=p_store AND shift_id=p_shift AND status='HELD') THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_HAS_HELD_CARTS'; END IF;
  SELECT (v.opening_minor::numeric+COALESCE(sum(CASE WHEN kind IN ('SALE','ENTRY') THEN amount_minor ELSE -amount_minor END),0)
    -(SELECT coalesce(sum(coalesce(cash_refund_minor,refund_minor)),0) FROM retail.sale_refund WHERE tenant_id=p_tenant AND store_id=p_store AND shift_id=p_shift))::bigint
  INTO expected FROM retail.cash_movement WHERE tenant_id=p_tenant AND store_id=p_store AND shift_id=p_shift;
  UPDATE retail.cash_shift SET close_request_id=p_request,closed_at=clock_timestamp(),close_actor_id=p_actor,expected_minor=expected,counted_minor=p_counted,difference_minor=p_counted-expected
  WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_shift RETURNING * INTO v;
  INSERT INTO retail.outbox(tenant_id,store_id,event_type,aggregate_id,payload)
  VALUES(p_tenant,p_store,'cash.shift.closed.v1',p_shift,jsonb_build_object('shift_id',p_shift,'expected_minor',v.expected_minor::text,'counted_minor',v.counted_minor::text,'difference_minor',v.difference_minor::text,'closed_at',v.closed_at));
  RETURN v;
END $$;
CREATE OR REPLACE FUNCTION retail.api_cash_daily(p_hash text,p_day date)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; start_at timestamptz; end_at timestamptz; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='CASH_ADMIN_REQUIRED'; END IF;
 IF p_day IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_FINANCE_PERIOD'; END IF;
 start_at:=p_day::timestamp AT TIME ZONE 'America/Bogota'; end_at:=(p_day+1)::timestamp AT TIME ZONE 'America/Bogota';
 WITH shifts AS (
 SELECT id,opening_minor,expected_minor,counted_minor,difference_minor FROM retail.cash_shift
 WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND closed_at>=start_at AND closed_at<end_at
 ), totals AS (
 SELECT count(*) AS n,coalesce(sum(opening_minor),0) AS opening,coalesce(sum(expected_minor),0) AS expected,coalesce(sum(counted_minor),0) AS counted,coalesce(sum(difference_minor),0) AS difference FROM shifts
 ), movements AS (
 SELECT coalesce(sum(m.amount_minor) FILTER(WHERE m.kind='SALE'),0) AS sales,coalesce(sum(m.amount_minor) FILTER(WHERE m.kind='ENTRY'),0) AS entries,coalesce(sum(m.amount_minor) FILTER(WHERE m.kind='WITHDRAWAL'),0) AS withdrawals,coalesce(sum(m.amount_minor) FILTER(WHERE m.kind='EXPENSE'),0) AS expenses
 FROM retail.cash_movement m JOIN shifts s ON s.id=m.shift_id WHERE m.tenant_id=a.tenant_id AND m.store_id=a.store_id
 ), refunds AS (
 SELECT coalesce(sum(coalesce(r.cash_refund_minor,r.refund_minor)),0) AS amount FROM retail.sale_refund r JOIN shifts s ON s.id=r.shift_id WHERE r.tenant_id=a.tenant_id AND r.store_id=a.store_id
 )
 SELECT jsonb_build_object('day',p_day,'basis','SHIFT_CLOSE_DATE','closedShifts',n::text,'openingMinor',opening::text,'salesMinor',sales::text,'refundMinor',amount::text,'entriesMinor',entries::text,'withdrawalsMinor',withdrawals::text,'expensesMinor',expenses::text,'expectedMinor',expected::text,'countedMinor',counted::text,'differenceMinor',difference::text,'ledgerDifferenceMinor',(expected-opening-sales+amount-entries+withdrawals+expenses)::text)
 INTO result FROM totals CROSS JOIN movements CROSS JOIN refunds;
 RETURN result;
END $$;
CREATE OR REPLACE FUNCTION retail.api_reconcile_command(p_hash text,p_request uuid,p_action text,p_input jsonb)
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
CREATE OR REPLACE FUNCTION retail.api_cart_command(p_hash text,p_request uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; old retail.cart_command; sh retail.cash_shift; c retail.suspended_cart; ln jsonb; pid uuid; qty bigint; ver bigint; current_ver bigint; req uuid; result jsonb; sale retail.sale; ttl integer;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_request IS NULL OR p_action IS NULL OR jsonb_typeof(p_input) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CART'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('cart:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 SELECT * INTO old FROM retail.cart_command WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 IF FOUND THEN
   IF ROW(old.actor_id,old.action,old.input) IS DISTINCT FROM ROW(a.staff_id,p_action,p_input) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
   RETURN old.result;
 END IF;
 IF p_action='checkout-mixed' THEN PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||p_request,0)); END IF;
 SELECT * INTO sh FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=(p_input->>'shiftId')::uuid FOR UPDATE;
 IF NOT FOUND OR sh.actor_id<>a.staff_id THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SHIFT_FORBIDDEN'; END IF;
 IF sh.closed_at IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_CLOSED'; END IF;
 IF p_action='hold' THEN
   ttl:=(p_input->>'ttlSeconds')::integer;
   IF ttl IS NULL OR ttl NOT BETWEEN 30 AND 1800 OR jsonb_typeof(p_input->'lines') IS DISTINCT FROM 'array' OR jsonb_array_length(p_input->'lines') NOT BETWEEN 1 AND 50 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CART'; END IF;
   IF (SELECT count(DISTINCT value->>'product_id') FROM jsonb_array_elements(p_input->'lines'))<>jsonb_array_length(p_input->'lines') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='DUPLICATE_CHECKOUT_PRODUCT'; END IF;
   IF (SELECT count(*) FROM retail.suspended_cart WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND shift_id=sh.id AND status='HELD')>=20 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CART_LIMIT'; END IF;
   INSERT INTO retail.suspended_cart(tenant_id,store_id,id,shift_id,actor_id,request_lines,expires_at)
    VALUES(a.tenant_id,a.store_id,p_request,sh.id,a.staff_id,p_input->'lines',clock_timestamp()+make_interval(secs=>ttl)) RETURNING * INTO c;
   FOR ln IN SELECT value FROM jsonb_array_elements(c.request_lines) ORDER BY value->>'product_id' LOOP
     IF jsonb_typeof(ln)<>'object' OR NOT (ln ?& ARRAY['product_id','quantity','price_version']) OR (ln-ARRAY['product_id','quantity','price_version'])<>'{}'::jsonb THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CART'; END IF;
     pid:=(ln->>'product_id')::uuid;qty:=(ln->>'quantity')::bigint;ver:=(ln->>'price_version')::bigint;
     IF qty IS NULL OR qty<=0 OR ver IS NULL OR ver<=0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CART'; END IF;
     SELECT cp.version INTO current_ver FROM retail.current_price cp JOIN retail.product p ON p.tenant_id=cp.tenant_id AND p.id=cp.product_id
      WHERE cp.tenant_id=a.tenant_id AND cp.store_id=a.store_id AND cp.product_id=pid AND p.active FOR SHARE OF cp,p;
     IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PRICE_UNAVAILABLE'; END IF;
     IF current_ver<>ver THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='STALE_PRICE'; END IF;
     IF NOT EXISTS(SELECT 1 FROM retail.stock_value WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CART_TRACKED_STOCK_REQUIRED'; END IF;
     INSERT INTO retail.cart_line VALUES(a.tenant_id,a.store_id,c.id,pid,qty,ver);
     req:=gen_random_uuid();
     INSERT INTO retail.cart_stock_event VALUES(a.tenant_id,a.store_id,req,c.id,pid,a.staff_id,'RESERVE',qty);
     PERFORM retail.apply_stock_movement(a.tenant_id,a.store_id,pid,req,a.staff_id,'RESERVE',qty,'cart:'||c.id);
   END LOOP;
   result:=jsonb_build_object('id',c.id,'status','HELD','expiresAt',c.expires_at);
 ELSE
   SELECT * INTO c FROM retail.suspended_cart WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=(p_input->>'cartId')::uuid AND shift_id=sh.id AND actor_id=a.staff_id FOR UPDATE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='CART_FORBIDDEN'; END IF;
   IF c.status<>'HELD' THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CART_NOT_HELD'; END IF;
   IF p_action='release' THEN
     PERFORM retail.release_cart_stock(a.tenant_id,a.store_id,c.id,a.staff_id);
     UPDATE retail.suspended_cart SET status=CASE WHEN expires_at<=clock_timestamp() THEN 'EXPIRED' ELSE 'RELEASED' END,finished_at=clock_timestamp()
      WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=c.id RETURNING * INTO c;
     result:=jsonb_build_object('id',c.id,'status',c.status);
   ELSIF p_action IN ('checkout','checkout-mixed') THEN
     IF c.expires_at<=clock_timestamp() OR EXISTS(SELECT 1 FROM retail.cart_lot cl JOIN retail.stock_lot l ON l.tenant_id=cl.tenant_id AND l.store_id=cl.store_id AND l.id=cl.lot_id WHERE cl.tenant_id=a.tenant_id AND cl.store_id=a.store_id AND cl.cart_id=c.id AND l.expires_on<(clock_timestamp() AT TIME ZONE 'America/Bogota')::date) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CART_EXPIRED'; END IF;
     -- Release and sale run inside the same transaction under balance locks.
     -- Recheck prices and allocate free FEFO lots through the existing checkout.
     PERFORM retail.release_cart_stock(a.tenant_id,a.store_id,c.id,a.staff_id);
     IF p_action='checkout-mixed' THEN
       IF jsonb_typeof(p_input->'paymentIds') IS DISTINCT FROM 'array' OR jsonb_array_length(p_input->'paymentIds') NOT BETWEEN 1 AND 10 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PAYMENT_SELECTION'; END IF;
       IF EXISTS(SELECT 1 FROM retail.sale WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
       sale:=retail.checkout_tenders(a.tenant_id,a.store_id,sh.id,a.staff_id,p_request,c.request_lines,(p_input->>'receivedMinor')::bigint,p_input->'paymentIds');
     ELSE
       sale:=retail.checkout_cash(a.tenant_id,a.store_id,sh.id,a.staff_id,gen_random_uuid(),c.request_lines,(p_input->>'receivedMinor')::bigint);
     END IF;
     UPDATE retail.suspended_cart SET status='SOLD',finished_at=clock_timestamp(),sale_id=sale.id WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=c.id;
     result:=jsonb_build_object('id',c.id,'status','SOLD','saleId',sale.id,'totalMinor',sale.total_minor::text,'changeMinor',sale.change_minor::text);
     IF p_action='checkout-mixed' THEN result:=result||jsonb_build_object('cashMinor',(sale.total_minor-sale.noncash_minor)::text,'noncashMinor',sale.noncash_minor::text); END IF;
   ELSE RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CART'; END IF;
 END IF;
 INSERT INTO retail.cart_command VALUES(a.tenant_id,a.store_id,p_request,a.staff_id,p_action,p_input,result,clock_timestamp());
 RETURN result;
END $$;
CREATE FUNCTION retail.api_finalize_day(p_hash text,p_request uuid,p_day date)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;old retail.daily_closure; cutoff timestamptz; snapshot jsonb; cash jsonb; payment jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_request IS NULL OR p_day IS NULL OR p_day>=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CLOSURE_DAY'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('daily:'||a.tenant_id||':'||a.store_id||':'||p_day,0));
 SELECT * INTO old FROM retail.daily_closure WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND day=p_day;
 IF FOUND THEN
  IF old.id<>p_request OR old.actor_id<>a.staff_id THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='DAY_ALREADY_FINALIZED'; END IF;
  RETURN old.snapshot;
 END IF;
 cutoff:=(p_day+1)::timestamp AT TIME ZONE 'America/Bogota';
 IF EXISTS(SELECT 1 FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND opened_at<cutoff AND closed_at IS NULL) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='DAY_HAS_OPEN_SHIFTS'; END IF;
 IF EXISTS(SELECT 1 FROM retail.payment_confirmation c WHERE c.tenant_id=a.tenant_id AND c.store_id=a.store_id AND c.confirmed_at<cutoff AND NOT EXISTS(SELECT 1 FROM retail.sale_payment sp WHERE sp.tenant_id=c.tenant_id AND sp.store_id=c.store_id AND sp.confirmation_id=c.id) AND NOT EXISTS(SELECT 1 FROM retail.payment_reversal r WHERE r.tenant_id=c.tenant_id AND r.store_id=c.store_id AND r.confirmation_id=c.id)) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='DAY_HAS_UNAPPLIED_PAYMENTS'; END IF;
 IF EXISTS(SELECT 1 FROM retail.completed_payment_refund p WHERE p.tenant_id=a.tenant_id AND p.store_id=a.store_id AND p.refunded_at<cutoff AND NOT EXISTS(SELECT 1 FROM retail.sale_cancellation c JOIN retail.sale_payment sp ON sp.tenant_id=c.tenant_id AND sp.store_id=c.store_id AND sp.sale_id=c.sale_id WHERE c.tenant_id=p.tenant_id AND c.store_id=p.store_id AND c.id=p.cancellation_id AND sp.confirmation_id=p.confirmation_id)) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='DAY_HAS_PENDING_REFUNDS'; END IF;
 cash:=retail.api_cash_daily(p_hash,p_day);payment:=retail.api_payment_daily(p_hash,p_day);
 IF cash->>'ledgerDifferenceMinor'<>'0' THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CASH_LEDGER_DIVERGED'; END IF;
 snapshot:=jsonb_build_object('id',p_request,'day',p_day,'finalizedAt',clock_timestamp(),'cash',cash,'payments',payment,'finance',retail.api_finance_period(p_hash,p_day,p_day));
 INSERT INTO retail.daily_closure(tenant_id,store_id,day,id,actor_id,snapshot) VALUES(a.tenant_id,a.store_id,p_day,p_request,a.staff_id,snapshot);
 RETURN snapshot;
END $$;
CREATE FUNCTION retail.api_get_final_day(p_hash text,p_day date)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;v jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 SELECT snapshot INTO v FROM retail.daily_closure WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND day=p_day;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='CLOSURE_UNAVAILABLE'; END IF;
 RETURN v;
END $$;

CREATE TABLE retail.staff_admin_event (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,actor_id uuid NOT NULL,target_id uuid NOT NULL,
 action text NOT NULL CHECK(action IN ('create','create-admin','reset','activate','deactivate','recovery-issue','recovery-use')),created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id)
);
CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.staff_admin_event FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.staff_admin_event FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE FUNCTION retail.api_staff_manage(p_hash text,p_request uuid,p_action text,p_target uuid,p_username text,p_password_hash text,p_version bigint,p_mfa text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; c retail.credential; target retail.staff; v bigint;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' OR NOT EXISTS(SELECT 1 FROM retail.auth_session WHERE token_hash=p_hash AND created_at>=clock_timestamp()-interval '5 minutes') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FRESH_ADMIN_REQUIRED'; END IF;
 IF p_request IS NULL OR p_target IS NULL OR p_action IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STAFF_COMMAND'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('staff-admin:'||a.tenant_id||':'||p_target,0));
 IF EXISTS(SELECT 1 FROM retail.staff_admin_event WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_request) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 IF p_action IN ('create','create-admin') THEN
  IF (p_action='create-admin') IS DISTINCT FROM (p_mfa IS NOT NULL) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STAFF_COMMAND'; END IF;
  INSERT INTO retail.staff(tenant_id,id,role) VALUES(a.tenant_id,p_target,CASE WHEN p_action='create-admin' THEN 'ADMIN'::retail.staff_role ELSE 'CASHIER'::retail.staff_role END);
  INSERT INTO retail.staff_store(tenant_id,store_id,staff_id) VALUES(a.tenant_id,a.store_id,p_target);
  INSERT INTO retail.credential(tenant_id,staff_id,username,password_hash,mfa_ciphertext) VALUES(a.tenant_id,p_target,p_username,p_password_hash,p_mfa);
  v:=1;
 ELSE
  SELECT st.* INTO target FROM retail.staff st JOIN retail.staff_store m ON m.tenant_id=st.tenant_id AND m.staff_id=st.id WHERE st.tenant_id=a.tenant_id AND st.id=p_target AND st.role='CASHIER' AND m.store_id=a.store_id FOR UPDATE OF st;
  IF NOT FOUND OR EXISTS(SELECT 1 FROM retail.staff_store WHERE tenant_id=a.tenant_id AND staff_id=p_target AND store_id<>a.store_id) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='STAFF_SCOPE_DENIED'; END IF;
  SELECT * INTO STRICT c FROM retail.credential WHERE tenant_id=a.tenant_id AND staff_id=p_target FOR UPDATE;
  IF c.version IS DISTINCT FROM p_version THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='STALE_CREDENTIAL_VERSION'; END IF;
  IF p_action='reset' THEN
   IF c.mfa_ciphertext IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='MFA_RECOVERY_REQUIRED'; END IF;
   UPDATE retail.credential SET password_hash=p_password_hash WHERE tenant_id=a.tenant_id AND staff_id=p_target RETURNING version INTO v;
   UPDATE retail.auth_session SET revoked_at=clock_timestamp() WHERE tenant_id=a.tenant_id AND staff_id=p_target AND revoked_at IS NULL;
  ELSIF p_action IN ('activate','deactivate') THEN
   IF p_action='deactivate' AND EXISTS(SELECT 1 FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND actor_id=p_target AND closed_at IS NULL) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='STAFF_HAS_OPEN_SHIFT'; END IF;
   UPDATE retail.staff_store SET active=(p_action='activate') WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND staff_id=p_target;
   v:=c.version;
  ELSE RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STAFF_COMMAND';
  END IF;
 END IF;
 INSERT INTO retail.staff_admin_event VALUES(a.tenant_id,a.store_id,p_request,a.staff_id,p_target,p_action,clock_timestamp());
 RETURN jsonb_build_object('id',p_target,'version',v::text);
END $$;
CREATE FUNCTION retail.api_staff_list(p_hash text,p_after uuid,p_limit integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_LIMIT'; END IF;
 SELECT coalesce(jsonb_agg(to_jsonb(q) ORDER BY q.id),'[]'::jsonb) INTO result FROM (SELECT st.id,c.username,st.role::text AS role,(st.active AND m.active) AS active,c.version::text AS version FROM retail.staff st JOIN retail.staff_store m ON m.tenant_id=st.tenant_id AND m.staff_id=st.id JOIN retail.credential c ON c.tenant_id=st.tenant_id AND c.staff_id=st.id WHERE st.tenant_id=a.tenant_id AND m.store_id=a.store_id AND (p_after IS NULL OR st.id>p_after) ORDER BY st.id LIMIT p_limit) q;
 RETURN result;
END $$;
-- Read-side analytics from canonical persistent transactions, not simulated datasets.
CREATE FUNCTION retail.api_analytics(p_hash text,p_from date,p_to date,p_limit integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;start_at timestamptz;end_at timestamptz;result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_from IS NULL OR p_to IS NULL OR p_to<p_from OR p_to-p_from>365 OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_FINANCE_PERIOD'; END IF;
 start_at:=p_from::timestamp AT TIME ZONE 'America/Bogota';end_at:=(p_to+1)::timestamp AT TIME ZONE 'America/Bogota';
 WITH sales AS (
 SELECT l.product_id,sum(l.quantity) AS qty,sum(l.line_total_minor) AS revenue,coalesce(sum(-v.cost_delta),0) AS cost,count(*) FILTER(WHERE v.request_id IS NULL) AS unknown
 FROM retail.sale_line l JOIN retail.sale s ON s.tenant_id=l.tenant_id AND s.store_id=l.store_id AND s.id=l.sale_id
 LEFT JOIN retail.stock_valuation v ON v.tenant_id=l.tenant_id AND v.store_id=l.store_id AND v.request_id=l.stock_request_id
 WHERE l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND s.created_at>=start_at AND s.created_at<end_at GROUP BY l.product_id
 ), refunds AS (
 SELECT product_id,sum(quantity) AS qty,sum(refund_minor) AS revenue,sum(cost_minor) AS cost FROM retail.sale_refund
 WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at GROUP BY product_id
 ), items AS (
 SELECT p.id,p.sku,p.name,p.base_unit::text AS unit,coalesce(s.qty,0)-coalesce(r.qty,0) AS qty,
 coalesce(s.revenue,0)-coalesce(r.revenue,0) AS revenue,
 CASE WHEN coalesce(s.unknown,0)=0 THEN coalesce(s.cost,0)-coalesce(r.cost,0) ELSE NULL END AS cost
 FROM retail.product p LEFT JOIN sales s ON s.product_id=p.id LEFT JOIN refunds r ON r.product_id=p.id
 WHERE p.tenant_id=a.tenant_id AND (s.product_id IS NOT NULL OR r.product_id IS NOT NULL)
 ), ranked AS (
 SELECT *,rank() OVER(ORDER BY revenue DESC) AS revenue_rank,rank() OVER(PARTITION BY unit ORDER BY qty DESC) AS quantity_rank
 FROM items
 ), alerts AS (
 SELECT p.id,p.sku,p.name,p.base_unit::text AS unit,coalesce(q.available,0) AS available,v.minimum,v.maximum,q.nearest,
 CASE WHEN coalesce(q.available,0)=0 THEN 'OUT' WHEN q.available<=v.minimum THEN 'LOW' WHEN q.available>v.maximum THEN 'EXCESS' ELSE 'NORMAL' END AS state
 FROM retail.stock_value v JOIN retail.product p ON p.tenant_id=v.tenant_id AND p.id=v.product_id
 LEFT JOIN LATERAL (SELECT coalesce(sum(l.remaining-l.reserved) FILTER(WHERE l.expires_on IS NULL OR l.expires_on>=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date),0) AS available,min(l.expires_on) FILTER(WHERE l.remaining>0) AS nearest FROM retail.stock_lot l WHERE l.tenant_id=v.tenant_id AND l.store_id=v.store_id AND l.product_id=v.product_id) q ON true
 WHERE v.tenant_id=a.tenant_id AND v.store_id=a.store_id AND p.active
 )
 SELECT jsonb_build_object('from',p_from,'to',p_to,'basis','NET_EVENT_DATE',
 'products',(SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x."revenueRank",x.id),'[]'::jsonb) FROM (SELECT id,sku,name,unit,qty::text AS "netQuantity",revenue::text AS "netRevenueMinor",cost::text AS "knownCostMinor",(revenue-cost)::text AS "grossMarginMinor",revenue_rank::text AS "revenueRank",quantity_rank::text AS "quantityRank" FROM ranked ORDER BY revenue_rank,id LIMIT p_limit) x),
 'alerts',(SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.id),'[]'::jsonb) FROM (SELECT id,sku,name,unit,available::text,minimum::text,maximum::text,state,nearest AS "nearestExpiry" FROM alerts WHERE state<>'NORMAL' OR nearest<=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date+3 ORDER BY id LIMIT p_limit) x),
 'productCount',(SELECT count(*)::text FROM ranked),'alertCount',(SELECT count(*)::text FROM alerts WHERE state<>'NORMAL' OR nearest<=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date+3))
 INTO result;
 RETURN result;
END $$;
CREATE OR REPLACE FUNCTION retail.api_payment_daily(p_hash text,p_day date)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; from_at timestamptz; to_at timestamptz; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='CASH_ADMIN_REQUIRED'; END IF;
 IF p_day IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_FINANCE_PERIOD'; END IF;
 from_at:=p_day::timestamp AT TIME ZONE 'America/Bogota';to_at:=(p_day+1)::timestamp AT TIME ZONE 'America/Bogota';
 WITH confirmations AS (
 SELECT c.method,c.amount_minor,sp.sale_id IS NOT NULL AS applied, r.confirmation_id IS NOT NULL AS reversed
 FROM retail.payment_confirmation c LEFT JOIN retail.sale_payment sp ON sp.tenant_id=c.tenant_id AND sp.store_id=c.store_id AND sp.confirmation_id=c.id LEFT JOIN retail.payment_reversal r ON r.tenant_id=c.tenant_id AND r.store_id=c.store_id AND r.confirmation_id=c.id
 WHERE c.tenant_id=a.tenant_id AND c.store_id=a.store_id AND c.confirmed_at>=from_at AND c.confirmed_at<to_at
 ), applied_sales AS (
 SELECT coalesce(sum(s.noncash_minor),0) AS noncash,coalesce(sum(s.total_minor-s.noncash_minor),0) AS cash,coalesce(sum(s.total_minor),0) AS gross
 FROM retail.sale s WHERE s.tenant_id=a.tenant_id AND s.store_id=a.store_id AND s.created_at>=from_at AND s.created_at<to_at
 )
 SELECT jsonb_build_object('day',p_day,'confirmationBasis','PROVIDER_CONFIRMATION_DATE','saleBasis','SALE_DATE',
 'confirmedCardMinor',coalesce(sum(c.amount_minor) FILTER(WHERE c.method='CARD'),0)::text,
 'confirmedTransferMinor',coalesce(sum(c.amount_minor) FILTER(WHERE c.method='TRANSFER'),0)::text,
 'appliedConfirmedMinor',coalesce(sum(c.amount_minor) FILTER(WHERE c.applied),0)::text,
 'unappliedConfirmedMinor',coalesce(sum(c.amount_minor) FILTER(WHERE NOT c.applied AND NOT c.reversed),0)::text,
 'reversedConfirmedMinor',coalesce(sum(c.amount_minor) FILTER(WHERE c.reversed),0)::text,
 'unappliedCount',(count(c.method) FILTER(WHERE NOT c.applied AND NOT c.reversed))::text,
 'grossSalesMinor',a_s.gross::text,'cashSalesMinor',a_s.cash::text,'noncashSalesMinor',a_s.noncash::text)
 INTO result FROM applied_sales a_s LEFT JOIN confirmations c ON true GROUP BY a_s.gross,a_s.cash,a_s.noncash;
 RETURN result||jsonb_build_object(
 'completedRefundMinor',(SELECT coalesce(sum(r.amount_minor),0)::text FROM retail.completed_payment_refund r WHERE r.tenant_id=a.tenant_id AND r.store_id=a.store_id AND r.refunded_at>=from_at AND r.refunded_at<to_at),
 'pendingCompletedRefundMinor',(SELECT coalesce(sum(r.amount_minor),0)::text FROM retail.completed_payment_refund r JOIN retail.sale_payment sp USING(tenant_id,store_id,confirmation_id) WHERE r.tenant_id=a.tenant_id AND r.store_id=a.store_id AND r.refunded_at>=from_at AND r.refunded_at<to_at AND NOT EXISTS(SELECT 1 FROM retail.sale_cancellation c WHERE c.tenant_id=r.tenant_id AND c.store_id=r.store_id AND c.id=r.cancellation_id AND c.sale_id=sp.sale_id)));
END $$;
-- Closing a shift cannot silently discard funds already confirmed but not applied.
CREATE TABLE retail.account_recovery (
 tenant_id uuid NOT NULL,staff_id uuid NOT NULL,token_hash text NOT NULL UNIQUE CHECK(token_hash ~ '^[0-9a-f]{64}$'),
 issued_at timestamptz NOT NULL DEFAULT clock_timestamp(),used_at timestamptz,
 PRIMARY KEY(tenant_id,staff_id),FOREIGN KEY(tenant_id,staff_id) REFERENCES retail.credential(tenant_id,staff_id)
);
CREATE FUNCTION retail.api_recovery_issue(p_hash text,p_digest text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' OR NOT EXISTS(SELECT 1 FROM retail.auth_session WHERE token_hash=p_hash AND created_at>=clock_timestamp()-interval '5 minutes') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FRESH_ADMIN_REQUIRED'; END IF;
 INSERT INTO retail.account_recovery(tenant_id,staff_id,token_hash) VALUES(a.tenant_id,a.staff_id,p_digest)
 ON CONFLICT(tenant_id,staff_id) DO UPDATE SET token_hash=EXCLUDED.token_hash,issued_at=clock_timestamp(),used_at=NULL;
 INSERT INTO retail.staff_admin_event VALUES(a.tenant_id,a.store_id,gen_random_uuid(),a.staff_id,a.staff_id,'recovery-issue',clock_timestamp());
 RETURN true;
END $$;
-- Trusted authentication service supplies the Argon2id hash and verified, encrypted new MFA secret.
-- A high-entropy single-use offline recovery code replaces the lost administrator factors.
CREATE FUNCTION retail.api_recovery_target(p_tenant uuid,p_store uuid,p_username text,p_digest text)
RETURNS uuid LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
 SELECT c.staff_id FROM retail.credential c JOIN retail.account_recovery r USING(tenant_id,staff_id)
 JOIN retail.staff st ON st.tenant_id=c.tenant_id AND st.id=c.staff_id
 JOIN retail.staff_store m ON m.tenant_id=c.tenant_id AND m.staff_id=c.staff_id
 WHERE c.tenant_id=p_tenant AND c.username=p_username AND m.store_id=p_store AND st.role='ADMIN' AND st.active AND m.active AND r.used_at IS NULL AND r.token_hash=p_digest;
$$;
CREATE FUNCTION retail.api_recovery_complete(p_tenant uuid,p_store uuid,p_username text,p_digest text,p_password text,p_cipher text,p_step bigint)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE c retail.credential; r retail.account_recovery;
BEGIN
 SELECT cr.* INTO c FROM retail.credential cr JOIN retail.staff st ON st.tenant_id=cr.tenant_id AND st.id=cr.staff_id
 JOIN retail.staff_store m ON m.tenant_id=st.tenant_id AND m.staff_id=st.id
 WHERE cr.tenant_id=p_tenant AND cr.username=p_username AND m.store_id=p_store AND st.role='ADMIN' AND st.active AND m.active FOR UPDATE OF cr,st,m;
 IF NOT FOUND OR p_cipher IS NULL OR p_step IS NULL OR abs(p_step-floor(extract(epoch FROM clock_timestamp())/30)::bigint)>1 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='AUTH_DENIED'; END IF;
 SELECT * INTO r FROM retail.account_recovery WHERE tenant_id=p_tenant AND staff_id=c.staff_id FOR UPDATE;
 IF NOT FOUND OR r.used_at IS NOT NULL OR r.token_hash IS DISTINCT FROM p_digest THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='AUTH_DENIED'; END IF;
 UPDATE retail.credential SET password_hash=p_password,mfa_ciphertext=p_cipher WHERE tenant_id=p_tenant AND staff_id=c.staff_id;
 UPDATE retail.credential SET last_mfa_step=p_step WHERE tenant_id=p_tenant AND staff_id=c.staff_id;
 UPDATE retail.account_recovery SET used_at=clock_timestamp() WHERE tenant_id=p_tenant AND staff_id=c.staff_id;
 UPDATE retail.auth_session SET revoked_at=clock_timestamp() WHERE tenant_id=p_tenant AND staff_id=c.staff_id AND revoked_at IS NULL;
 INSERT INTO retail.staff_admin_event VALUES(p_tenant,p_store,gen_random_uuid(),c.staff_id,c.staff_id,'recovery-use',clock_timestamp());
 RETURN true;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
