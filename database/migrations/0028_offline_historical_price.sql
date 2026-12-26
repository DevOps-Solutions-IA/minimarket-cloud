BEGIN;
-- Owner decision: exact completed cash sale only, original reserved price; no
-- new discounted checkout, no lot-expiry or budget-cap exception.
CREATE TABLE retail.offline_historical_price_approval (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,kind text NOT NULL CHECK(kind IN ('QUOTE','BUDGET')),request_id uuid NOT NULL,
 quote_request_id uuid,budget_request_id uuid,payload_hash text NOT NULL CHECK(payload_hash ~ '^[a-f0-9]{64}$'),
 evidence_sha256 text NOT NULL CHECK(evidence_sha256 ~ '^[a-f0-9]{64}$'),verified_net_cash_minor bigint NOT NULL CHECK(verified_net_cash_minor>=0),
 actor_id uuid NOT NULL,reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,kind,request_id),
 FOREIGN KEY(tenant_id,store_id,quote_request_id) REFERENCES retail.offline_quote_exception(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,budget_request_id) REFERENCES retail.offline_budget_exception(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
 CHECK((kind='QUOTE' AND quote_request_id IS NOT NULL AND quote_request_id=request_id AND budget_request_id IS NULL)
 OR (kind='BUDGET' AND budget_request_id IS NOT NULL AND budget_request_id=request_id AND quote_request_id IS NULL))
);
CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.offline_historical_price_approval FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.offline_historical_price_approval FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation();

