BEGIN;
CREATE TABLE retail.partial_payment_refund (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,confirmation_id uuid NOT NULL,refund_request_id uuid NOT NULL,
 provider text NOT NULL,reference text NOT NULL CHECK(length(btrim(reference)) BETWEEN 1 AND 200),
 amount_minor bigint NOT NULL CHECK(amount_minor>0),evidence_sha256 text NOT NULL CHECK(evidence_sha256 ~ '^[a-f0-9]{64}$'),
 refunded_at timestamptz NOT NULL,recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),UNIQUE(provider,reference),
 FOREIGN KEY(tenant_id,store_id,confirmation_id) REFERENCES retail.sale_payment(tenant_id,store_id,confirmation_id)
);
CREATE INDEX partial_refund_request ON retail.partial_payment_refund(tenant_id,store_id,refund_request_id);
CREATE INDEX partial_refund_confirmation ON retail.partial_payment_refund(tenant_id,store_id,confirmation_id);
CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.partial_payment_refund FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.partial_payment_refund FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation();
-- Independent attestation, not a payment initiation API.
CREATE FUNCTION retail.record_partial_refund(p_tenant uuid,p_store uuid,p_id uuid,p_confirmation uuid,p_request uuid,p_amount bigint,p_ref text,p_digest text,p_at timestamptz)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE c retail.payment_confirmation; old retail.partial_payment_refund; sid uuid; prior numeric;
BEGIN
 SELECT pc.* INTO c FROM retail.payment_confirmation pc JOIN retail.sale_payment sp USING(tenant_id,store_id) WHERE pc.tenant_id=p_tenant AND pc.store_id=p_store AND pc.id=p_confirmation AND sp.confirmation_id=pc.id;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PAYMENT_NOT_CONFIRMED'; END IF;
 SELECT sale_id INTO STRICT sid FROM retail.sale_payment WHERE tenant_id=p_tenant AND store_id=p_store AND confirmation_id=p_confirmation;
 IF p_id IS NULL OR p_request IS NULL OR p_amount IS NULL OR p_amount<=0 OR p_at IS NULL OR p_at<c.confirmed_at OR p_at>clock_timestamp()+interval '1 minute' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PARTIAL_REFUND'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('supply:'||p_tenant||':'||p_store||':'||p_request,0));
 PERFORM pg_advisory_xact_lock(hashtextextended('cancel:'||p_tenant||':'||p_store||':'||sid,0));
 SELECT * INTO old FROM retail.partial_payment_refund WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_id;
 IF FOUND THEN
  IF ROW(old.confirmation_id,old.refund_request_id,old.amount_minor,old.reference,old.evidence_sha256,old.refunded_at) IS DISTINCT FROM ROW(p_confirmation,p_request,p_amount,p_ref,p_digest,p_at) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  RETURN p_id;
 END IF;
 IF EXISTS(SELECT 1 FROM retail.sale_cancellation WHERE tenant_id=p_tenant AND store_id=p_store AND sale_id=sid)
 OR EXISTS(SELECT 1 FROM retail.completed_payment_refund r JOIN retail.sale_payment sp USING(tenant_id,store_id,confirmation_id) WHERE r.tenant_id=p_tenant AND r.store_id=p_store AND sp.sale_id=sid)
 OR EXISTS(SELECT 1 FROM retail.sale_refund WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_request)
 OR EXISTS(SELECT 1 FROM retail.admin_command WHERE tenant_id=p_tenant AND store_id=p_store AND request_id=p_request)
 OR EXISTS(SELECT 1 FROM retail.partial_payment_refund r JOIN retail.sale_payment sp USING(tenant_id,store_id,confirmation_id) WHERE r.tenant_id=p_tenant AND r.store_id=p_store AND r.refund_request_id=p_request AND sp.sale_id<>sid)
 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='REFUND_CORRELATION_CONFLICT'; END IF;
 SELECT coalesce(sum(amount_minor),0) INTO prior FROM retail.partial_payment_refund WHERE tenant_id=p_tenant AND store_id=p_store AND confirmation_id=p_confirmation;
 IF prior+p_amount>c.amount_minor THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='REFUND_EXCEEDS_TENDER'; END IF;
 INSERT INTO retail.partial_payment_refund(tenant_id,store_id,id,confirmation_id,refund_request_id,provider,reference,amount_minor,evidence_sha256,refunded_at) VALUES(p_tenant,p_store,p_id,p_confirmation,p_request,c.provider,p_ref,p_amount,p_digest,p_at);
 RETURN p_id;
