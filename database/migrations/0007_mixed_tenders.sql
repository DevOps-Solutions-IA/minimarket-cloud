-- Additive mixed tenders; confirmation ingestion is separate from POS authority.
BEGIN;
ALTER TABLE retail.sale ADD COLUMN noncash_minor bigint NOT NULL DEFAULT 0,
 ADD COLUMN request_payment_ids jsonb NOT NULL DEFAULT '[]'::jsonb;
-- Replace precisely the original cash-only arithmetic checks, preserving their cash-only case.
DO $$
DECLARE c record; n integer:=0;
BEGIN
 FOR c IN SELECT conname,pg_get_constraintdef(oid) AS def FROM pg_constraint
  WHERE conrelid='retail.sale'::regclass AND contype='c'
 LOOP
  IF c.def IN ('CHECK ((cash_received_minor >= total_minor))','CHECK ((change_minor = (cash_received_minor - total_minor)))') THEN
   EXECUTE format('ALTER TABLE retail.sale DROP CONSTRAINT %I',c.conname); n:=n+1;
  END IF;
 END LOOP;
 IF n<>2 THEN RAISE EXCEPTION 'UNEXPECTED_CASH_CONSTRAINT_HISTORY'; END IF;
END $$;
ALTER TABLE retail.sale ADD CONSTRAINT sale_tender_arithmetic CHECK(
 noncash_minor>=0 AND noncash_minor<=total_minor AND cash_received_minor>=total_minor-noncash_minor
 AND change_minor=cash_received_minor-(total_minor-noncash_minor)
 AND jsonb_typeof(request_payment_ids)='array'
 AND ((noncash_minor=0 AND request_payment_ids='[]'::jsonb) OR (noncash_minor>0 AND jsonb_array_length(request_payment_ids)>0))
);
CREATE TABLE retail.payment_confirmation (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,
 shift_id uuid NOT NULL,checkout_request_id uuid NOT NULL,
 provider text NOT NULL CHECK(provider ~ '^[a-z0-9][a-z0-9_-]{0,63}$'),
 provider_reference text NOT NULL CHECK(length(btrim(provider_reference)) BETWEEN 1 AND 200),
 method text NOT NULL CHECK(method IN ('CARD','TRANSFER')),
 amount_minor bigint NOT NULL CHECK(amount_minor>0),
 currency text NOT NULL DEFAULT 'COP' CHECK(currency='COP'),
 evidence_sha256 text NOT NULL CHECK(evidence_sha256 ~ '^[a-f0-9]{64}$'),
 confirmed_at timestamptz NOT NULL,recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),UNIQUE(provider,provider_reference),
 FOREIGN KEY(tenant_id,store_id,shift_id) REFERENCES retail.cash_shift(tenant_id,store_id,id)
);
CREATE INDEX payment_confirmation_checkout ON retail.payment_confirmation(tenant_id,store_id,checkout_request_id);
CREATE TABLE retail.payment_reversal (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,confirmation_id uuid NOT NULL,
 provider text NOT NULL,provider_reference text NOT NULL CHECK(length(btrim(provider_reference)) BETWEEN 1 AND 200),
 evidence_sha256 text NOT NULL CHECK(evidence_sha256 ~ '^[a-f0-9]{64}$'),
 reversed_at timestamptz NOT NULL,recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,confirmation_id), UNIQUE(provider,provider_reference),
 FOREIGN KEY(tenant_id,store_id,confirmation_id) REFERENCES retail.payment_confirmation(tenant_id,store_id,id)
);
CREATE TABLE retail.sale_payment (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,sale_id uuid NOT NULL,confirmation_id uuid NOT NULL,
 PRIMARY KEY(tenant_id,store_id,confirmation_id),
 FOREIGN KEY(tenant_id,store_id,sale_id) REFERENCES retail.sale(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,confirmation_id) REFERENCES retail.payment_confirmation(tenant_id,store_id,id)
);
DO $$ DECLARE t text; BEGIN
 FOREACH t IN ARRAY ARRAY['payment_confirmation','sale_payment','payment_reversal'] LOOP
 EXECUTE format('CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.%I FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 EXECUTE format('CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.%I FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 END LOOP;
END $$;
-- Grant to a separately provisioned verifier, never retail_api_runtime.
-- The verifier must authenticate the provider and check amount, destination, currency and final status before calling.
CREATE FUNCTION retail.record_payment_confirmation(p_tenant uuid,p_store uuid,p_id uuid,p_shift uuid,p_checkout uuid,p_provider text,p_ref text,p_method text,p_amount bigint,p_currency text,p_digest text,p_confirmed timestamptz)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE sh retail.cash_shift; old retail.payment_confirmation;
BEGIN
 IF p_tenant IS NULL OR p_store IS NULL OR p_id IS NULL OR p_shift IS NULL OR p_checkout IS NULL OR p_amount IS NULL OR p_amount<=0 OR p_currency IS DISTINCT FROM 'COP' OR p_confirmed IS NULL OR p_confirmed>clock_timestamp()+interval '1 minute' THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PAYMENT_CONFIRMATION';
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||p_tenant::text||':'||p_store::text||':'||p_checkout::text,0));
 SELECT * INTO old FROM retail.payment_confirmation WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_id;
 IF FOUND THEN
  IF ROW(old.shift_id,old.checkout_request_id,old.provider,old.provider_reference,old.method,old.amount_minor,old.currency,old.evidence_sha256,old.confirmed_at) IS DISTINCT FROM ROW(p_shift,p_checkout,p_provider,p_ref,p_method,p_amount,p_currency,p_digest,p_confirmed) THEN
   RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT';
  END IF;
  RETURN old.id;
 END IF;
 SELECT * INTO sh FROM retail.cash_shift WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_shift FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PAYMENT_SHIFT_UNAVAILABLE'; END IF;
 -- Record even late authentic confirmations: they remain visible as unapplied money.
 INSERT INTO retail.payment_confirmation(tenant_id,store_id,id,shift_id,checkout_request_id,provider,provider_reference,method,amount_minor,currency,evidence_sha256,confirmed_at)
 VALUES(p_tenant,p_store,p_id,p_shift,p_checkout,p_provider,p_ref,p_method,p_amount,p_currency,p_digest,p_confirmed);
 RETURN p_id;