CREATE FUNCTION retail.api_offline_historical_price_approve(p_hash text,p_kind text,p_request uuid,p_digest text,p_evidence text,p_net bigint,p_reason text,p_verified boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;x record;v retail.offline_historical_price_approval;g retail.offline_budget_generation;ln jsonb;computed numeric:=0;stale boolean:=false;price record;v_cart uuid;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_kind IS NULL OR p_kind NOT IN ('QUOTE','BUDGET') OR p_request IS NULL OR p_digest IS NULL OR p_digest !~ '^[a-f0-9]{64}$'
 OR p_evidence IS NULL OR p_evidence !~ '^[a-f0-9]{64}$' OR p_net IS NULL OR p_net<0 OR p_verified IS DISTINCT FROM true
 OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 SELECT * INTO v FROM retail.offline_historical_price_approval WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND kind=p_kind AND request_id=p_request;
 IF FOUND THEN
  IF ROW(v.actor_id,v.payload_hash,v.evidence_sha256,v.verified_net_cash_minor,v.reason) IS DISTINCT FROM ROW(a.staff_id,p_digest,p_evidence,p_net,p_reason) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  RETURN jsonb_build_object('kind',p_kind,'requestId',p_request,'status','AUTHORIZED','evidenceSha256',p_evidence);
 END IF;
 IF p_kind='QUOTE' THEN
  SELECT e.payload_hash,e.total_minor,l.cashier_id,l.shift_id,c.request_lines AS lines,c.id AS reservation,
   EXISTS(SELECT 1 FROM retail.offline_sale_resolution r WHERE (r.tenant_id,r.store_id,r.request_id)=(e.tenant_id,e.store_id,e.request_id)) AS resolved
  INTO x FROM retail.offline_quote_exception e JOIN retail.offline_sale_lease l USING(tenant_id,store_id,request_id)
   JOIN retail.suspended_cart c ON (c.tenant_id,c.store_id,c.id)=(l.tenant_id,l.store_id,l.request_id)
   WHERE e.tenant_id=a.tenant_id AND e.store_id=a.store_id AND e.request_id=p_request;
 ELSE
  SELECT i.payload_hash,i.total_minor,b.cashier_id,b.shift_id,i.lines,i.budget_id AS reservation,
   EXISTS(SELECT 1 FROM retail.offline_budget_resolution r WHERE (r.tenant_id,r.store_id,r.request_id)=(i.tenant_id,i.store_id,i.request_id)) AS resolved
  INTO x FROM retail.offline_budget_exception e JOIN retail.offline_budget_intent i USING(tenant_id,store_id,request_id)
   JOIN retail.offline_budget b ON (b.tenant_id,b.store_id,b.id)=(i.tenant_id,i.store_id,i.budget_id)
   WHERE e.tenant_id=a.tenant_id AND e.store_id=a.store_id AND e.request_id=p_request;
 END IF;
 IF NOT FOUND OR x.cashier_id=a.staff_id OR x.payload_hash<>p_digest THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 PERFORM 1 FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=x.shift_id AND closed_at IS NULL FOR UPDATE;
 IF NOT FOUND OR x.resolved OR x.total_minor<>p_net OR NOT EXISTS(SELECT 1 FROM retail.offline_exception_observation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND kind=p_kind AND request_id=p_request AND reason='STALE_PRICE') THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
 v_cart:=x.reservation;
 IF p_kind='BUDGET' THEN
  SELECT * INTO STRICT g FROM retail.offline_budget_generation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND budget_id=x.reservation ORDER BY version DESC LIMIT 1;
  v_cart:=g.cart_id;
  IF v_cart IS NULL OR EXISTS(SELECT 1 FROM jsonb_array_elements(x.lines) l WHERE NOT EXISTS(SELECT 1 FROM jsonb_array_elements(g.remaining) r WHERE r->>'product_id'=l->>'product_id' AND r->>'price_version'=l->>'price_version' AND (r->>'quantity')::bigint >= (l->>'quantity')::bigint)) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
 END IF;
 IF NOT EXISTS(SELECT 1 FROM retail.suspended_cart WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=v_cart AND status='HELD')
 OR EXISTS(SELECT 1 FROM retail.cart_lot cl JOIN retail.stock_lot l ON (l.tenant_id,l.store_id,l.id)=(cl.tenant_id,cl.store_id,cl.lot_id) WHERE cl.tenant_id=a.tenant_id AND cl.store_id=a.store_id AND cl.cart_id=v_cart AND l.expires_on<(clock_timestamp() AT TIME ZONE 'America/Bogota')::date) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
 FOR ln IN SELECT value FROM jsonb_array_elements(x.lines) ORDER BY value->>'product_id' LOOP
  SELECT p.price_minor,cp.version AS current_version,pr.base_unit INTO price
  FROM retail.product_price p JOIN retail.product pr ON (pr.tenant_id,pr.id)=(p.tenant_id,p.product_id)
  JOIN retail.current_price cp ON (cp.tenant_id,cp.store_id,cp.product_id)=(p.tenant_id,p.store_id,p.product_id)
  WHERE p.tenant_id=a.tenant_id AND p.store_id=a.store_id AND p.product_id=(ln->>'product_id')::uuid AND p.version=(ln->>'price_version')::bigint AND pr.active FOR SHARE OF cp,pr;
  IF NOT FOUND OR price.current_version<(ln->>'price_version')::bigint THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
  stale:=stale OR price.current_version>(ln->>'price_version')::bigint;
  computed:=computed+retail.round_cost(price.price_minor::numeric*(ln->>'quantity')::bigint,CASE WHEN price.base_unit='GRAM' THEN 1000 ELSE 1 END);
 END LOOP;
 IF NOT stale OR computed<>x.total_minor THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
 IF p_kind='QUOTE' AND NOT EXISTS(SELECT 1 FROM retail.offline_quote_review WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request AND action='APPROVE_LATE') THEN
  PERFORM retail.api_offline_quote_review(p_hash,p_request,'APPROVE_LATE',p_reason,true);
 ELSIF p_kind='BUDGET' AND NOT EXISTS(SELECT 1 FROM retail.offline_budget_review WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request AND action='APPROVE_LATE') THEN
  PERFORM retail.api_offline_budget_review(p_hash,p_request,'APPROVE_LATE',p_reason,true);
 END IF;
 INSERT INTO retail.offline_historical_price_approval(tenant_id,store_id,kind,request_id,quote_request_id,budget_request_id,payload_hash,evidence_sha256,verified_net_cash_minor,actor_id,reason)
 VALUES(a.tenant_id,a.store_id,p_kind,p_request,CASE WHEN p_kind='QUOTE' THEN p_request END,CASE WHEN p_kind='BUDGET' THEN p_request END,p_digest,p_evidence,p_net,a.staff_id,p_reason);
 RETURN jsonb_build_object('kind',p_kind,'requestId',p_request,'status','AUTHORIZED','evidenceSha256',p_evidence);
END $$;

-- The ordinary checkout branch remains strict. The sole exception is a private
-- canonical reconciliation that already inserted an exact COMMIT resolution in
-- the same transaction; no generic session flag or caller-supplied override.
CREATE FUNCTION retail.offline_historical_price_allowed(p_tenant uuid,p_store uuid,p_shift uuid,p_actor uuid,p_request uuid,p_lines jsonb,p_received bigint,p_payments jsonb)
RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog,retail,pg_temp AS $$
 SELECT p_payments='[]'::jsonb AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(p_lines) l WHERE l ? 'discount_minor') AND (
 EXISTS(SELECT 1 FROM retail.offline_historical_price_approval h
  JOIN retail.offline_quote_exception e ON (e.tenant_id,e.store_id,e.request_id)=(h.tenant_id,h.store_id,h.quote_request_id)
  JOIN retail.offline_sale_lease l ON (l.tenant_id,l.store_id,l.request_id)=(e.tenant_id,e.store_id,e.request_id)
  JOIN retail.offline_sale_resolution r ON (r.tenant_id,r.store_id,r.request_id)=(e.tenant_id,e.store_id,e.request_id)
  JOIN retail.suspended_cart c ON (c.tenant_id,c.store_id,c.id)=(l.tenant_id,l.store_id,l.request_id)
  WHERE h.tenant_id=p_tenant AND h.store_id=p_store AND h.kind='QUOTE' AND h.request_id=p_request AND h.payload_hash=e.payload_hash
    AND r.action='COMMIT' AND r.payload_hash=e.payload_hash AND r.received_minor=p_received AND e.received_minor=p_received
    AND l.shift_id=p_shift AND l.cashier_id=p_actor AND c.request_lines=p_lines AND h.verified_net_cash_minor=e.total_minor)
 OR EXISTS(SELECT 1 FROM retail.offline_historical_price_approval h
  JOIN retail.offline_budget_intent i ON (i.tenant_id,i.store_id,i.request_id)=(h.tenant_id,h.store_id,h.budget_request_id)
  JOIN retail.offline_budget b ON (b.tenant_id,b.store_id,b.id)=(i.tenant_id,i.store_id,i.budget_id)
  JOIN retail.offline_budget_resolution r ON (r.tenant_id,r.store_id,r.request_id)=(i.tenant_id,i.store_id,i.request_id)
  WHERE h.tenant_id=p_tenant AND h.store_id=p_store AND h.kind='BUDGET' AND h.request_id=p_request AND h.payload_hash=i.payload_hash
    AND r.action='COMMIT' AND i.received_minor=p_received AND b.shift_id=p_shift AND b.cashier_id=p_actor AND i.lines=p_lines AND h.verified_net_cash_minor=i.total_minor)
 )