END $$;
-- Provider refund/reversal references are unique across all three paths.
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM (
 SELECT provider,reference FROM retail.completed_payment_refund
 UNION ALL SELECT provider,provider_reference FROM retail.payment_reversal
 ) q GROUP BY provider,reference HAVING count(*)>1) THEN RAISE EXCEPTION 'REFUND_REFERENCE_HISTORY_DIVERGED'; END IF;
END $$;
CREATE FUNCTION retail.guard_refund_reference() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE sid uuid; ref text:=coalesce(to_jsonb(NEW)->>'reference',to_jsonb(NEW)->>'provider_reference');
BEGIN
 PERFORM pg_advisory_xact_lock(hashtextextended('refund-ref:'||NEW.provider||':'||ref,0));
 IF (TG_TABLE_NAME<>'partial_payment_refund' AND EXISTS(SELECT 1 FROM retail.partial_payment_refund WHERE provider=NEW.provider AND reference=ref))
 OR (TG_TABLE_NAME<>'completed_payment_refund' AND EXISTS(SELECT 1 FROM retail.completed_payment_refund WHERE provider=NEW.provider AND reference=ref))
 OR (TG_TABLE_NAME<>'payment_reversal' AND EXISTS(SELECT 1 FROM retail.payment_reversal WHERE provider=NEW.provider AND provider_reference=ref))
 THEN RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='DUPLICATE_REFUND_REFERENCE'; END IF;
 IF TG_TABLE_NAME='completed_payment_refund' THEN
  SELECT sale_id INTO STRICT sid FROM retail.sale_payment WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND confirmation_id=NEW.confirmation_id;
  IF EXISTS(SELECT 1 FROM retail.partial_payment_refund p JOIN retail.sale_payment sp USING(tenant_id,store_id,confirmation_id) WHERE p.tenant_id=NEW.tenant_id AND p.store_id=NEW.store_id AND sp.sale_id=sid) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='REFUND_CORRELATION_CONFLICT'; END IF;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER refund_reference BEFORE INSERT ON retail.partial_payment_refund FOR EACH ROW EXECUTE FUNCTION retail.guard_refund_reference();
CREATE TRIGGER refund_reference BEFORE INSERT ON retail.completed_payment_refund FOR EACH ROW EXECUTE FUNCTION retail.guard_refund_reference();
CREATE TRIGGER refund_reference BEFORE INSERT ON retail.payment_reversal FOR EACH ROW EXECUTE FUNCTION retail.guard_refund_reference();
-- Partial refund evidence is immutable, applied by the matching commercial return only.
CREATE OR REPLACE FUNCTION retail.guard_cash_refund_tender() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE electronic numeric;
BEGIN
 IF NEW.cancellation_id IS NOT NULL THEN
  IF NOT EXISTS(SELECT 1 FROM retail.sale_cancellation c WHERE c.tenant_id=NEW.tenant_id AND c.store_id=NEW.store_id AND c.id=NEW.cancellation_id AND c.sale_id=NEW.sale_id AND c.shift_id=NEW.shift_id AND c.actor_id=NEW.actor_id) OR NEW.cash_refund_minor IS NULL THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='INVALID_CANCELLATION'; END IF;
 ELSIF NEW.cash_refund_minor IS NOT NULL THEN
  SELECT coalesce(sum(p.amount_minor),0) INTO electronic FROM retail.partial_payment_refund p JOIN retail.sale_payment sp USING(tenant_id,store_id,confirmation_id) WHERE p.tenant_id=NEW.tenant_id AND p.store_id=NEW.store_id AND p.refund_request_id=NEW.id AND sp.sale_id=NEW.sale_id;
  IF electronic<>NEW.refund_minor-NEW.cash_refund_minor THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='ELECTRONIC_REFUND_REQUIRED'; END IF;
 ELSIF EXISTS(SELECT 1 FROM retail.partial_payment_refund p WHERE p.tenant_id=NEW.tenant_id AND p.store_id=NEW.store_id AND p.refund_request_id=NEW.id) OR EXISTS(SELECT 1 FROM retail.sale WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=NEW.sale_id AND noncash_minor>0) THEN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='MIXED_REFUND_UNSUPPORTED';
 END IF;
 RETURN NEW;
