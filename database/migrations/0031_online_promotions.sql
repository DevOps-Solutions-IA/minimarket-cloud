BEGIN;
-- Branch-scoped immutable product promotions. Half-open UTC validity, exact basis points.
CREATE TABLE retail.online_promotion (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,product_id uuid NOT NULL,
 admin_id uuid NOT NULL,priority integer NOT NULL CHECK(priority BETWEEN 1 AND 1000000),
 minimum_quantity bigint NOT NULL CHECK(minimum_quantity>0),
 discount_bps integer NOT NULL CHECK(discount_bps BETWEEN 1 AND 10000),
 starts_at timestamptz NOT NULL,ends_at timestamptz NOT NULL,
 reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),
 approved_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id), UNIQUE(tenant_id,store_id,id,product_id),
 FOREIGN KEY(tenant_id,store_id,product_id) REFERENCES retail.current_price(tenant_id,store_id,product_id),
 FOREIGN KEY(tenant_id,store_id,admin_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
 CHECK(isfinite(starts_at) AND isfinite(ends_at) AND starts_at<ends_at)
);
CREATE INDEX online_promotion_selection ON retail.online_promotion(tenant_id,store_id,product_id,priority DESC,starts_at,ends_at);
CREATE TABLE retail.online_promotion_revocation (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,promotion_id uuid NOT NULL,request_id uuid NOT NULL,admin_id uuid NOT NULL,
 reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),revoked_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,promotion_id),UNIQUE(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,promotion_id) REFERENCES retail.online_promotion(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,admin_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE TABLE retail.online_sale_pricing (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,sale_id uuid NOT NULL,
 selected_at timestamptz NOT NULL,expected_quote text CHECK(expected_quote ~ '^[a-f0-9]{64}$'),
 quote_hash text NOT NULL CHECK(quote_hash ~ '^[a-f0-9]{64}$'),
 CHECK(expected_quote IS NULL OR expected_quote=quote_hash),
 mode text NOT NULL CHECK(mode IN ('AUTOMATIC','MANUAL')),
 lines jsonb NOT NULL CHECK(jsonb_typeof(lines)='array' AND jsonb_array_length(lines) BETWEEN 1 AND 100),
 PRIMARY KEY(tenant_id,store_id,sale_id),
 FOREIGN KEY(tenant_id,store_id,sale_id) REFERENCES retail.sale(tenant_id,store_id,id)
);
CREATE TABLE retail.online_promotion_application (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,sale_id uuid NOT NULL,product_id uuid NOT NULL,promotion_id uuid NOT NULL,
 discount_minor bigint NOT NULL CHECK(discount_minor>=0),
 PRIMARY KEY(tenant_id,store_id,sale_id,product_id),
 FOREIGN KEY(tenant_id,store_id,sale_id,product_id) REFERENCES retail.sale_line(tenant_id,store_id,sale_id,product_id),
 FOREIGN KEY(tenant_id,store_id,sale_id) REFERENCES retail.online_sale_pricing(tenant_id,store_id,sale_id),
 FOREIGN KEY(tenant_id,store_id,promotion_id,product_id) REFERENCES retail.online_promotion(tenant_id,store_id,id,product_id)
);
CREATE INDEX online_promotion_application_rule ON retail.online_promotion_application(tenant_id,store_id,promotion_id);
DO $$ DECLARE t text; BEGIN
 FOREACH t IN ARRAY ARRAY['online_promotion','online_promotion_revocation','online_sale_pricing','online_promotion_application'] LOOP
 EXECUTE format('CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.%I FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 EXECUTE format('CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.%I FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 END LOOP;
END $$;
-- Shared for online pricing; exclusive for rule writes. No stock or shift access in rule writers.
CREATE FUNCTION retail.promotion_lock_key(p_tenant uuid,p_store uuid) RETURNS bigint
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT hashtextextended('promotion:'||p_tenant||':'||p_store,0)
$$;
CREATE FUNCTION retail.api_promotion_create(p_hash text,p_id uuid,p_product uuid,p_priority integer,p_min bigint,p_bps integer,p_start timestamptz,p_end timestamptz,p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; r retail.online_promotion;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_id IS NULL OR p_product IS NULL OR p_priority IS NULL OR p_priority NOT BETWEEN 1 AND 1000000 OR p_min IS NULL OR p_min<=0 OR p_bps IS NULL OR p_bps NOT BETWEEN 1 AND 10000 OR p_start IS NULL OR p_end IS NULL OR NOT isfinite(p_start) OR NOT isfinite(p_end) OR p_start>=p_end OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PROMOTION'; END IF;
 PERFORM pg_advisory_xact_lock(retail.promotion_lock_key(a.tenant_id,a.store_id));
 SELECT * INTO r FROM retail.online_promotion WHERE (tenant_id,store_id,id)=(a.tenant_id,a.store_id,p_id);
 IF FOUND THEN
  IF ROW(r.product_id,r.admin_id,r.priority,r.minimum_quantity,r.discount_bps,r.starts_at,r.ends_at,r.reason) IS DISTINCT FROM ROW(p_product,a.staff_id,p_priority,p_min,p_bps,p_start,p_end,p_reason) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 ELSE
  IF p_end<=clock_timestamp() THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PROMOTION'; END IF;
  IF NOT EXISTS(SELECT 1 FROM retail.current_price c JOIN retail.product p ON p.tenant_id=c.tenant_id AND p.id=c.product_id WHERE (c.tenant_id,c.store_id,c.product_id)=(a.tenant_id,a.store_id,p_product) AND p.active) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PRICE_UNAVAILABLE'; END IF;
  IF EXISTS(SELECT 1 FROM retail.online_promotion x WHERE (x.tenant_id,x.store_id,x.product_id,x.priority)=(a.tenant_id,a.store_id,p_product,p_priority) AND x.starts_at<p_end AND p_start<x.ends_at AND NOT EXISTS(SELECT 1 FROM retail.online_promotion_revocation v WHERE (v.tenant_id,v.store_id,v.promotion_id)=(x.tenant_id,x.store_id,x.id))) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='PROMOTION_PRIORITY_CONFLICT'; END IF;
  INSERT INTO retail.online_promotion(tenant_id,store_id,id,product_id,admin_id,priority,minimum_quantity,discount_bps,starts_at,ends_at,reason)
  VALUES(a.tenant_id,a.store_id,p_id,p_product,a.staff_id,p_priority,p_min,p_bps,p_start,p_end,p_reason) RETURNING * INTO r;
 END IF;
 RETURN jsonb_build_object('id',r.id,'approvedAt',r.approved_at);
END $$;
CREATE FUNCTION retail.api_promotion_revoke(p_hash text,p_id uuid,p_request uuid,p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; r retail.online_promotion_revocation;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_id IS NULL OR p_request IS NULL OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PROMOTION'; END IF;
 PERFORM pg_advisory_xact_lock(retail.promotion_lock_key(a.tenant_id,a.store_id));
 SELECT * INTO r FROM retail.online_promotion_revocation WHERE (tenant_id,store_id,promotion_id)=(a.tenant_id,a.store_id,p_id);
 IF FOUND THEN
  IF ROW(r.request_id,r.admin_id,r.reason) IS DISTINCT FROM ROW(p_request,a.staff_id,p_reason) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 ELSE
  IF EXISTS(SELECT 1 FROM retail.online_promotion_revocation WHERE (tenant_id,store_id,request_id)=(a.tenant_id,a.store_id,p_request)) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  IF NOT EXISTS(SELECT 1 FROM retail.online_promotion WHERE (tenant_id,store_id,id)=(a.tenant_id,a.store_id,p_id)) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
  INSERT INTO retail.online_promotion_revocation(tenant_id,store_id,promotion_id,request_id,admin_id,reason) VALUES(a.tenant_id,a.store_id,p_id,p_request,a.staff_id,p_reason) RETURNING * INTO r;
 END IF;
 RETURN jsonb_build_object('id',r.promotion_id,'revokedAt',r.revoked_at);
END $$;
CREATE FUNCTION retail.api_promotion_list(p_hash text,p_product uuid,p_after uuid,p_limit integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_product IS NULL OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PROMOTION'; END IF;
 SELECT coalesce(jsonb_agg(to_jsonb(z) ORDER BY z.id),'[]'::jsonb) INTO result FROM (
 SELECT p.id,p.product_id AS "productId",p.priority,p.minimum_quantity::text AS "minimumQuantity",p.discount_bps AS "discountBps",p.starts_at AS "startsAt",p.ends_at AS "endsAt",p.admin_id AS "adminId",p.reason,p.approved_at AS "approvedAt",v.revoked_at AS "revokedAt",v.admin_id AS "revokedBy",v.reason AS "revocationReason"
 FROM retail.online_promotion p LEFT JOIN retail.online_promotion_revocation v ON (p.tenant_id,p.store_id,p.id)=(v.tenant_id,v.store_id,v.promotion_id)
 WHERE (p.tenant_id,p.store_id,p.product_id)=(a.tenant_id,a.store_id,p_product) AND (p_after IS NULL OR p.id>p_after) ORDER BY p.id LIMIT p_limit) z;
 RETURN result;
END $$;
-- Caller owns the branch shared lock and current-price locks. One rule per line; manual sale excludes all automatic offers.
CREATE FUNCTION retail.promotion_price_line(p_tenant uuid,p_store uuid,p_product uuid,p_qty bigint,p_version bigint,p_gross bigint,p_manual bigint,p_auto boolean,p_at timestamptz)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE r retail.online_promotion; d bigint:=p_manual;
BEGIN
 IF p_auto THEN
  SELECT * INTO r FROM retail.online_promotion x WHERE (x.tenant_id,x.store_id,x.product_id)=(p_tenant,p_store,p_product) AND x.approved_at<=p_at AND x.starts_at<=p_at AND p_at<x.ends_at AND x.minimum_quantity<=p_qty
   AND NOT EXISTS(SELECT 1 FROM retail.online_promotion_revocation v WHERE (v.tenant_id,v.store_id,v.promotion_id)=(x.tenant_id,x.store_id,x.id))
  ORDER BY x.priority DESC,x.id LIMIT 1;
  IF FOUND THEN d:=retail.round_cost(p_gross::numeric*r.discount_bps,10000); END IF;
 END IF;
 IF d>p_gross THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='DISCOUNT_EXCEEDS_GROSS'; END IF;
 RETURN jsonb_build_object('productId',p_product,'quantity',p_qty::text,'priceVersion',p_version::text,'grossMinor',p_gross::text,'discountMinor',d::text,'totalMinor',(p_gross-d)::text,'promotionId',r.id);
END $$;
CREATE FUNCTION retail.promotion_quote_hash(p_tenant uuid,p_store uuid,p_shift uuid,p_actor uuid,p_lines jsonb)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT encode(sha256(convert_to(jsonb_build_array('ONLINE_PROMOTION_V1',p_tenant,p_store,p_shift,p_actor,p_lines)::text,'UTF8')),'hex')
$$;
CREATE FUNCTION retail.api_promotion_quote(p_hash text,p_shift uuid,p_lines jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; sh retail.cash_shift; ln jsonb; l jsonb; plan jsonb:='[]'; pr uuid; qty bigint; ver bigint; actual bigint; price bigint; unit retail.base_unit; at_time timestamptz; total bigint:=0;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_shift IS NULL OR jsonb_typeof(p_lines) IS DISTINCT FROM 'array' OR jsonb_array_length(p_lines) NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT'; END IF;
 PERFORM pg_advisory_xact_lock_shared(retail.promotion_lock_key(a.tenant_id,a.store_id));
 SELECT * INTO sh FROM retail.cash_shift WHERE (tenant_id,store_id,id)=(a.tenant_id,a.store_id,p_shift) FOR SHARE;
 IF NOT FOUND OR sh.actor_id<>a.staff_id THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SHIFT_FORBIDDEN'; END IF;
 IF sh.closed_at IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_CLOSED'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(p_lines) x WHERE jsonb_typeof(x)<>'object' OR NOT (x ?& ARRAY['product_id','quantity','price_version']) OR (x-ARRAY['product_id','quantity','price_version'])<>'{}'::jsonb OR jsonb_typeof(x->'product_id') IS DISTINCT FROM 'string' OR jsonb_typeof(x->'quantity') IS DISTINCT FROM 'string' OR jsonb_typeof(x->'price_version') IS DISTINCT FROM 'string' OR (x->>'product_id') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' OR (x->>'quantity') !~ '^[1-9][0-9]{0,18}$' OR (x->>'price_version') !~ '^[1-9][0-9]{0,18}$') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT_LINE'; END IF;
 IF (SELECT count(DISTINCT value->>'product_id') FROM jsonb_array_elements(p_lines))<>jsonb_array_length(p_lines) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='DUPLICATE_CHECKOUT_PRODUCT'; END IF;
 at_time:=clock_timestamp();
 FOR ln IN SELECT value FROM jsonb_array_elements(p_lines) ORDER BY value->>'product_id' LOOP
  pr:=(ln->>'product_id')::uuid;qty:=(ln->>'quantity')::bigint;ver:=(ln->>'price_version')::bigint;
  SELECT p.price_minor,c.version,x.base_unit INTO price,actual,unit FROM retail.current_price c JOIN retail.product_price p USING(tenant_id,store_id,product_id,version) JOIN retail.product x ON x.tenant_id=c.tenant_id AND x.id=c.product_id WHERE (c.tenant_id,c.store_id,c.product_id)=(a.tenant_id,a.store_id,pr) AND x.active FOR SHARE OF c,x;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PRICE_UNAVAILABLE'; END IF;
  IF actual<>ver THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='STALE_PRICE'; END IF;
  l:=retail.promotion_price_line(a.tenant_id,a.store_id,pr,qty,ver,retail.round_cost(price::numeric*qty,CASE WHEN unit='GRAM' THEN 1000 ELSE 1 END),0,true,at_time);
  plan:=plan||jsonb_build_array(l);total:=total+(l->>'totalMinor')::bigint;
 END LOOP;
 RETURN jsonb_build_object('basis','ADVISORY_ONLINE','reserved',false,'quoteHash',retail.promotion_quote_hash(a.tenant_id,a.store_id,p_shift,a.staff_id,plan),'lines',plan,'totalMinor',total::text,'selectedAt',at_time);
END $$;
CREATE FUNCTION retail.api_sale_promotion_evidence(p_hash text,p_sale uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; r retail.online_sale_pricing;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF NOT EXISTS(SELECT 1 FROM retail.sale s WHERE (s.tenant_id,s.store_id,s.id)=(a.tenant_id,a.store_id,p_sale) AND (a.role='ADMIN' OR s.actor_id=a.staff_id)) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 SELECT * INTO r FROM retail.online_sale_pricing WHERE (tenant_id,store_id,sale_id)=(a.tenant_id,a.store_id,p_sale);
 IF NOT FOUND THEN RETURN jsonb_build_object('saleId',p_sale,'mode','NO_ONLINE_PRICING_EVIDENCE'); END IF;
 RETURN jsonb_build_object('saleId',p_sale,'mode',r.mode,'selectedAt',r.selected_at,'quoteHash',r.quote_hash,'expectedQuote',r.expected_quote,'lines',r.lines);
END $$;
CREATE FUNCTION retail.checkout_tenders_controlled(p_tenant uuid,p_store uuid,p_shift uuid,p_actor uuid,p_request uuid,p_lines jsonb,p_received bigint,p_payments jsonb,p_online boolean,p_expected_quote text)
RETURNS retail.sale LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE
  v_sale retail.sale; v_shift retail.cash_shift; v_line jsonb; v_quotes jsonb:='[]'::jsonb;
  v_product uuid; v_qty bigint; v_expected bigint; v_price bigint; v_version bigint; v_unit retail.base_unit;
  v_line_total bigint; v_discount bigint; approval retail.sale_discount_authorization; v_total bigint:=0; v_stock_request uuid;
  v_non_cash bigint:=0; v_payment_id uuid; v_payment retail.payment_confirmation;
  v_manual boolean; v_plan jsonb:='[]'; v_priced jsonb; v_at timestamptz; v_quote_hash text; v_context retail.online_sale_pricing;
BEGIN
  PERFORM retail.require_actor(p_tenant,p_store,p_actor);
  IF p_request IS NULL OR p_shift IS NULL OR p_received IS NULL OR p_received<0 OR p_lines IS NULL OR jsonb_typeof(p_lines)<>'array' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT';
  END IF;
  IF jsonb_array_length(p_lines) NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT_LINES'; END IF;
  IF jsonb_typeof(p_payments) IS DISTINCT FROM 'array' OR jsonb_array_length(p_payments)>10 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PAYMENT_SELECTION'; END IF;
  IF (SELECT count(DISTINCT value) FROM jsonb_array_elements(p_payments))<>jsonb_array_length(p_payments) OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_payments) WHERE jsonb_typeof(value)<>'string') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PAYMENT_SELECTION'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||p_tenant::text||':'||p_store::text||':'||p_request::text,0));
  IF p_online THEN
    IF p_expected_quote IS NOT NULL AND p_expected_quote !~ '^[a-f0-9]{64}$' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PROMOTION'; END IF;
    PERFORM pg_advisory_xact_lock_shared(retail.promotion_lock_key(p_tenant,p_store));
  END IF;
  SELECT * INTO v_sale FROM retail.sale WHERE tenant_id=p_tenant AND store_id=p_store AND request_id=p_request;
  IF FOUND THEN
    IF ROW(v_sale.shift_id,v_sale.actor_id,v_sale.request_lines,v_sale.cash_received_minor,v_sale.request_payment_ids) IS DISTINCT FROM ROW(p_shift,p_actor,p_lines,p_received,p_payments) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT';
    END IF;
    IF p_online THEN
      SELECT * INTO v_context FROM retail.online_sale_pricing WHERE (tenant_id,store_id,sale_id)=(p_tenant,p_store,v_sale.id);
      IF p_expected_quote IS DISTINCT FROM v_context.expected_quote THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
    END IF;
    RETURN v_sale;
  END IF;
  IF p_online AND (EXISTS(SELECT 1 FROM retail.offline_sale_lease WHERE (tenant_id,store_id,request_id)=(p_tenant,p_store,p_request)) OR EXISTS(SELECT 1 FROM retail.offline_budget_intent WHERE (tenant_id,store_id,request_id)=(p_tenant,p_store,p_request))) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_REQUIRED'; END IF;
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
  v_manual:=EXISTS(SELECT 1 FROM jsonb_array_elements(p_lines) x WHERE x ? 'discount_minor');
  IF p_online AND NOT v_manual AND EXISTS(SELECT 1 FROM retail.sale_discount_authorization WHERE (tenant_id,store_id,request_id)=(p_tenant,p_store,p_request)) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='DISCOUNT_AUTHORIZATION_REQUIRED'; END IF;
  IF v_manual THEN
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
  IF p_online THEN v_at:=clock_timestamp(); END IF;
  -- Stable ordering for product locks across registers.
  FOR v_line IN SELECT value FROM jsonb_array_elements(p_lines) ORDER BY value->>'product_id' LOOP
    v_product:=(v_line->>'product_id')::uuid; v_qty:=(v_line->>'quantity')::bigint; v_expected:=(v_line->>'price_version')::bigint;
    SELECT p.price_minor,c.version,x.base_unit INTO v_price,v_version,v_unit
    FROM retail.current_price c JOIN retail.product_price p USING(tenant_id,store_id,product_id,version)
    JOIN retail.product x ON x.tenant_id=c.tenant_id AND x.id=c.product_id
    WHERE c.tenant_id=p_tenant AND c.store_id=p_store AND c.product_id=v_product AND x.active FOR SHARE OF c,x;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PRICE_UNAVAILABLE'; END IF;
    IF v_version<>v_expected THEN
      IF p_online OR v_version<v_expected OR NOT retail.offline_historical_price_allowed(p_tenant,p_store,p_shift,p_actor,p_request,p_lines,p_received,p_payments) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='STALE_PRICE'; END IF;
      SELECT price_minor INTO v_price FROM retail.product_price WHERE tenant_id=p_tenant AND store_id=p_store AND product_id=v_product AND version=v_expected;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PRICE_UNAVAILABLE'; END IF;
      v_version:=v_expected;
    END IF;
    v_line_total:=retail.round_cost(v_price::numeric*v_qty,CASE WHEN v_unit='GRAM' THEN 1000 ELSE 1 END);
    IF v_line ? 'discount_minor' AND (jsonb_typeof(v_line->'discount_minor') IS DISTINCT FROM 'string' OR (v_line->>'discount_minor') !~ '^[1-9][0-9]{0,18}$') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT_LINE'; END IF;
    v_discount:=coalesce((v_line->>'discount_minor')::bigint,0);
    IF v_discount>v_line_total THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='DISCOUNT_EXCEEDS_GROSS'; END IF;
    IF p_online THEN
      v_priced:=retail.promotion_price_line(p_tenant,p_store,v_product,v_qty,v_version,v_line_total,v_discount,NOT v_manual,v_at);
      v_plan:=v_plan||jsonb_build_array(v_priced);
      v_discount:=(v_priced->>'discountMinor')::bigint;
    END IF;
    v_line_total:=v_line_total-v_discount;
    v_total:=v_total+v_line_total;
    v_quotes:=v_quotes||jsonb_build_array(jsonb_build_object('product',v_product,'quantity',v_qty,'price_version',v_version,'unit',v_unit,'price',v_price,'total',v_line_total));
  END LOOP;
  IF p_online THEN
    v_quote_hash:=retail.promotion_quote_hash(p_tenant,p_store,p_shift,p_actor,v_plan);
    IF p_expected_quote IS NOT NULL AND p_expected_quote<>v_quote_hash THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='STALE_PROMOTION_QUOTE'; END IF;
  END IF;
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
  IF p_online THEN
    INSERT INTO retail.online_sale_pricing VALUES(p_tenant,p_store,v_sale.id,v_at,p_expected_quote,v_quote_hash,CASE WHEN v_manual THEN 'MANUAL' ELSE 'AUTOMATIC' END,v_plan);
    INSERT INTO retail.online_promotion_application
    SELECT p_tenant,p_store,v_sale.id,(x->>'productId')::uuid,(x->>'promotionId')::uuid,(x->>'discountMinor')::bigint FROM jsonb_array_elements(v_plan) x WHERE x->>'promotionId' IS NOT NULL;
  END IF;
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
-- Existing offline/private path is the original contract with promotion disabled.
CREATE OR REPLACE FUNCTION retail.checkout_tenders(p_tenant uuid,p_store uuid,p_shift uuid,p_actor uuid,p_request uuid,p_lines jsonb,p_received bigint,p_payments jsonb)
RETURNS retail.sale LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
 SELECT retail.checkout_tenders_controlled(p_tenant,p_store,p_shift,p_actor,p_request,p_lines,p_received,p_payments,false,NULL);
$$;
CREATE FUNCTION retail.api_checkout_online(p_hash text,p_shift uuid,p_request uuid,p_lines jsonb,p_received bigint,p_quote text)
RETURNS TABLE(id uuid,total_minor text,change_minor text,currency text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; s retail.sale;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 s:=retail.checkout_tenders_controlled(a.tenant_id,a.store_id,p_shift,a.staff_id,p_request,p_lines,p_received,'[]'::jsonb,true,p_quote);
 RETURN QUERY SELECT s.id,s.total_minor::text,s.change_minor::text,s.currency;
END $$;
CREATE FUNCTION retail.api_checkout_mixed_online(p_hash text,p_shift uuid,p_request uuid,p_lines jsonb,p_received bigint,p_payments jsonb,p_quote text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; s retail.sale;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF jsonb_typeof(p_payments) IS DISTINCT FROM 'array' OR jsonb_array_length(p_payments) NOT BETWEEN 1 AND 10 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PAYMENT_SELECTION'; END IF;
 s:=retail.checkout_tenders_controlled(a.tenant_id,a.store_id,p_shift,a.staff_id,p_request,p_lines,p_received,p_payments,true,p_quote);
 RETURN jsonb_build_object('id',s.id,'totalMinor',s.total_minor::text,'cashMinor',(s.total_minor-s.noncash_minor)::text,'noncashMinor',s.noncash_minor::text,'changeMinor',s.change_minor::text,'currency',s.currency);
END $$;
-- Preserve legacy SQL API signature, do not leave an alternative promotion-free online boundary.
CREATE OR REPLACE FUNCTION retail.api_checkout(p_hash text,p_shift uuid,p_request uuid,p_lines jsonb,p_received bigint)
RETURNS TABLE(id uuid,total_minor text,change_minor text,currency text)
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
 SELECT * FROM retail.api_checkout_online(p_hash,p_shift,p_request,p_lines,p_received,NULL);
$$;
CREATE OR REPLACE FUNCTION retail.api_checkout_mixed(p_hash text,p_shift uuid,p_request uuid,p_lines jsonb,p_received bigint,p_payments jsonb)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
 SELECT retail.api_checkout_mixed_online(p_hash,p_shift,p_request,p_lines,p_received,p_payments,NULL);
$$;
CREATE OR REPLACE FUNCTION retail.api_cart_command(p_hash text,p_request uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; old retail.cart_command; sh retail.cash_shift; c retail.suspended_cart; ln jsonb; pid uuid; qty bigint; ver bigint; current_ver bigint; req uuid; result jsonb; sale retail.sale; ttl integer; priced_lines jsonb; discounts jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_request IS NULL OR p_action IS NULL OR jsonb_typeof(p_input) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CART'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('cart:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 SELECT * INTO old FROM retail.cart_command WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 IF FOUND THEN
   IF ROW(old.actor_id,old.action,old.input) IS DISTINCT FROM ROW(a.staff_id,p_action,p_input) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
   RETURN old.result;
 END IF;
 IF p_action IN ('checkout','checkout-mixed') THEN
   PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
   PERFORM pg_advisory_xact_lock_shared(retail.promotion_lock_key(a.tenant_id,a.store_id));
   IF EXISTS(SELECT 1 FROM retail.sale WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 END IF;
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
   IF EXISTS(SELECT 1 FROM retail.offline_sale_lease l WHERE l.tenant_id=c.tenant_id AND l.store_id=c.store_id AND l.request_id=c.id) OR EXISTS(SELECT 1 FROM retail.offline_budget_generation g WHERE g.tenant_id=c.tenant_id AND g.store_id=c.store_id AND g.cart_id=c.id) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_REQUIRED'; END IF;
   IF c.status<>'HELD' THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CART_NOT_HELD'; END IF;
   IF p_action='release' THEN
     PERFORM retail.release_cart_stock(a.tenant_id,a.store_id,c.id,a.staff_id);
     UPDATE retail.suspended_cart SET status=CASE WHEN expires_at<=clock_timestamp() THEN 'EXPIRED' ELSE 'RELEASED' END,finished_at=clock_timestamp()
      WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=c.id RETURNING * INTO c;
     result:=jsonb_build_object('id',c.id,'status',c.status);
   ELSIF p_action IN ('checkout','checkout-mixed') THEN
     IF c.expires_at<=clock_timestamp() OR EXISTS(SELECT 1 FROM retail.cart_lot cl JOIN retail.stock_lot l ON l.tenant_id=cl.tenant_id AND l.store_id=cl.store_id AND l.id=cl.lot_id WHERE cl.tenant_id=a.tenant_id AND cl.store_id=a.store_id AND cl.cart_id=c.id AND l.expires_on<(clock_timestamp() AT TIME ZONE 'America/Bogota')::date) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CART_EXPIRED'; END IF;
     priced_lines:=c.request_lines;
     IF p_input ? 'discounts' THEN
       discounts:=p_input->'discounts';
       IF jsonb_typeof(discounts) IS DISTINCT FROM 'array' OR jsonb_array_length(discounts) NOT BETWEEN 1 AND 50 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CART_DISCOUNTS'; END IF;
       IF EXISTS(SELECT 1 FROM jsonb_array_elements(discounts) d WHERE jsonb_typeof(d)<>'object' OR NOT (d ?& ARRAY['product_id','discount_minor']) OR (d-ARRAY['product_id','discount_minor'])<>'{}'::jsonb OR jsonb_typeof(d->'product_id') IS DISTINCT FROM 'string' OR jsonb_typeof(d->'discount_minor') IS DISTINCT FROM 'string' OR (d->>'discount_minor') !~ '^[1-9][0-9]{0,18}$' OR NOT EXISTS(SELECT 1 FROM jsonb_array_elements(c.request_lines) x WHERE x->>'product_id'=d->>'product_id')) OR (SELECT count(DISTINCT d->>'product_id') FROM jsonb_array_elements(discounts) d)<>jsonb_array_length(discounts) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CART_DISCOUNTS'; END IF;
       SELECT jsonb_agg(x.line||CASE WHEN d.value IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('discount_minor',d.value->>'discount_minor') END ORDER BY x.ord) INTO priced_lines
       FROM jsonb_array_elements(c.request_lines) WITH ORDINALITY x(line,ord)
       LEFT JOIN jsonb_array_elements(discounts) d(value) ON d.value->>'product_id'=x.line->>'product_id';
       IF EXISTS(SELECT 1 FROM retail.sale WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
     END IF;
     -- Release and sale run inside the same transaction under balance locks.
     -- Recheck prices and allocate free FEFO lots through the existing checkout.
     PERFORM retail.release_cart_stock(a.tenant_id,a.store_id,c.id,a.staff_id);
     IF p_action='checkout-mixed' THEN
       IF jsonb_typeof(p_input->'paymentIds') IS DISTINCT FROM 'array' OR jsonb_array_length(p_input->'paymentIds') NOT BETWEEN 1 AND 10 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PAYMENT_SELECTION'; END IF;
       IF EXISTS(SELECT 1 FROM retail.sale WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
       sale:=retail.checkout_tenders_controlled(a.tenant_id,a.store_id,sh.id,a.staff_id,p_request,priced_lines,(p_input->>'receivedMinor')::bigint,p_input->'paymentIds',true,p_input->>'promotionQuote');
     ELSE
       sale:=retail.checkout_tenders_controlled(a.tenant_id,a.store_id,sh.id,a.staff_id,p_request,priced_lines,(p_input->>'receivedMinor')::bigint,'[]'::jsonb,true,p_input->>'promotionQuote');
     END IF;
     UPDATE retail.suspended_cart SET status='SOLD',finished_at=clock_timestamp(),sale_id=sale.id WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=c.id;
     result:=jsonb_build_object('id',c.id,'status','SOLD','saleId',sale.id,'totalMinor',sale.total_minor::text,'changeMinor',sale.change_minor::text);
     IF p_action='checkout-mixed' THEN result:=result||jsonb_build_object('cashMinor',(sale.total_minor-sale.noncash_minor)::text,'noncashMinor',sale.noncash_minor::text); END IF;
   ELSE RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CART'; END IF;
 END IF;
 INSERT INTO retail.cart_command VALUES(a.tenant_id,a.store_id,p_request,a.staff_id,p_action,p_input,result,clock_timestamp());
 RETURN result;
END $$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