$$;

-- Only re-reserve the exact remainder of an existing budget after its canonical
-- sale consumed part of the current generation. No new customer quote or sale.
CREATE FUNCTION retail.rehold_offline_budget_remainder(p_tenant uuid,p_store uuid,p_actor uuid,p_budget uuid,p_request uuid,p_cart uuid,p_remaining jsonb)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE b retail.offline_budget;g retail.offline_budget_generation;i retail.offline_budget_intent;c retail.suspended_cart;expected jsonb;ln jsonb;pid uuid;qty bigint;ver bigint;req uuid;
BEGIN
 SELECT * INTO STRICT b FROM retail.offline_budget WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_budget AND cashier_id=p_actor;
 SELECT * INTO STRICT i FROM retail.offline_budget_intent WHERE tenant_id=p_tenant AND store_id=p_store AND request_id=p_request AND budget_id=p_budget;
 SELECT * INTO STRICT g FROM retail.offline_budget_generation WHERE tenant_id=p_tenant AND store_id=p_store AND budget_id=p_budget ORDER BY version DESC LIMIT 1;
 IF NOT EXISTS(SELECT 1 FROM retail.offline_budget_resolution WHERE tenant_id=p_tenant AND store_id=p_store AND request_id=p_request AND action='COMMIT')
 OR NOT EXISTS(SELECT 1 FROM retail.suspended_cart WHERE tenant_id=p_tenant AND store_id=p_store AND id=g.cart_id AND status='RELEASED') THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_REQUIRED'; END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('product_id',y->>'product_id','price_version',y->>'price_version','quantity',((y->>'quantity')::bigint-coalesce((x->>'quantity')::bigint,0))::text) ORDER BY y->>'product_id') FILTER(WHERE (y->>'quantity')::bigint>coalesce((x->>'quantity')::bigint,0)),'[]'::jsonb)
 INTO expected FROM jsonb_array_elements(g.remaining) y LEFT JOIN jsonb_array_elements(i.lines) x ON x->>'product_id'=y->>'product_id';
 IF p_remaining IS DISTINCT FROM expected OR expected='[]'::jsonb OR p_cart IS NULL THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_REQUIRED'; END IF;
 IF (SELECT count(*) FROM retail.suspended_cart WHERE tenant_id=p_tenant AND store_id=p_store AND shift_id=b.shift_id AND status='HELD')>=20 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CART_LIMIT'; END IF;
 INSERT INTO retail.suspended_cart(tenant_id,store_id,id,shift_id,actor_id,request_lines,expires_at)
 VALUES(p_tenant,p_store,p_cart,b.shift_id,p_actor,expected,clock_timestamp()+interval '30 seconds') RETURNING * INTO c;
 FOR ln IN SELECT value FROM jsonb_array_elements(expected) ORDER BY value->>'product_id' LOOP
  pid:=(ln->>'product_id')::uuid;qty:=(ln->>'quantity')::bigint;ver:=(ln->>'price_version')::bigint;
  PERFORM 1 FROM retail.current_price cp JOIN retail.product p ON (p.tenant_id,p.id)=(cp.tenant_id,cp.product_id)
  WHERE cp.tenant_id=p_tenant AND cp.store_id=p_store AND cp.product_id=pid AND p.active AND cp.version>=ver FOR SHARE OF cp,p;
  IF NOT FOUND OR NOT EXISTS(SELECT 1 FROM retail.product_price WHERE tenant_id=p_tenant AND store_id=p_store AND product_id=pid AND version=ver)
  OR NOT EXISTS(SELECT 1 FROM retail.stock_value WHERE tenant_id=p_tenant AND store_id=p_store AND product_id=pid) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PRICE_UNAVAILABLE'; END IF;
  INSERT INTO retail.cart_line VALUES(p_tenant,p_store,p_cart,pid,qty,ver);
  req:=gen_random_uuid();
  INSERT INTO retail.cart_stock_event VALUES(p_tenant,p_store,req,p_cart,pid,p_actor,'RESERVE',qty);
  PERFORM retail.apply_stock_movement(p_tenant,p_store,pid,req,p_actor,'RESERVE',qty,'cart:'||p_cart);
 END LOOP;
 INSERT INTO retail.cart_command VALUES(p_tenant,p_store,p_cart,p_actor,'hold',jsonb_build_object('shiftId',b.shift_id,'ttlSeconds',30,'lines',expected),jsonb_build_object('id',p_cart,'status','HELD','expiresAt',c.expires_at),clock_timestamp());