END $$;
CREATE FUNCTION retail.api_refund_mixed(p_hash text,p_request uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; old retail.admin_command; result jsonb; pid uuid; oid uuid; sid uuid; shiftid uuid; lotid uuid;
 sh retail.cash_shift; sl retail.sale_line; b retail.stock_balance; l retail.stock_lot;
 qty bigint; prior_qty bigint; prior_refund bigint; prior_cost bigint; original_cost bigint; amount bigint; cost bigint; change_qty bigint; counted bigint; added bigint; available numeric; reason text; cash_part bigint; electronic numeric; prior_cash numeric; sale_cash bigint; noncash bigint;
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
 WHEN 'refund-mixed' THEN
   sid:=(p_input->>'saleId')::uuid;pid:=(p_input->>'productId')::uuid;shiftid:=(p_input->>'shiftId')::uuid;
   qty:=(p_input->>'quantity')::bigint;reason:=p_input->>'reason';lotid:=(p_input->>'lotId')::uuid;
   IF qty IS NULL OR qty<=0 OR (p_input->>'resellable') IS DISTINCT FROM 'true' THEN
     RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_REFUND';
   END IF;
   PERFORM pg_advisory_xact_lock(hashtextextended('cancel:'||a.tenant_id||':'||a.store_id||':'||sid,0));
   SELECT * INTO sh FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=shiftid FOR UPDATE;
   IF NOT FOUND OR sh.closed_at IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_CLOSED'; END IF;
   SELECT * INTO sl FROM retail.sale_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND sale_id=sid AND product_id=pid FOR UPDATE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='REFUND_SALE_UNAVAILABLE'; END IF;
   SELECT total_minor-noncash_minor,noncash_minor INTO STRICT sale_cash,noncash FROM retail.sale WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=sid;
   IF noncash=0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PARTIAL_REFUND'; END IF;
   IF EXISTS(SELECT 1 FROM retail.completed_payment_refund r JOIN retail.sale_payment sp USING(tenant_id,store_id,confirmation_id) WHERE r.tenant_id=a.tenant_id AND r.store_id=a.store_id AND sp.sale_id=sid) OR EXISTS(SELECT 1 FROM retail.sale_cancellation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND sale_id=sid) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='REFUND_CORRELATION_CONFLICT'; END IF;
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
   cash_part:=(p_input->>'cashRefundMinor')::bigint;
   SELECT coalesce(sum(p.amount_minor),0) INTO electronic FROM retail.partial_payment_refund p JOIN retail.sale_payment sp USING(tenant_id,store_id,confirmation_id) WHERE p.tenant_id=a.tenant_id AND p.store_id=a.store_id AND p.refund_request_id=p_request AND sp.sale_id=sid;
   IF EXISTS(SELECT 1 FROM retail.partial_payment_refund p JOIN retail.sale_payment sp USING(tenant_id,store_id,confirmation_id) WHERE p.tenant_id=a.tenant_id AND p.store_id=a.store_id AND p.refund_request_id=p_request AND sp.sale_id<>sid) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='REFUND_CORRELATION_CONFLICT'; END IF;
   IF cash_part IS NULL OR cash_part<0 OR cash_part>amount OR electronic<>amount-cash_part THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='ELECTRONIC_REFUND_REQUIRED'; END IF;
   SELECT coalesce(sum(coalesce(cash_refund_minor,refund_minor)),0) INTO prior_cash FROM retail.sale_refund WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND sale_id=sid;
   IF prior_cash+cash_part>sale_cash THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='REFUND_EXCEEDS_TENDER'; END IF;
   IF cash_part>available THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='REFUND_CASH_INSUFFICIENT'; END IF;
   INSERT INTO retail.sale_refund(tenant_id,store_id,id,sale_id,product_id,lot_id,shift_id,actor_id,quantity,refund_minor,cost_minor,reason,cash_refund_minor)
   VALUES(a.tenant_id,a.store_id,p_request,sid,pid,lotid,shiftid,a.staff_id,qty,amount,cost,reason,cash_part);
   PERFORM retail.apply_stock_movement(a.tenant_id,a.store_id,pid,p_request,a.staff_id,'RETURN',qty,'refund:'||sid);
   PERFORM 1 FROM retail.stock_valuation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request AND product_id=pid AND quantity_delta=qty AND cost_delta=cost;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
   result:=jsonb_build_object('id',p_request,'quantity',qty::text,'refundMinor',amount::text,'costMinor',cost::text,'remaining',(sl.quantity-prior_qty-qty)::text,'cashRefundMinor',cash_part::text,'electronicRefundMinor',electronic::text);
 ELSE RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_RECONCILE_COMMAND';
 END CASE;
 INSERT INTO retail.admin_command(tenant_id,store_id,request_id,actor_id,action,input,result) VALUES(a.tenant_id,a.store_id,p_request,a.staff_id,p_action,p_input,result);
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
 'partialRefundMinor',(SELECT coalesce(sum(p.amount_minor),0)::text FROM retail.partial_payment_refund p WHERE p.tenant_id=a.tenant_id AND p.store_id=a.store_id AND p.refunded_at>=from_at AND p.refunded_at<to_at),
 'pendingPartialRefundMinor',(SELECT coalesce(sum(p.amount_minor),0)::text FROM retail.partial_payment_refund p WHERE p.tenant_id=a.tenant_id AND p.store_id=a.store_id AND p.refunded_at>=from_at AND p.refunded_at<to_at AND NOT EXISTS(SELECT 1 FROM retail.sale_refund r WHERE r.tenant_id=p.tenant_id AND r.store_id=p.store_id AND r.id=p.refund_request_id)),
 'completedRefundMinor',(SELECT coalesce(sum(r.amount_minor),0)::text FROM retail.completed_payment_refund r WHERE r.tenant_id=a.tenant_id AND r.store_id=a.store_id AND r.refunded_at>=from_at AND r.refunded_at<to_at),
 'pendingCompletedRefundMinor',(SELECT coalesce(sum(r.amount_minor),0)::text FROM retail.completed_payment_refund r JOIN retail.sale_payment sp USING(tenant_id,store_id,confirmation_id) WHERE r.tenant_id=a.tenant_id AND r.store_id=a.store_id AND r.refunded_at>=from_at AND r.refunded_at<to_at AND NOT EXISTS(SELECT 1 FROM retail.sale_cancellation c WHERE c.tenant_id=r.tenant_id AND c.store_id=r.store_id AND c.id=r.cancellation_id AND c.sale_id=sp.sale_id)));