END $$;
-- Record full reversal of an unapplied confirmation only, after independent provider verification.
CREATE FUNCTION retail.record_unapplied_reversal(p_tenant uuid,p_store uuid,p_id uuid,p_ref text,p_digest text,p_at timestamptz)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE c retail.payment_confirmation; prior retail.payment_reversal;
BEGIN
 SELECT * INTO c FROM retail.payment_confirmation WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_id;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PAYMENT_NOT_CONFIRMED'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||p_tenant::text||':'||p_store::text||':'||c.checkout_request_id::text,0));
 PERFORM 1 FROM retail.cash_shift WHERE tenant_id=p_tenant AND store_id=p_store AND id=c.shift_id FOR UPDATE;
 SELECT * INTO prior FROM retail.payment_reversal WHERE tenant_id=p_tenant AND store_id=p_store AND confirmation_id=p_id;
 IF FOUND THEN
  IF ROW(prior.provider_reference,prior.evidence_sha256,prior.reversed_at) IS DISTINCT FROM ROW(p_ref,p_digest,p_at) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  RETURN p_id;
 END IF;
 IF p_at IS NULL OR p_at<c.confirmed_at OR p_at>clock_timestamp()+interval '1 minute' OR EXISTS(SELECT 1 FROM retail.sale_payment WHERE tenant_id=p_tenant AND store_id=p_store AND confirmation_id=p_id) THEN
  RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='UNAPPLIED_REVERSAL_REQUIRED';
 END IF;
 INSERT INTO retail.payment_reversal(tenant_id,store_id,confirmation_id,provider,provider_reference,evidence_sha256,reversed_at)
 VALUES(p_tenant,p_store,p_id,c.provider,p_ref,p_digest,p_at);
 RETURN p_id;