END $$;
CREATE OR REPLACE FUNCTION retail.checkout_tenders(p_tenant uuid,p_store uuid,p_shift uuid,p_actor uuid,p_request uuid,p_lines jsonb,p_received bigint,p_payments jsonb)
RETURNS retail.sale LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE
  v_sale retail.sale; v_shift retail.cash_shift; v_line jsonb; v_quotes jsonb:='[]'::jsonb;
  v_product uuid; v_qty bigint; v_expected bigint; v_price bigint; v_version bigint; v_unit retail.base_unit;
  v_line_total bigint; v_discount bigint; approval retail.sale_discount_authorization; v_total bigint:=0; v_stock_request uuid;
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
  -- Reject an ordinary checkout before the price branch when a reserved offline
  -- request has no canonical exact COMMIT resolution yet.
  IF (EXISTS(SELECT 1 FROM retail.offline_sale_lease WHERE tenant_id=p_tenant AND store_id=p_store AND request_id=p_request)
      AND NOT EXISTS(SELECT 1 FROM retail.offline_sale_resolution WHERE tenant_id=p_tenant AND store_id=p_store AND request_id=p_request AND action='COMMIT'))
     OR (EXISTS(SELECT 1 FROM retail.offline_budget_intent WHERE tenant_id=p_tenant AND store_id=p_store AND request_id=p_request)
      AND NOT EXISTS(SELECT 1 FROM retail.offline_budget_resolution WHERE tenant_id=p_tenant AND store_id=p_store AND request_id=p_request AND action='COMMIT'))
  THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_REQUIRED'; END IF;
  SELECT * INTO v_shift FROM retail.cash_shift WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_shift FOR UPDATE;
  IF NOT FOUND OR v_shift.actor_id<>p_actor THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SHIFT_FORBIDDEN'; END IF;
  IF v_shift.closed_at IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_CLOSED'; END IF;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(p_lines) x WHERE x ? 'discount_minor') THEN
    IF EXISTS(SELECT 1 FROM retail.offline_sale_lease WHERE tenant_id=p_tenant AND store_id=p_store AND request_id=p_request) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_REQUIRED'; END IF;
    SELECT * INTO approval FROM retail.sale_discount_authorization WHERE tenant_id=p_tenant AND store_id=p_store AND request_id=p_request;
    IF NOT FOUND OR ROW(approval.shift_id,approval.cashier_id,approval.lines) IS DISTINCT FROM ROW(p_shift,p_actor,p_lines) OR approval.expires_at<=clock_timestamp() THEN
      RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='DISCOUNT_AUTHORIZATION_REQUIRED'; END IF;
  END IF;
  FOR v_line IN SELECT value FROM jsonb_array_elements(p_lines) LOOP
    IF jsonb_typeof(v_line)<>'object' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT_LINE'; END IF;
    IF NOT (v_line ?& ARRAY['product_id','quantity','price_version']) OR (v_line - ARRAY['product_id','quantity','price_version','discount_minor'])<>'{}'::jsonb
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
    IF v_version<>v_expected THEN
      IF v_version<v_expected OR NOT retail.offline_historical_price_allowed(p_tenant,p_store,p_shift,p_actor,p_request,p_lines,p_received,p_payments) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='STALE_PRICE'; END IF;
      SELECT price_minor INTO v_price FROM retail.product_price WHERE tenant_id=p_tenant AND store_id=p_store AND product_id=v_product AND version=v_expected;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PRICE_UNAVAILABLE'; END IF;
      v_version:=v_expected;
    END IF;
    v_line_total:=retail.round_cost(v_price::numeric*v_qty,CASE WHEN v_unit='GRAM' THEN 1000 ELSE 1 END);
    IF v_line ? 'discount_minor' AND (jsonb_typeof(v_line->'discount_minor') IS DISTINCT FROM 'string' OR (v_line->>'discount_minor') !~ '^[1-9][0-9]{0,18}$') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT_LINE'; END IF;
    v_discount:=coalesce((v_line->>'discount_minor')::bigint,0);
    IF v_discount>v_line_total THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='DISCOUNT_EXCEEDS_GROSS'; END IF;
    v_line_total:=v_line_total-v_discount;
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
  INSERT INTO retail.sale_receipt(tenant_id,store_id,sale_id,snapshot)
  SELECT p_tenant,p_store,v_sale.id,jsonb_build_object('saleId',v_sale.id,'createdAt',v_sale.created_at,'currency',v_sale.currency,'store',st.name,'register',rg.name,'cashierId',p_actor,'totalMinor',v_sale.total_minor::text,'cashMinor',(v_sale.total_minor-v_sale.noncash_minor)::text,'noncashMinor',v_sale.noncash_minor::text,'receivedMinor',p_received::text,'changeMinor',v_sale.change_minor::text,'kind','COMMERCIAL_NON_FISCAL','lines',(SELECT jsonb_agg(jsonb_build_object('productId',sl.product_id,'sku',p.sku,'name',p.name,'unit',sl.base_unit,'quantity',sl.quantity::text,'priceVersion',sl.price_version::text,'priceMinor',sl.unit_price_minor::text,'grossMinor',retail.round_cost(sl.unit_price_minor::numeric*sl.quantity,CASE WHEN sl.base_unit='GRAM' THEN 1000 ELSE 1 END)::text,'discountMinor',(retail.round_cost(sl.unit_price_minor::numeric*sl.quantity,CASE WHEN sl.base_unit='GRAM' THEN 1000 ELSE 1 END)-sl.line_total_minor)::text,'totalMinor',sl.line_total_minor::text) ORDER BY sl.product_id) FROM retail.sale_line sl JOIN retail.product p ON p.tenant_id=sl.tenant_id AND p.id=sl.product_id WHERE sl.tenant_id=p_tenant AND sl.store_id=p_store AND sl.sale_id=v_sale.id))
  FROM retail.store st JOIN retail.register rg ON rg.tenant_id=st.tenant_id AND rg.store_id=st.id WHERE st.tenant_id=p_tenant AND st.id=p_store AND rg.id=v_shift.register_id;
  RETURN v_sale;