END $$;
CREATE OR REPLACE FUNCTION retail.api_finalize_day(p_hash text,p_request uuid,p_day date)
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
 IF EXISTS(SELECT 1 FROM retail.partial_payment_refund p WHERE p.tenant_id=a.tenant_id AND p.store_id=a.store_id AND p.refunded_at<cutoff AND NOT EXISTS(SELECT 1 FROM retail.sale_refund r WHERE r.tenant_id=p.tenant_id AND r.store_id=p.store_id AND r.id=p.refund_request_id)) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='DAY_HAS_PENDING_REFUNDS'; END IF;
 cash:=retail.api_cash_daily(p_hash,p_day);payment:=retail.api_payment_daily(p_hash,p_day);
 IF cash->>'ledgerDifferenceMinor'<>'0' THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CASH_LEDGER_DIVERGED'; END IF;
 snapshot:=jsonb_build_object('id',p_request,'day',p_day,'finalizedAt',clock_timestamp(),'cash',cash,'payments',payment,'finance',retail.api_finance_period(p_hash,p_day,p_day));
 INSERT INTO retail.daily_closure(tenant_id,store_id,day,id,actor_id,snapshot) VALUES(a.tenant_id,a.store_id,p_day,p_request,a.staff_id,snapshot);
 RETURN snapshot;