END $$;
CREATE FUNCTION retail.checkout_tenders(p_tenant uuid,p_store uuid,p_shift uuid,p_actor uuid,p_request uuid,p_lines jsonb,p_received bigint,p_payments jsonb)
RETURNS retail.sale LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE
  v_sale retail.sale; v_shift retail.cash_shift; v_line jsonb; v_quotes jsonb:='[]'::jsonb;
  v_product uuid; v_qty bigint; v_expected bigint; v_price bigint; v_version bigint; v_unit retail.base_unit;
  v_line_total bigint; v_total bigint:=0; v_stock_request uuid;
  v_non_cash bigint:=0; v_payment_id uuid; v_payment retail.payment_confirmation;
BEGIN
  PERFORM retail.require_actor(p_tenant,p_store,p_actor);
  IF p_request IS NULL OR p_shift IS NULL OR p_received IS NULL OR p_received<0 OR p_lines IS NULL OR jsonb_typeof(p_lines)<>'array' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT';
  END IF;
  IF jsonb_array_length(p_lines) NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT_LINES'; END IF;
  IF jsonb_typeof(p_payments) IS DISTINCT FROM 'array' OR jsonb_array_length(p_payments)>10 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PAYMENT_SELECTION'; END IF;
  IF (SELECT count(DISTINCT value) FROM jsonb_array_elements(p_payments))<>jsonb_array_length(p_payments) OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_payments) WHERE jsonb_typeof(value)<>'string') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PAYMENT_SELECTION'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||p_tenant::text||':'||p_store::text||':'||p_request::text,0));
  SELECT * INTO v_sale FROM retail.sale WHERE tenant_id=p_tenant AND store_id=p_store AND request_id=p_request;
  IF FOUND THEN
    IF ROW(v_sale.shift_id,v_sale.actor_id,v_sale.request_lines,v_sale.cash_received_minor,v_sale.request_payment_ids) IS DISTINCT FROM ROW(p_shift,p_actor,p_lines,p_received,p_payments) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN v_sale;
  END IF;
  SELECT * INTO v_shift FROM retail.cash_shift WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_shift FOR UPDATE;
  IF NOT FOUND OR v_shift.actor_id<>p_actor THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SHIFT_FORBIDDEN'; END IF;
  IF v_shift.closed_at IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_CLOSED'; END IF;
  FOR v_line IN SELECT value FROM jsonb_array_elements(p_lines) LOOP
    IF jsonb_typeof(v_line)<>'object' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT_LINE'; END IF;
    IF NOT (v_line ?& ARRAY['product_id','quantity','price_version']) OR (v_line - ARRAY['product_id','quantity','price_version'])<>'{}'::jsonb
       OR jsonb_typeof(v_line->'product_id')<>'string' OR jsonb_typeof(v_line->'quantity')<>'string' OR jsonb_typeof(v_line->'price_version')<>'string'
       OR (v_line->>'product_id') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
       OR (v_line->>'quantity') !~ '^[1-9][0-9]{0,18}$' OR (v_line->>'price_version') !~ '^[1-9][0-9]{0,18}$' THEN
       RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT_LINE';
    END IF;
  END LOOP;
  IF (SELECT count(DISTINCT value->>'product_id') FROM jsonb_array_elements(p_lines))<>jsonb_array_length(p_lines) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='DUPLICATE_CHECKOUT_PRODUCT';
  END IF;
  -- Stable ordering for product locks across registers.
  FOR v_line IN SELECT value FROM jsonb_array_elements(p_lines) ORDER BY value->>'product_id' LOOP
    v_product:=(v_line->>'product_id')::uuid; v_qty:=(v_line->>'quantity')::bigint; v_expected:=(v_line->>'price_version')::bigint;
    SELECT p.price_minor,c.version,x.base_unit INTO v_price,v_version,v_unit
    FROM retail.current_price c JOIN retail.product_price p USING(tenant_id,store_id,product_id,version)
    JOIN retail.product x ON x.tenant_id=c.tenant_id AND x.id=c.product_id
    WHERE c.tenant_id=p_tenant AND c.store_id=p_store AND c.product_id=v_product AND x.active FOR SHARE OF c,x;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PRICE_UNAVAILABLE'; END IF;
    IF v_version<>v_expected THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='STALE_PRICE'; END IF;
    v_line_total:=retail.round_cost(v_price::numeric*v_qty,CASE WHEN v_unit='GRAM' THEN 1000 ELSE 1 END);
    v_total:=v_total+v_line_total;
    v_quotes:=v_quotes||jsonb_build_array(jsonb_build_object('product',v_product,'quantity',v_qty,'price_version',v_version,'unit',v_unit,'price',v_price,'total',v_line_total));
  END LOOP;
  FOR v_payment_id IN SELECT value::uuid FROM jsonb_array_elements_text(p_payments) ORDER BY value LOOP
    SELECT * INTO v_payment FROM retail.payment_confirmation WHERE tenant_id=p_tenant AND store_id=p_store AND id=v_payment_id AND shift_id=p_shift AND checkout_request_id=p_request;
    IF NOT FOUND OR EXISTS(SELECT 1 FROM retail.sale_payment WHERE tenant_id=p_tenant AND store_id=p_store AND confirmation_id=v_payment_id) OR EXISTS(SELECT 1 FROM retail.payment_reversal WHERE tenant_id=p_tenant AND store_id=p_store AND confirmation_id=v_payment_id) THEN
      RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='PAYMENT_NOT_CONFIRMED';
    END IF;
    v_non_cash:=v_non_cash+v_payment.amount_minor;
  END LOOP;
  IF EXISTS(SELECT 1 FROM retail.payment_confirmation c WHERE c.tenant_id=p_tenant AND c.store_id=p_store AND c.checkout_request_id=p_request AND NOT (p_payments ? c.id::text) AND NOT EXISTS(SELECT 1 FROM retail.payment_reversal r WHERE r.tenant_id=c.tenant_id AND r.store_id=c.store_id AND r.confirmation_id=c.id)) THEN
    RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='PAYMENT_SELECTION_INCOMPLETE';
  END IF;
  IF v_non_cash>v_total THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='NONCASH_EXCEEDS_TOTAL'; END IF;
  IF p_received<v_total-v_non_cash THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INSUFFICIENT_CASH'; END IF;
  INSERT INTO retail.sale(tenant_id,store_id,request_id,shift_id,actor_id,request_lines,total_minor,cash_received_minor,change_minor,noncash_minor,request_payment_ids)
  VALUES(p_tenant,p_store,p_request,p_shift,p_actor,p_lines,v_total,p_received,p_received-(v_total-v_non_cash),v_non_cash,p_payments) RETURNING * INTO v_sale;
  FOR v_line IN SELECT value FROM jsonb_array_elements(v_quotes) LOOP
    v_stock_request:=gen_random_uuid();
    PERFORM retail.apply_stock_movement(p_tenant,p_store,(v_line->>'product')::uuid,v_stock_request,p_actor,'SELL',(v_line->>'quantity')::bigint,'sale:'||v_sale.id::text);
    INSERT INTO retail.sale_line(tenant_id,store_id,sale_id,product_id,price_version,base_unit,quantity,unit_price_minor,line_total_minor,stock_request_id)
    VALUES(p_tenant,p_store,v_sale.id,(v_line->>'product')::uuid,(v_line->>'price_version')::bigint,(v_line->>'unit')::retail.base_unit,(v_line->>'quantity')::bigint,(v_line->>'price')::bigint,(v_line->>'total')::bigint,v_stock_request);
  END LOOP;
  FOR v_payment_id IN SELECT value::uuid FROM jsonb_array_elements_text(p_payments) LOOP
    INSERT INTO retail.sale_payment VALUES(p_tenant,p_store,v_sale.id,v_payment_id);
  END LOOP;
  INSERT INTO retail.cash_movement(tenant_id,store_id,request_id,shift_id,actor_id,kind,amount_minor,reason,sale_id)
  VALUES(p_tenant,p_store,gen_random_uuid(),p_shift,p_actor,'SALE',v_total-v_non_cash,CASE WHEN v_non_cash=0 THEN 'cash sale' ELSE 'cash component of sale' END,v_sale.id);
  RETURN v_sale;