END $$;
CREATE OR REPLACE FUNCTION retail.reconcile_offline_budget(p_hash text,p_budget uuid,p_payload text,p_digest text,p_total bigint,p_received bigint,p_change bigint,p_force_review text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;b retail.offline_budget;sh retail.cash_shift;g retail.offline_budget_generation;i retail.offline_budget_intent;r retail.offline_budget_resolution;
 q jsonb;req uuid;lines jsonb;rem jsonb;next_cart uuid; s retail.sale;failure text;exc text;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_budget IS NULL OR p_payload IS NULL OR octet_length(p_payload)>24000 OR p_digest IS NULL OR p_digest<>encode(sha256(convert_to(p_payload,'UTF8')),'hex') OR p_total IS NULL OR p_received IS NULL OR p_change IS NULL OR p_total<0 OR p_received<p_total OR p_change<>p_received-p_total THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 q:=p_payload::jsonb;req:=(q->>'requestId')::uuid;
 IF req IS NULL OR jsonb_typeof(q)<>'object' OR NOT (q ?& ARRAY['tenantId','storeId','terminalId','shiftId','cashierId','requestId','tenderMethod','receivedMinor','lines','budgetId']) OR (q-ARRAY['tenantId','storeId','terminalId','shiftId','cashierId','requestId','tenderMethod','receivedMinor','lines','budgetId'])<>'{}'::jsonb OR q->>'budgetId' IS DISTINCT FROM p_budget::text OR q->>'tenderMethod' IS DISTINCT FROM 'CASH' OR q->>'receivedMinor' IS DISTINCT FROM p_received::text THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 IF ROW(q->>'tenantId',q->>'storeId',q->>'cashierId') IS DISTINCT FROM ROW(a.tenant_id::text,a.store_id::text,a.staff_id::text) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 SELECT * INTO b FROM retail.offline_budget WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_budget;
 IF NOT FOUND OR ROW(b.cashier_id::text,b.shift_id::text,b.terminal_id::text) IS DISTINCT FROM ROW(q->>'cashierId',q->>'shiftId',q->>'terminalId') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF jsonb_typeof(q->'lines') IS DISTINCT FROM 'array' OR jsonb_array_length(q->'lines') NOT BETWEEN 1 AND 50 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(q->'lines') x WHERE jsonb_typeof(x)<>'object' OR NOT (x ?& ARRAY['productId','quantity','priceVersion']) OR (x-ARRAY['productId','quantity','priceVersion'])<>'{}'::jsonb OR jsonb_typeof(x->'quantity') IS DISTINCT FROM 'string' OR jsonb_typeof(x->'priceVersion') IS DISTINCT FROM 'string' OR (x->>'quantity') !~ '^[1-9][0-9]{0,17}$' OR (x->>'priceVersion') !~ '^[1-9][0-9]{0,17}$' OR (x->>'productId') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') OR (SELECT count(DISTINCT x->>'productId') FROM jsonb_array_elements(q->'lines') x)<>jsonb_array_length(q->'lines') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 SELECT jsonb_agg(jsonb_build_object('product_id',x->>'productId','quantity',x->>'quantity','price_version',x->>'priceVersion') ORDER BY x->>'productId') INTO lines FROM jsonb_array_elements(q->'lines') x;
 PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||req,0));
 SELECT * INTO STRICT sh FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=b.shift_id FOR UPDATE;
 SELECT * INTO i FROM retail.offline_budget_intent WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req;
 IF FOUND THEN
  IF ROW(i.budget_id,i.payload,i.payload_hash,i.total_minor,i.received_minor,i.change_minor) IS DISTINCT FROM ROW(p_budget,p_payload,p_digest,p_total,p_received,p_change) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 ELSE
  IF EXISTS(SELECT 1 FROM retail.sale WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req) OR EXISTS(SELECT 1 FROM retail.cart_command WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req) OR EXISTS(SELECT 1 FROM retail.offline_sale_lease WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  IF sh.closed_at IS NOT NULL OR EXISTS(SELECT 1 FROM retail.offline_budget_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND budget_id=p_budget) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
  INSERT INTO retail.offline_budget_intent(tenant_id,store_id,request_id,budget_id,payload,payload_hash,lines,total_minor,received_minor,change_minor) VALUES(a.tenant_id,a.store_id,req,p_budget,p_payload,p_digest,lines,p_total,p_received,p_change);
 END IF;
 SELECT * INTO r FROM retail.offline_budget_resolution WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req;
 IF FOUND THEN
  IF r.action='NO_PHYSICAL_SALE' THEN RETURN jsonb_build_object('outcome','NO_PHYSICAL_SALE','tenantId',a.tenant_id,'storeId',a.store_id,'terminalId',b.terminal_id,'requestId',req,'payloadHash',p_digest); END IF;
  SELECT * INTO STRICT s FROM retail.sale WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req;
 ELSE
  SELECT * INTO STRICT g FROM retail.offline_budget_generation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND budget_id=p_budget ORDER BY version DESC LIMIT 1;
  SELECT reason INTO exc FROM retail.offline_budget_exception WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req;
  IF p_force_review IS NOT NULL THEN failure:=p_force_review;
  ELSIF exc IS NOT NULL AND NOT EXISTS(SELECT 1 FROM retail.offline_budget_review WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req AND action='APPROVE_LATE') THEN failure:=exc;
  ELSIF b.expires_at<=clock_timestamp() AND NOT EXISTS(SELECT 1 FROM retail.offline_budget_review WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req AND action='APPROVE_LATE') THEN failure:='BUDGET_EXPIRED';
  ELSIF g.cart_id IS NULL OR EXISTS(SELECT 1 FROM jsonb_array_elements(lines) x WHERE NOT EXISTS(SELECT 1 FROM jsonb_array_elements(g.remaining) y WHERE y->>'product_id'=x->>'product_id' AND y->>'price_version'=x->>'price_version' AND (y->>'quantity')::bigint >= (x->>'quantity')::bigint)) THEN failure:='BUDGET_EXCEEDED';
  ELSIF EXISTS(SELECT 1 FROM retail.cart_lot cl JOIN retail.stock_lot l ON l.tenant_id=cl.tenant_id AND l.store_id=cl.store_id AND l.id=cl.lot_id WHERE cl.tenant_id=a.tenant_id AND cl.store_id=a.store_id AND cl.cart_id=g.cart_id AND l.expires_on<(clock_timestamp() AT TIME ZONE 'America/Bogota')::date) THEN failure:='BUDGET_LOT_EXPIRED';
  ELSE
   BEGIN
    SELECT coalesce(jsonb_agg(jsonb_build_object('product_id',y->>'product_id','price_version',y->>'price_version','quantity',((y->>'quantity')::bigint-coalesce((x->>'quantity')::bigint,0))::text) ORDER BY y->>'product_id') FILTER(WHERE (y->>'quantity')::bigint>coalesce((x->>'quantity')::bigint,0)),'[]'::jsonb)
    INTO rem FROM jsonb_array_elements(g.remaining) y LEFT JOIN jsonb_array_elements(lines) x ON x->>'product_id'=y->>'product_id';
    PERFORM retail.release_cart_stock(a.tenant_id,a.store_id,g.cart_id,a.staff_id);
    UPDATE retail.suspended_cart SET status='RELEASED',finished_at=clock_timestamp() WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=g.cart_id AND status='HELD';
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
    INSERT INTO retail.offline_budget_resolution(tenant_id,store_id,request_id,action) VALUES(a.tenant_id,a.store_id,req,'COMMIT');
    s:=retail.checkout_cash(a.tenant_id,a.store_id,b.shift_id,a.staff_id,req,lines,p_received);
    IF ROW(s.total_minor,s.cash_received_minor,s.change_minor) IS DISTINCT FROM ROW(p_total,p_received,p_change) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
    IF rem<>'[]'::jsonb THEN
     next_cart:=gen_random_uuid();
     PERFORM retail.rehold_offline_budget_remainder(a.tenant_id,a.store_id,a.staff_id,p_budget,req,next_cart,rem);
    END IF;
    INSERT INTO retail.offline_budget_generation(tenant_id,store_id,budget_id,version,cart_id,remaining) VALUES(a.tenant_id,a.store_id,p_budget,g.version+1,next_cart,rem);
   EXCEPTION WHEN SQLSTATE '22023' OR SQLSTATE '23514' OR SQLSTATE '55000' THEN
    GET STACKED DIAGNOSTICS failure=MESSAGE_TEXT;
    IF failure NOT IN ('STALE_PRICE','PRICE_UNAVAILABLE','INSUFFICIENT_CASH','INSUFFICIENT_AVAILABLE_STOCK','INSUFFICIENT_UNEXPIRED_STOCK','INVALID_OFFLINE_INTENT','CART_LIMIT','PAYMENT_SELECTION_INCOMPLETE','OFFLINE_LEASE_REQUIRED') THEN RAISE; END IF;
   END;
  END IF;
  IF failure IS NOT NULL THEN
   INSERT INTO retail.offline_budget_exception(tenant_id,store_id,request_id,reason) VALUES(a.tenant_id,a.store_id,req,failure) ON CONFLICT DO NOTHING;
   RETURN jsonb_build_object('outcome','PENDING_REVIEW','tenantId',a.tenant_id,'storeId',a.store_id,'terminalId',b.terminal_id,'requestId',req,'payloadHash',p_digest,'reason',failure);
  END IF;
 END IF;
 RETURN jsonb_build_object('outcome','ACKNOWLEDGED','tenantId',a.tenant_id,'storeId',a.store_id,'terminalId',b.terminal_id,'requestId',req,'payloadHash',p_digest,'saleId',s.id,'totalMinor',s.total_minor::text,'receivedMinor',s.cash_received_minor::text,'changeMinor',s.change_minor::text);
END $$;
-- An independently attested completed physical sale must not subsequently be
-- declared a non-sale merely to release its reservation. Corrections remain
-- an independently authorized commercial procedure, never a deletion.
CREATE FUNCTION retail.reject_historical_price_no_sale() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
BEGIN
 IF NEW.action='NO_PHYSICAL_SALE' AND EXISTS(SELECT 1 FROM retail.offline_historical_price_approval h
  WHERE (h.tenant_id,h.store_id,h.request_id)=(NEW.tenant_id,NEW.store_id,NEW.request_id)
  AND h.kind=CASE TG_TABLE_NAME WHEN 'offline_quote_review' THEN 'QUOTE' ELSE 'BUDGET' END)
 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER historical_price_no_sale_guard BEFORE INSERT ON retail.offline_quote_review FOR EACH ROW EXECUTE FUNCTION retail.reject_historical_price_no_sale();
CREATE TRIGGER historical_price_no_sale_guard BEFORE INSERT ON retail.offline_budget_review FOR EACH ROW EXECUTE FUNCTION retail.reject_historical_price_no_sale();
REVOKE ALL ON FUNCTION retail.reject_historical_price_no_sale() FROM PUBLIC;
REVOKE ALL ON FUNCTION retail.api_offline_historical_price_approve(text,text,uuid,text,text,bigint,text,boolean),retail.offline_historical_price_allowed(uuid,uuid,uuid,uuid,uuid,jsonb,bigint,jsonb),retail.rehold_offline_budget_remainder(uuid,uuid,uuid,uuid,uuid,uuid,jsonb) FROM PUBLIC;
REVOKE ALL ON TABLE retail.offline_historical_price_approval FROM PUBLIC;
COMMIT;