END $$;
CREATE OR REPLACE FUNCTION retail.api_analytics(p_hash text,p_from date,p_to date,p_limit integer)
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
 SELECT *,rank() OVER(ORDER BY revenue DESC) AS revenue_rank,CASE WHEN cost IS NULL THEN NULL ELSE rank() OVER(ORDER BY revenue-cost DESC NULLS LAST) END AS margin_rank,rank() OVER(PARTITION BY unit ORDER BY qty DESC) AS quantity_rank
 FROM items
 ), alerts AS (
 SELECT p.id,p.sku,p.name,p.base_unit::text AS unit,coalesce(q.available,0) AS available,v.minimum,v.maximum,q.nearest,
 CASE WHEN coalesce(q.available,0)=0 THEN 'OUT' WHEN q.available<=v.minimum THEN 'LOW' WHEN q.available>v.maximum THEN 'EXCESS' ELSE 'NORMAL' END AS state
 FROM retail.stock_value v JOIN retail.product p ON p.tenant_id=v.tenant_id AND p.id=v.product_id
 LEFT JOIN LATERAL (SELECT coalesce(sum(l.remaining-l.reserved) FILTER(WHERE l.expires_on IS NULL OR l.expires_on>=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date),0) AS available,min(l.expires_on) FILTER(WHERE l.remaining>0) AS nearest FROM retail.stock_lot l WHERE l.tenant_id=v.tenant_id AND l.store_id=v.store_id AND l.product_id=v.product_id) q ON true
 WHERE v.tenant_id=a.tenant_id AND v.store_id=a.store_id AND p.active
 )
 SELECT jsonb_build_object('from',p_from,'to',p_to,'basis','NET_EVENT_DATE',
 'products',(SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x."revenueRank"::bigint,x.id),'[]'::jsonb) FROM (SELECT id,sku,name,unit,qty::text AS "netQuantity",revenue::text AS "netRevenueMinor",cost::text AS "knownCostMinor",(revenue-cost)::text AS "grossMarginMinor",revenue_rank::text AS "revenueRank",quantity_rank::text AS "quantityRank",margin_rank::text AS "marginRank" FROM ranked ORDER BY revenue_rank,id LIMIT p_limit) x),
 'alerts',(SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.id),'[]'::jsonb) FROM (SELECT id,sku,name,unit,available::text,minimum::text,maximum::text,state,nearest AS "nearestExpiry" FROM alerts WHERE state<>'NORMAL' OR nearest<=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date+3 ORDER BY id LIMIT p_limit) x),
 'productCount',(SELECT count(*)::text FROM ranked),'alertCount',(SELECT count(*)::text FROM alerts WHERE state<>'NORMAL' OR nearest<=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date+3))
 INTO result;
 RETURN result;
