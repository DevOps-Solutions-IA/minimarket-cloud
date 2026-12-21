BEGIN;
-- Additive exact-quote exception journal and register-scoped credential generations.
CREATE TABLE retail.offline_quote_exception (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,request_id uuid NOT NULL,
 payload text NOT NULL,payload_hash text NOT NULL CHECK(payload_hash ~ '^[a-f0-9]{64}$'),
 total_minor bigint NOT NULL,received_minor bigint NOT NULL,change_minor bigint NOT NULL,
 reason text NOT NULL,created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,request_id) REFERENCES retail.offline_sale_lease(tenant_id,store_id,request_id),
 CHECK(total_minor>=0 AND received_minor>=total_minor AND change_minor=received_minor-total_minor)
);
CREATE TABLE retail.offline_quote_review (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,request_id uuid NOT NULL,actor_id uuid NOT NULL,
 action text NOT NULL CHECK(action IN ('APPROVE_LATE','NO_PHYSICAL_SALE')),
 reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,request_id,action),
 FOREIGN KEY(tenant_id,store_id,request_id) REFERENCES retail.offline_quote_exception(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE TABLE retail.offline_terminal_credential (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,terminal_id uuid NOT NULL,
 credential_hash text NOT NULL UNIQUE CHECK(credential_hash ~ '^[a-f0-9]{64}$'),
 actor_id uuid NOT NULL,reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,terminal_id) REFERENCES retail.register(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE INDEX offline_terminal_register ON retail.offline_terminal_credential(tenant_id,store_id,terminal_id);
CREATE TABLE retail.offline_terminal_revocation (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,credential_id uuid NOT NULL,actor_id uuid NOT NULL,
 reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,credential_id),
 FOREIGN KEY(tenant_id,store_id,credential_id) REFERENCES retail.offline_terminal_credential(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE TABLE retail.offline_terminal_quote_binding (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,request_id uuid NOT NULL,credential_id uuid NOT NULL,
 PRIMARY KEY(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,request_id) REFERENCES retail.offline_sale_lease(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,credential_id) REFERENCES retail.offline_terminal_credential(tenant_id,store_id,id)
);
CREATE TABLE retail.offline_terminal_budget_binding (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,budget_id uuid NOT NULL,credential_id uuid NOT NULL,
 PRIMARY KEY(tenant_id,store_id,budget_id),
 FOREIGN KEY(tenant_id,store_id,budget_id) REFERENCES retail.offline_budget(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,credential_id) REFERENCES retail.offline_terminal_credential(tenant_id,store_id,id)
);
CREATE TABLE retail.offline_terminal_recovery (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,kind text NOT NULL CHECK(kind IN ('QUOTE','BUDGET')),
 request_id uuid NOT NULL,credential_id uuid NOT NULL,payload_hash text NOT NULL CHECK(payload_hash ~ '^[a-f0-9]{64}$'),
 actor_id uuid NOT NULL,reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,kind,request_id,credential_id),
 FOREIGN KEY(tenant_id,store_id,credential_id) REFERENCES retail.offline_terminal_credential(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
DO $$ DECLARE t text; BEGIN
 FOREACH t IN ARRAY ARRAY['offline_quote_exception','offline_quote_review','offline_terminal_credential','offline_terminal_revocation','offline_terminal_quote_binding','offline_terminal_budget_binding','offline_terminal_recovery'] LOOP
  EXECUTE format('CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.%I FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
  EXECUTE format('CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.%I FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 END LOOP;
END $$;
CREATE FUNCTION retail.reconcile_offline_quote(p_hash text,p_payload text,p_digest text,p_total bigint,p_received bigint,p_change bigint,p_force_review text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;q jsonb;l retail.offline_sale_lease;r retail.offline_sale_resolution;sh retail.cash_shift;c retail.suspended_cart;sale retail.sale;lines jsonb;req uuid;e retail.offline_quote_exception;approved boolean;failure text;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_payload IS NULL OR octet_length(p_payload)>24000 OR p_digest IS NULL OR p_digest<>encode(sha256(convert_to(p_payload,'UTF8')),'hex') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 q:=p_payload::jsonb;
 IF jsonb_typeof(q) IS DISTINCT FROM 'object' OR NOT (q ?& ARRAY['tenantId','storeId','terminalId','shiftId','cashierId','requestId','tenderMethod','receivedMinor','lines']) OR (q-ARRAY['tenantId','storeId','terminalId','shiftId','cashierId','requestId','tenderMethod','receivedMinor','lines'])<>'{}'::jsonb OR q->>'tenderMethod' IS DISTINCT FROM 'CASH' OR q->>'receivedMinor' IS DISTINCT FROM p_received::text OR p_total IS NULL OR p_received IS NULL OR p_change IS NULL OR p_total<0 OR p_received<p_total OR p_change<>p_received-p_total THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 IF ROW(q->>'tenantId',q->>'storeId',q->>'cashierId') IS DISTINCT FROM ROW(a.tenant_id::text,a.store_id::text,a.staff_id::text) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 req:=(q->>'requestId')::uuid;
 IF req IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||req,0));
 SELECT * INTO l FROM retail.offline_sale_lease WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req;
 IF NOT FOUND OR ROW(l.cashier_id::text,l.shift_id::text,l.terminal_id::text) IS DISTINCT FROM ROW(q->>'cashierId',q->>'shiftId',q->>'terminalId') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 SELECT * INTO STRICT sh FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=l.shift_id FOR UPDATE;
 SELECT * INTO STRICT c FROM retail.suspended_cart WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=req FOR UPDATE;
 IF jsonb_typeof(q->'lines') IS DISTINCT FROM 'array' OR jsonb_array_length(q->'lines') NOT BETWEEN 1 AND 50 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(q->'lines') x WHERE jsonb_typeof(x)<>'object' OR NOT (x ?& ARRAY['productId','quantity','priceVersion']) OR (x-ARRAY['productId','quantity','priceVersion'])<>'{}'::jsonb OR jsonb_typeof(x->'quantity') IS DISTINCT FROM 'string' OR jsonb_typeof(x->'priceVersion') IS DISTINCT FROM 'string') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 SELECT jsonb_agg(jsonb_build_object('product_id',x->>'productId','quantity',x->>'quantity','price_version',x->>'priceVersion') ORDER BY x->>'productId') INTO lines FROM jsonb_array_elements(q->'lines') x;
 IF lines IS DISTINCT FROM (SELECT jsonb_agg(x ORDER BY x->>'product_id') FROM jsonb_array_elements(c.request_lines) x) OR p_total::text<>l.quote->>'totalMinor' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 SELECT * INTO e FROM retail.offline_quote_exception WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req;
 IF FOUND AND ROW(e.payload,e.payload_hash,e.total_minor,e.received_minor,e.change_minor) IS DISTINCT FROM ROW(p_payload,p_digest,p_total,p_received,p_change) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 SELECT * INTO r FROM retail.offline_sale_resolution WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req;
 IF FOUND THEN
   IF r.action='ABANDONED' AND e.request_id IS NOT NULL AND EXISTS(SELECT 1 FROM retail.offline_quote_review WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req AND action='NO_PHYSICAL_SALE') THEN
    RETURN jsonb_build_object('outcome','NO_PHYSICAL_SALE','tenantId',a.tenant_id,'storeId',a.store_id,'terminalId',l.terminal_id,'requestId',req,'payloadHash',p_digest);
   END IF;
   IF r.action<>'COMMIT' OR r.payload_hash<>p_digest OR r.received_minor<>p_received THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
   SELECT * INTO STRICT sale FROM retail.sale WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req;
 ELSE
   IF sh.closed_at IS NOT NULL OR c.status<>'HELD' THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
   approved:=EXISTS(SELECT 1 FROM retail.offline_quote_review WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req AND action='APPROVE_LATE');
   IF p_force_review IS NOT NULL THEN failure:=p_force_review;
   ELSIF e.request_id IS NOT NULL AND NOT approved THEN failure:=e.reason;
   ELSIF l.expires_at<=clock_timestamp() AND NOT approved THEN failure:='QUOTE_EXPIRED';
   ELSIF EXISTS(SELECT 1 FROM retail.cart_lot cl JOIN retail.stock_lot sl ON sl.tenant_id=cl.tenant_id AND sl.store_id=cl.store_id AND sl.id=cl.lot_id WHERE cl.tenant_id=a.tenant_id AND cl.store_id=a.store_id AND cl.cart_id=req AND sl.expires_on<(clock_timestamp() AT TIME ZONE 'America/Bogota')::date) THEN failure:='QUOTE_LOT_EXPIRED';
   ELSE
    BEGIN
     INSERT INTO retail.offline_sale_resolution(tenant_id,store_id,request_id,actor_id,action,payload_hash,received_minor,reason) VALUES(a.tenant_id,a.store_id,req,a.staff_id,'COMMIT',p_digest,p_received,CASE WHEN approved THEN 'REVIEWED_TERMINAL_RECONCILIATION' ELSE 'AUTHENTICATED_TERMINAL_RECONCILIATION' END);
     PERFORM retail.release_cart_stock(a.tenant_id,a.store_id,req,a.staff_id);
     sale:=retail.checkout_cash(a.tenant_id,a.store_id,l.shift_id,a.staff_id,req,c.request_lines,p_received);
     IF ROW(sale.total_minor,sale.cash_received_minor,sale.change_minor) IS DISTINCT FROM ROW(p_total,p_received,p_change) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
     UPDATE retail.suspended_cart SET status='SOLD',finished_at=clock_timestamp(),sale_id=sale.id WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=req;
    EXCEPTION WHEN SQLSTATE '22023' OR SQLSTATE '23514' OR SQLSTATE '55000' THEN
     GET STACKED DIAGNOSTICS failure=MESSAGE_TEXT;
     IF failure NOT IN ('STALE_PRICE','PRICE_UNAVAILABLE','INSUFFICIENT_CASH','INSUFFICIENT_AVAILABLE_STOCK','INSUFFICIENT_UNEXPIRED_STOCK','INVALID_OFFLINE_INTENT','PAYMENT_SELECTION_INCOMPLETE') THEN RAISE; END IF;
    END;
   END IF;
   IF failure IS NOT NULL THEN
    INSERT INTO retail.offline_quote_exception(tenant_id,store_id,request_id,payload,payload_hash,total_minor,received_minor,change_minor,reason) VALUES(a.tenant_id,a.store_id,req,p_payload,p_digest,p_total,p_received,p_change,failure) ON CONFLICT DO NOTHING;
    RETURN jsonb_build_object('outcome','PENDING_REVIEW','tenantId',a.tenant_id,'storeId',a.store_id,'terminalId',l.terminal_id,'requestId',req,'payloadHash',p_digest,'reason',failure);
   END IF;
 END IF;
 IF ROW(sale.total_minor,sale.cash_received_minor,sale.change_minor) IS DISTINCT FROM ROW(p_total,p_received,p_change) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 RETURN jsonb_build_object('outcome','ACKNOWLEDGED','tenantId',a.tenant_id,'storeId',a.store_id,'terminalId',l.terminal_id,'requestId',req,'payloadHash',p_digest,'saleId',sale.id,'totalMinor',sale.total_minor::text,'receivedMinor',sale.cash_received_minor::text,'changeMinor',sale.change_minor::text);
END $$;

CREATE OR REPLACE FUNCTION retail.api_offline_abandon(p_hash text,p_request uuid,p_reason text,p_verified boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;l retail.offline_sale_lease;r retail.offline_sale_resolution;c retail.suspended_cart;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_request IS NULL OR p_reason IS NULL OR p_verified IS DISTINCT FROM true OR length(btrim(p_reason)) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 SELECT * INTO l FROM retail.offline_sale_lease WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 IF NOT FOUND OR l.expires_at>clock_timestamp() THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
 IF EXISTS(SELECT 1 FROM retail.offline_quote_exception e WHERE e.tenant_id=a.tenant_id AND e.store_id=a.store_id AND e.request_id=p_request)
 AND NOT EXISTS(SELECT 1 FROM retail.offline_quote_review v WHERE v.tenant_id=a.tenant_id AND v.store_id=a.store_id AND v.request_id=p_request AND v.action='NO_PHYSICAL_SALE' AND v.actor_id=a.staff_id AND v.reason=p_reason) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
 SELECT * INTO r FROM retail.offline_sale_resolution WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 IF FOUND THEN
  IF r.action<>'ABANDONED' OR r.actor_id<>a.staff_id OR r.reason<>p_reason THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
 ELSE
  PERFORM 1 FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=l.shift_id FOR UPDATE;
  SELECT * INTO STRICT c FROM retail.suspended_cart WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_request FOR UPDATE;
  IF c.status<>'HELD' THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
  INSERT INTO retail.offline_sale_resolution(tenant_id,store_id,request_id,actor_id,action,reason) VALUES(a.tenant_id,a.store_id,p_request,a.staff_id,'ABANDONED',p_reason);
  PERFORM retail.release_cart_stock(a.tenant_id,a.store_id,p_request,a.staff_id);
  UPDATE retail.suspended_cart SET status='EXPIRED',finished_at=clock_timestamp() WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_request;
 END IF;
 RETURN jsonb_build_object('requestId',p_request,'status','ABANDONED');
END $$;
CREATE FUNCTION retail.reconcile_offline_budget(p_hash text,p_budget uuid,p_payload text,p_digest text,p_total bigint,p_received bigint,p_change bigint,p_force_review text)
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
     PERFORM retail.api_cart_command(p_hash,next_cart,'hold',jsonb_build_object('shiftId',b.shift_id,'ttlSeconds',30,'lines',rem));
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
CREATE FUNCTION retail.api_offline_quote_review(p_hash text,p_request uuid,p_action text,p_reason text,p_verified boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;l retail.offline_sale_lease;v retail.offline_quote_review;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_request IS NULL OR p_action IS NULL OR p_action NOT IN ('APPROVE_LATE','NO_PHYSICAL_SALE') OR p_verified IS DISTINCT FROM true OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 SELECT * INTO l FROM retail.offline_sale_lease WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 IF NOT FOUND OR l.cashier_id=a.staff_id THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 PERFORM 1 FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=l.shift_id FOR UPDATE;
 SELECT * INTO v FROM retail.offline_quote_review WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request AND action=p_action;
 IF FOUND THEN
  IF ROW(v.actor_id,v.reason) IS DISTINCT FROM ROW(a.staff_id,p_reason) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 ELSE
  IF NOT EXISTS(SELECT 1 FROM retail.offline_quote_exception WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request) OR EXISTS(SELECT 1 FROM retail.offline_sale_resolution WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
  INSERT INTO retail.offline_quote_review(tenant_id,store_id,request_id,actor_id,action,reason) VALUES(a.tenant_id,a.store_id,p_request,a.staff_id,p_action,p_reason);
  IF p_action='NO_PHYSICAL_SALE' THEN PERFORM retail.api_offline_abandon(p_hash,p_request,p_reason,true); END IF;
 END IF;
 RETURN jsonb_build_object('requestId',p_request,'status',p_action);
END $$;
CREATE FUNCTION retail.api_offline_quote_status(p_hash text,p_request uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;l retail.offline_sale_lease;e retail.offline_quote_exception;r retail.offline_sale_resolution;v text;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 SELECT * INTO l FROM retail.offline_sale_lease WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 IF NOT FOUND OR (a.role<>'ADMIN' AND l.cashier_id<>a.staff_id) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 SELECT * INTO e FROM retail.offline_quote_exception WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 SELECT * INTO r FROM retail.offline_sale_resolution WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 SELECT action INTO v FROM retail.offline_quote_review WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request ORDER BY created_at DESC,action LIMIT 1;
 RETURN jsonb_build_object('requestId',p_request,'state',coalesce(r.action,CASE WHEN e.request_id IS NOT NULL THEN 'PENDING_REVIEW' WHEN l.expires_at<=clock_timestamp() THEN 'EXPIRED' ELSE 'HELD' END),'payloadHash',e.payload_hash,'exceptionReason',e.reason,'review',v);
END $$;

-- Register-level advisory lock serializes admission, revocation, reserve and synchronization.
CREATE FUNCTION retail.lock_offline_terminal(p_tenant uuid,p_store uuid,p_terminal uuid) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
BEGIN
 IF p_terminal IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('offline-terminal:'||p_tenant||':'||p_store||':'||p_terminal,0));
END $$;
CREATE FUNCTION retail.offline_credential_active(p_tenant uuid,p_store uuid,p_credential uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,retail,pg_temp AS $$
 SELECT EXISTS(SELECT 1 FROM retail.offline_terminal_credential c JOIN retail.register g ON g.tenant_id=c.tenant_id AND g.store_id=c.store_id AND g.id=c.terminal_id WHERE c.tenant_id=p_tenant AND c.store_id=p_store AND c.id=p_credential AND g.active AND NOT EXISTS(SELECT 1 FROM retail.offline_terminal_revocation r WHERE r.tenant_id=c.tenant_id AND r.store_id=c.store_id AND r.credential_id=c.id))
$$;
CREATE FUNCTION retail.offline_terminal_proof(p_tenant uuid,p_store uuid,p_terminal uuid,p_proof text,p_active boolean) RETURNS uuid
LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE v uuid;
BEGIN
 PERFORM retail.lock_offline_terminal(p_tenant,p_store,p_terminal);
 IF p_proof IS NULL OR p_proof !~ '^[a-f0-9]{64}$' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 SELECT id INTO v FROM retail.offline_terminal_credential WHERE tenant_id=p_tenant AND store_id=p_store AND terminal_id=p_terminal AND credential_hash=p_proof;
 IF NOT FOUND OR (p_active AND NOT retail.offline_credential_active(p_tenant,p_store,v)) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 RETURN v;
END $$;
CREATE FUNCTION retail.api_offline_terminal_enroll(p_hash text,p_id uuid,p_terminal uuid,p_credential_hash text,p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;v retail.offline_terminal_credential;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_id IS NULL OR p_terminal IS NULL OR p_credential_hash IS NULL OR p_credential_hash !~ '^[a-f0-9]{64}$' OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 PERFORM retail.lock_offline_terminal(a.tenant_id,a.store_id,p_terminal);
 IF NOT EXISTS(SELECT 1 FROM retail.register WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_terminal AND active) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 SELECT * INTO v FROM retail.offline_terminal_credential WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_id;
 IF FOUND THEN
  IF ROW(v.terminal_id,v.credential_hash,v.actor_id,v.reason) IS DISTINCT FROM ROW(p_terminal,p_credential_hash,a.staff_id,p_reason) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 ELSE
  IF EXISTS(SELECT 1 FROM retail.offline_terminal_credential c WHERE c.tenant_id=a.tenant_id AND c.store_id=a.store_id AND c.terminal_id=p_terminal AND retail.offline_credential_active(c.tenant_id,c.store_id,c.id)) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
  INSERT INTO retail.offline_terminal_credential(tenant_id,store_id,id,terminal_id,credential_hash,actor_id,reason) VALUES(a.tenant_id,a.store_id,p_id,p_terminal,p_credential_hash,a.staff_id,p_reason);
 END IF;
 RETURN jsonb_build_object('enrollmentId',p_id,'terminalId',p_terminal,'status',CASE WHEN retail.offline_credential_active(a.tenant_id,a.store_id,p_id) THEN 'ACTIVE' ELSE 'REVOKED' END);
END $$;
CREATE FUNCTION retail.api_offline_terminal_revoke(p_hash text,p_id uuid,p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;c retail.offline_terminal_credential;v retail.offline_terminal_revocation;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_id IS NULL OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 SELECT * INTO c FROM retail.offline_terminal_credential WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_id;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 PERFORM retail.lock_offline_terminal(a.tenant_id,a.store_id,c.terminal_id);
 SELECT * INTO v FROM retail.offline_terminal_revocation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND credential_id=p_id;
 IF FOUND THEN
  IF ROW(v.actor_id,v.reason) IS DISTINCT FROM ROW(a.staff_id,p_reason) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 ELSE
  INSERT INTO retail.offline_terminal_revocation(tenant_id,store_id,credential_id,actor_id,reason) VALUES(a.tenant_id,a.store_id,p_id,a.staff_id,p_reason);
 END IF;
 RETURN jsonb_build_object('enrollmentId',p_id,'terminalId',c.terminal_id,'status','REVOKED');
END $$;
CREATE FUNCTION retail.api_offline_terminal_status(p_hash text,p_terminal uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;v uuid;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 PERFORM retail.lock_offline_terminal(a.tenant_id,a.store_id,p_terminal);
 IF NOT EXISTS(SELECT 1 FROM retail.register WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_terminal) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 SELECT id INTO v FROM retail.offline_terminal_credential c WHERE c.tenant_id=a.tenant_id AND c.store_id=a.store_id AND c.terminal_id=p_terminal AND retail.offline_credential_active(c.tenant_id,c.store_id,c.id);
 RETURN jsonb_build_object('terminalId',p_terminal,'activeEnrollmentId',v);
END $$;
-- Only these authenticated wrappers receive runtime grants for new reservations.
CREATE FUNCTION retail.api_offline_reserve_trusted(p_hash text,p_request uuid,p_shift uuid,p_terminal uuid,p_lines jsonb,p_ttl integer,p_proof text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;v uuid;prior uuid;result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 v:=retail.offline_terminal_proof(a.tenant_id,a.store_id,p_terminal,p_proof,true);
 IF EXISTS(SELECT 1 FROM retail.offline_sale_lease WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request) THEN
  SELECT credential_id INTO prior FROM retail.offline_terminal_quote_binding WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
  IF prior IS DISTINCT FROM v THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 END IF;
 result:=retail.api_offline_reserve(p_hash,p_request,p_shift,p_terminal,p_lines,p_ttl);
 INSERT INTO retail.offline_terminal_quote_binding VALUES(a.tenant_id,a.store_id,p_request,v) ON CONFLICT DO NOTHING;
 RETURN result;
END $$;
CREATE FUNCTION retail.api_offline_reserve_batch_trusted(p_hash text,p_batch uuid,p_shift uuid,p_terminal uuid,p_intents jsonb,p_ttl integer,p_proof text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;v uuid;result jsonb;q jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 v:=retail.offline_terminal_proof(a.tenant_id,a.store_id,p_terminal,p_proof,true);
 IF jsonb_typeof(p_intents) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(p_intents) i JOIN retail.offline_sale_lease l ON l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND l.request_id=(i->>'requestId')::uuid LEFT JOIN retail.offline_terminal_quote_binding b ON b.tenant_id=l.tenant_id AND b.store_id=l.store_id AND b.request_id=l.request_id WHERE b.credential_id IS DISTINCT FROM v) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 result:=retail.api_offline_reserve_batch(p_hash,p_batch,p_shift,p_terminal,p_intents,p_ttl);
 FOR q IN SELECT value FROM jsonb_array_elements(result->'quotes') LOOP
  INSERT INTO retail.offline_terminal_quote_binding VALUES(a.tenant_id,a.store_id,(q->>'requestId')::uuid,v) ON CONFLICT DO NOTHING;
 END LOOP;
 RETURN result;
END $$;
CREATE FUNCTION retail.api_offline_budget_reserve_trusted(p_hash text,p_budget uuid,p_shift uuid,p_terminal uuid,p_lines jsonb,p_ttl integer,p_proof text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;v uuid;prior uuid;result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 v:=retail.offline_terminal_proof(a.tenant_id,a.store_id,p_terminal,p_proof,true);
 IF EXISTS(SELECT 1 FROM retail.offline_budget WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_budget) THEN
  SELECT credential_id INTO prior FROM retail.offline_terminal_budget_binding WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND budget_id=p_budget;
  IF prior IS DISTINCT FROM v THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 END IF;
 result:=retail.api_offline_budget_reserve(p_hash,p_budget,p_shift,p_terminal,p_lines,p_ttl);
 INSERT INTO retail.offline_terminal_budget_binding VALUES(a.tenant_id,a.store_id,p_budget,v) ON CONFLICT DO NOTHING;
 RETURN result;
END $$;
-- A revoked proof can only preserve evidence. Replacement requires independent
-- authorization bound to kind, request, digest and exact new credential.
CREATE FUNCTION retail.offline_sync_review_reason(p_tenant uuid,p_store uuid,p_terminal uuid,p_kind text,p_request uuid,p_digest text,p_original uuid,p_proof text)
RETURNS text LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE v uuid;
BEGIN
 PERFORM retail.lock_offline_terminal(p_tenant,p_store,p_terminal);
 -- Only historical reservations without a credential binding retain their prior
 -- authenticated-cashier reconciliation contract. New issuance is always bound.
 IF p_original IS NULL THEN RETURN NULL; END IF;
 v:=retail.offline_terminal_proof(p_tenant,p_store,p_terminal,p_proof,false);
 IF NOT retail.offline_credential_active(p_tenant,p_store,v) THEN IF v<>p_original THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF; RETURN 'TERMINAL_REVOKED'; END IF;
 IF v=p_original THEN RETURN NULL; END IF;
 IF retail.offline_credential_active(p_tenant,p_store,p_original) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF EXISTS(SELECT 1 FROM retail.offline_terminal_recovery WHERE tenant_id=p_tenant AND store_id=p_store AND kind=p_kind AND request_id=p_request AND credential_id=v AND payload_hash=p_digest) THEN RETURN NULL; END IF;
 RETURN 'TERMINAL_REPLACED';
END $$;
CREATE FUNCTION retail.api_offline_reconcile_trusted(p_hash text,p_payload text,p_digest text,p_total bigint,p_received bigint,p_change bigint,p_proof text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;q jsonb;l retail.offline_sale_lease;v uuid;reason text;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_payload IS NULL OR octet_length(p_payload)>24000 OR p_digest IS NULL OR p_digest<>encode(sha256(convert_to(p_payload,'UTF8')),'hex') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 q:=p_payload::jsonb;
 SELECT * INTO l FROM retail.offline_sale_lease WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=(q->>'requestId')::uuid;
 IF NOT FOUND OR l.cashier_id<>a.staff_id THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 PERFORM retail.lock_offline_terminal(a.tenant_id,a.store_id,l.terminal_id);
 SELECT credential_id INTO v FROM retail.offline_terminal_quote_binding WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=l.request_id;
 reason:=retail.offline_sync_review_reason(a.tenant_id,a.store_id,l.terminal_id,'QUOTE',l.request_id,p_digest,v,p_proof);
 RETURN retail.reconcile_offline_quote(p_hash,p_payload,p_digest,p_total,p_received,p_change,reason);
END $$;
CREATE FUNCTION retail.api_offline_budget_reconcile_trusted(p_hash text,p_budget uuid,p_payload text,p_digest text,p_total bigint,p_received bigint,p_change bigint,p_proof text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;b retail.offline_budget;v uuid;req uuid;reason text;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_payload IS NULL OR octet_length(p_payload)>24000 OR p_digest IS NULL OR p_digest<>encode(sha256(convert_to(p_payload,'UTF8')),'hex') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 req:=((p_payload::jsonb)->>'requestId')::uuid;
 SELECT * INTO b FROM retail.offline_budget WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_budget;
 IF NOT FOUND OR b.cashier_id<>a.staff_id THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 PERFORM retail.lock_offline_terminal(a.tenant_id,a.store_id,b.terminal_id);
 SELECT credential_id INTO v FROM retail.offline_terminal_budget_binding WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND budget_id=b.id;
 reason:=retail.offline_sync_review_reason(a.tenant_id,a.store_id,b.terminal_id,'BUDGET',req,p_digest,v,p_proof);
 RETURN retail.reconcile_offline_budget(p_hash,p_budget,p_payload,p_digest,p_total,p_received,p_change,reason);
END $$;
CREATE FUNCTION retail.api_offline_terminal_recover(p_hash text,p_kind text,p_request uuid,p_credential uuid,p_digest text,p_reason text,p_verified boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;c retail.offline_terminal_credential;v retail.offline_terminal_recovery;original uuid;cashier uuid;terminal uuid;digest text;resolved boolean;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_kind IS NULL OR p_kind NOT IN ('QUOTE','BUDGET') OR p_request IS NULL OR p_credential IS NULL OR p_digest IS NULL OR p_digest !~ '^[a-f0-9]{64}$' OR p_verified IS DISTINCT FROM true OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 SELECT * INTO c FROM retail.offline_terminal_credential WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_credential;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 PERFORM retail.lock_offline_terminal(a.tenant_id,a.store_id,c.terminal_id);
 PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 SELECT * INTO v FROM retail.offline_terminal_recovery WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND kind=p_kind AND request_id=p_request AND credential_id=p_credential;
 IF FOUND THEN
  IF ROW(v.actor_id,v.reason,v.payload_hash) IS DISTINCT FROM ROW(a.staff_id,p_reason,p_digest) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 ELSE
  IF p_kind='QUOTE' THEN
   SELECT b.credential_id,l.cashier_id,l.terminal_id,e.payload_hash,EXISTS(SELECT 1 FROM retail.offline_sale_resolution r WHERE r.tenant_id=l.tenant_id AND r.store_id=l.store_id AND r.request_id=l.request_id)
   INTO original,cashier,terminal,digest,resolved
   FROM retail.offline_sale_lease l JOIN retail.offline_terminal_quote_binding b USING(tenant_id,store_id,request_id) JOIN retail.offline_quote_exception e USING(tenant_id,store_id,request_id)
   WHERE l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND l.request_id=p_request;
  ELSE
   SELECT t.credential_id,b.cashier_id,b.terminal_id,i.payload_hash,EXISTS(SELECT 1 FROM retail.offline_budget_resolution r WHERE r.tenant_id=i.tenant_id AND r.store_id=i.store_id AND r.request_id=i.request_id)
   INTO original,cashier,terminal,digest,resolved
   FROM retail.offline_budget_intent i JOIN retail.offline_budget_exception e USING(tenant_id,store_id,request_id) JOIN retail.offline_budget b ON b.tenant_id=i.tenant_id AND b.store_id=i.store_id AND b.id=i.budget_id
   JOIN retail.offline_terminal_budget_binding t ON t.tenant_id=b.tenant_id AND t.store_id=b.store_id AND t.budget_id=b.id
   WHERE i.tenant_id=a.tenant_id AND i.store_id=a.store_id AND i.request_id=p_request;
  END IF;
  IF NOT FOUND OR original=p_credential OR terminal<>c.terminal_id OR cashier=a.staff_id OR digest<>p_digest OR resolved OR NOT retail.offline_credential_active(a.tenant_id,a.store_id,p_credential) OR NOT EXISTS(SELECT 1 FROM retail.offline_terminal_revocation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND credential_id=original) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
  -- Preserve earlier reviews; recovery is separately attributed and exact-digest bound.
  IF p_kind='QUOTE' AND NOT EXISTS(SELECT 1 FROM retail.offline_quote_review WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request AND action='APPROVE_LATE') THEN
   PERFORM retail.api_offline_quote_review(p_hash,p_request,'APPROVE_LATE',p_reason,true);
  ELSIF p_kind='BUDGET' AND NOT EXISTS(SELECT 1 FROM retail.offline_budget_review WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request AND action='APPROVE_LATE') THEN
   PERFORM retail.api_offline_budget_review(p_hash,p_request,'APPROVE_LATE',p_reason,true);
  END IF;
  INSERT INTO retail.offline_terminal_recovery(tenant_id,store_id,kind,request_id,credential_id,payload_hash,actor_id,reason) VALUES(a.tenant_id,a.store_id,p_kind,p_request,p_credential,p_digest,a.staff_id,p_reason);
 END IF;
 RETURN jsonb_build_object('requestId',p_request,'enrollmentId',p_credential,'status','AUTHORIZED');
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
-- Revoke the former unbound runtime entry points on an installed database.
DO $$ BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='retail_api_runtime') THEN
  REVOKE EXECUTE ON FUNCTION retail.api_offline_reserve(text,uuid,uuid,uuid,jsonb,integer),retail.api_offline_reserve_batch(text,uuid,uuid,uuid,jsonb,integer),retail.api_offline_budget_reserve(text,uuid,uuid,uuid,jsonb,integer),retail.api_offline_reconcile(text,text,text,bigint,bigint,bigint),retail.api_offline_budget_reconcile(text,uuid,text,text,bigint,bigint,bigint) FROM retail_api_runtime;
 END IF;
END $$;
COMMIT;