END $$;
CREATE OR REPLACE FUNCTION retail.checkout_cash(p_tenant uuid,p_store uuid,p_shift uuid,p_actor uuid,p_request uuid,p_lines jsonb,p_received bigint)
RETURNS retail.sale LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
 SELECT retail.checkout_tenders(p_tenant,p_store,p_shift,p_actor,p_request,p_lines,p_received,'[]'::jsonb);
$$;
CREATE FUNCTION retail.api_checkout_mixed(p_hash text,p_shift uuid,p_request uuid,p_lines jsonb,p_received bigint,p_payments jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;s retail.sale;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF jsonb_typeof(p_payments) IS DISTINCT FROM 'array' OR jsonb_array_length(p_payments) NOT BETWEEN 1 AND 10 THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PAYMENT_SELECTION';
 END IF;
 s:=retail.checkout_tenders(a.tenant_id,a.store_id,p_shift,a.staff_id,p_request,p_lines,p_received,p_payments);
 RETURN jsonb_build_object('id',s.id,'totalMinor',s.total_minor::text,'cashMinor',(s.total_minor-s.noncash_minor)::text,'noncashMinor',s.noncash_minor::text,'changeMinor',s.change_minor::text,'currency',s.currency);
END $$;
-- Until tender-aware refunds exist, the original refund path must never pay out
-- a mixed sale as cash, regardless of the amount of cash originally received.
CREATE FUNCTION retail.guard_cash_refund_tender() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
BEGIN
 IF EXISTS(SELECT 1 FROM retail.sale WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=NEW.sale_id AND noncash_minor>0) THEN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='MIXED_REFUND_UNSUPPORTED';
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER cash_refund_tender BEFORE INSERT ON retail.sale_refund FOR EACH ROW EXECUTE FUNCTION retail.guard_cash_refund_tender();

-- Unapplied confirmations are visible even if checkout failed or the shift closed.
CREATE FUNCTION retail.api_payment_daily(p_hash text,p_day date)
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
 RETURN result;
END $$;
-- Closing a shift cannot silently discard funds already confirmed but not applied.
CREATE FUNCTION retail.guard_shift_unapplied_payment() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
BEGIN
 IF OLD.closed_at IS NULL AND NEW.closed_at IS NOT NULL AND EXISTS(
 SELECT 1 FROM retail.payment_confirmation c WHERE c.tenant_id=NEW.tenant_id AND c.store_id=NEW.store_id AND c.shift_id=NEW.id
 AND NOT EXISTS(SELECT 1 FROM retail.sale_payment p WHERE p.tenant_id=c.tenant_id AND p.store_id=c.store_id AND p.confirmation_id=c.id)
 AND NOT EXISTS(SELECT 1 FROM retail.payment_reversal r WHERE r.tenant_id=c.tenant_id AND r.store_id=c.store_id AND r.confirmation_id=c.id)
 ) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_HAS_UNAPPLIED_PAYMENTS'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER shift_unapplied_payment BEFORE UPDATE ON retail.cash_shift FOR EACH ROW EXECUTE FUNCTION retail.guard_shift_unapplied_payment();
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
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