END $$;
-- Append-only corrections to an immutable as-of daily snapshot.
CREATE TABLE retail.daily_reconciliation (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,day date NOT NULL,id uuid NOT NULL,version bigint NOT NULL CHECK(version>0),
 actor_id uuid NOT NULL,reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),snapshot jsonb NOT NULL,
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,day,version),UNIQUE(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,day) REFERENCES retail.daily_closure(tenant_id,store_id,day),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.daily_reconciliation FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.daily_reconciliation FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE FUNCTION retail.api_reconcile_day(p_hash text,p_request uuid,p_day date,p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; original jsonb; prev jsonb; current_snapshot jsonb; latest bigint; old retail.daily_reconciliation; payments jsonb; cash jsonb; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_day IS NULL OR p_request IS NULL OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_DAY_RECONCILIATION'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('daily:'||a.tenant_id||':'||a.store_id||':'||p_day,0));
 SELECT * INTO old FROM retail.daily_reconciliation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_request;
 IF FOUND THEN
  IF ROW(old.day,old.actor_id,old.reason) IS DISTINCT FROM ROW(p_day,a.staff_id,p_reason) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  RETURN old.snapshot;
 END IF;
 SELECT snapshot INTO original FROM retail.daily_closure WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND day=p_day;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='CLOSURE_UNAVAILABLE'; END IF;
 SELECT version,snapshot->'current' INTO latest,prev FROM retail.daily_reconciliation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND day=p_day ORDER BY version DESC LIMIT 1;
 IF NOT FOUND THEN latest:=0;prev:=jsonb_build_object('cash',original->'cash','payments',original->'payments','finance',original->'finance'); END IF;
 -- Normalize new optional report fields for historical snapshots created before migration 0009.
 prev:=jsonb_set(prev,'{payments}',jsonb_build_object('partialRefundMinor','0','pendingPartialRefundMinor','0')||(prev->'payments'));
 cash:=retail.api_cash_daily(p_hash,p_day);payments:=retail.api_payment_daily(p_hash,p_day);
 current_snapshot:=jsonb_build_object('cash',cash,'payments',payments,'finance',retail.api_finance_period(p_hash,p_day,p_day));
 IF current_snapshot=prev THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='NO_RECONCILIATION_CHANGE'; END IF;
 result:=jsonb_build_object('id',p_request,'day',p_day,'version',(latest+1)::text,'reason',p_reason,'recordedAt',clock_timestamp(),'previous',prev,'current',current_snapshot,
 'status',CASE WHEN payments->>'unappliedConfirmedMinor'<>'0' OR payments->>'pendingCompletedRefundMinor'<>'0' OR payments->>'pendingPartialRefundMinor'<>'0' OR cash->>'ledgerDifferenceMinor'<>'0' THEN 'UNRESOLVED' ELSE 'RECONCILED' END);
 INSERT INTO retail.daily_reconciliation(tenant_id,store_id,day,id,version,actor_id,reason,snapshot) VALUES(a.tenant_id,a.store_id,p_day,p_request,latest+1,a.staff_id,p_reason,result);
 RETURN result;
END $$;
CREATE FUNCTION retail.api_day_revisions(p_hash text,p_day date,p_after bigint,p_limit integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_day IS NULL OR p_after IS NULL OR p_after<0 OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_DAY_RECONCILIATION'; END IF;
 SELECT coalesce(jsonb_agg(q.snapshot ORDER BY q.version),'[]'::jsonb) INTO result FROM (SELECT version,snapshot FROM retail.daily_reconciliation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND day=p_day AND version>p_after ORDER BY version LIMIT p_limit) q;
 RETURN result;
END $$;
-- One append-only event per transition. Latest event defines active state.
CREATE TABLE retail.inventory_alert_event (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id bigint GENERATED ALWAYS AS IDENTITY,product_id uuid NOT NULL,
 alert_type text NOT NULL CHECK(alert_type IN ('OUT','LOW','EXCESS','EXPIRING','EXPIRED')),
 transition text NOT NULL CHECK(transition IN ('OPENED','RESOLVED')),
 observed numeric NOT NULL,threshold numeric NOT NULL,created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id) REFERENCES retail.store(tenant_id,id),
 FOREIGN KEY(tenant_id,product_id) REFERENCES retail.product(tenant_id,id)
);
CREATE INDEX inventory_alert_latest ON retail.inventory_alert_event(tenant_id,store_id,product_id,alert_type,id DESC);
CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.inventory_alert_event FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.inventory_alert_event FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE TABLE retail.inventory_alert_scan (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,scanned_at timestamptz NOT NULL,
 PRIMARY KEY(tenant_id,store_id),FOREIGN KEY(tenant_id,store_id) REFERENCES retail.store(tenant_id,id)
);
CREATE FUNCTION retail.refresh_inventory_alerts(p_tenant uuid,p_store uuid)
RETURNS bigint LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE n bigint;today date:=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date;
BEGIN
 PERFORM pg_advisory_xact_lock(hashtextextended('inventory-alerts:'||p_tenant||':'||p_store,0));
 WITH observations AS (
 SELECT p.id AS product_id,v.minimum,v.maximum,coalesce(l.available,0) AS available,l.nearest,l.expired
 FROM retail.stock_value v JOIN retail.product p ON p.tenant_id=v.tenant_id AND p.id=v.product_id
 LEFT JOIN LATERAL (SELECT sum(remaining-reserved) FILTER(WHERE expires_on IS NULL OR expires_on>=today) AS available,min(expires_on) FILTER(WHERE remaining>0 AND expires_on>=today) AS nearest,coalesce(sum(remaining) FILTER(WHERE expires_on<today),0) AS expired FROM retail.stock_lot WHERE tenant_id=v.tenant_id AND store_id=v.store_id AND product_id=v.product_id) l ON true
 WHERE v.tenant_id=p_tenant AND v.store_id=p_store AND p.active
 ), current_alerts AS (
 SELECT o.product_id,x.alert_type,x.observed,x.threshold FROM observations o CROSS JOIN LATERAL (VALUES
 ('OUT',o.available,0::numeric,o.available=0),
 ('LOW',o.available,o.minimum::numeric,o.available>0 AND o.available<=o.minimum),
 ('EXCESS',o.available,o.maximum::numeric,o.available>o.maximum),
 ('EXPIRING',(o.nearest-today)::numeric,3::numeric,o.nearest IS NOT NULL AND o.nearest<=today+3),
 ('EXPIRED',o.expired,0::numeric,o.expired>0)
 ) x(alert_type,observed,threshold,active) WHERE x.active
 ), latest AS (
 SELECT DISTINCT ON(product_id,alert_type) product_id,alert_type,transition,observed,threshold FROM retail.inventory_alert_event WHERE tenant_id=p_tenant AND store_id=p_store ORDER BY product_id,alert_type,id DESC
 ), changes AS (
 SELECT c.product_id,c.alert_type,'OPENED' AS transition,c.observed,c.threshold FROM current_alerts c LEFT JOIN latest l USING(product_id,alert_type) WHERE l.transition IS DISTINCT FROM 'OPENED'
 UNION ALL
 SELECT l.product_id,l.alert_type,'RESOLVED',l.observed,l.threshold FROM latest l LEFT JOIN current_alerts c USING(product_id,alert_type) WHERE l.transition='OPENED' AND c.product_id IS NULL
 )
 INSERT INTO retail.inventory_alert_event(tenant_id,store_id,product_id,alert_type,transition,observed,threshold) SELECT p_tenant,p_store,product_id,alert_type,transition,observed,threshold FROM changes ORDER BY product_id,alert_type;
 GET DIAGNOSTICS n=ROW_COUNT;
 INSERT INTO retail.inventory_alert_scan VALUES(p_tenant,p_store,clock_timestamp()) ON CONFLICT(tenant_id,store_id) DO UPDATE SET scanned_at=EXCLUDED.scanned_at;
 RETURN n;
END $$;
CREATE FUNCTION retail.scan_one_alert_store() RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE s record;
BEGIN
 IF NOT pg_try_advisory_xact_lock(hashtextextended('inventory-alert-scan',0)) THEN RETURN false; END IF;
 SELECT st.tenant_id,st.id AS store_id INTO s FROM retail.store st LEFT JOIN retail.inventory_alert_scan a ON a.tenant_id=st.tenant_id AND a.store_id=st.id WHERE a.scanned_at IS NULL OR a.scanned_at<clock_timestamp()-interval '1 minute' ORDER BY a.scanned_at NULLS FIRST,st.tenant_id,st.id LIMIT 1;
 IF NOT FOUND THEN RETURN false; END IF;
 PERFORM retail.refresh_inventory_alerts(s.tenant_id,s.store_id);
 RETURN true;
END $$;
CREATE FUNCTION retail.api_refresh_alerts(p_hash text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 RETURN jsonb_build_object('transitions',retail.refresh_inventory_alerts(a.tenant_id,a.store_id)::text);
END $$;
CREATE FUNCTION retail.api_alert_history(p_hash text,p_after bigint,p_limit integer) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_after IS NULL OR p_after<0 OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_LIMIT'; END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',q.id::text,'productId',q.product_id,'type',q.alert_type,'transition',q.transition,'observed',q.observed::text,'threshold',q.threshold::text,'createdAt',q.created_at) ORDER BY q.id),'[]'::jsonb) INTO result FROM (SELECT * FROM retail.inventory_alert_event WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id>p_after ORDER BY id LIMIT p_limit) q;
 RETURN result;
END $$;
CREATE FUNCTION retail.guard_partial_refund_command() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
BEGIN
 IF NEW.action<>'refund-mixed' AND EXISTS(SELECT 1 FROM retail.partial_payment_refund p WHERE p.tenant_id=NEW.tenant_id AND p.store_id=NEW.store_id AND p.refund_request_id=NEW.request_id) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='REFUND_CORRELATION_CONFLICT'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER partial_refund_command BEFORE INSERT ON retail.admin_command FOR EACH ROW EXECUTE FUNCTION retail.guard_partial_refund_command();
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
