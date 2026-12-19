BEGIN;
-- A flexible grant reserves centrally tracked stock, not a forecast or a sale.
CREATE TABLE retail.offline_budget (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,shift_id uuid NOT NULL,terminal_id uuid NOT NULL,cashier_id uuid NOT NULL,
 issued_at timestamptz NOT NULL,expires_at timestamptz NOT NULL,grant_snapshot jsonb NOT NULL,
 PRIMARY KEY(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,shift_id) REFERENCES retail.cash_shift(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,terminal_id) REFERENCES retail.register(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,cashier_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
 CHECK(expires_at>issued_at)
);
CREATE TABLE retail.offline_budget_generation (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,budget_id uuid NOT NULL,version integer NOT NULL CHECK(version>0),
 cart_id uuid,remaining jsonb NOT NULL CHECK(jsonb_typeof(remaining)='array'),created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,budget_id,version),UNIQUE(tenant_id,store_id,cart_id),
 FOREIGN KEY(tenant_id,store_id,budget_id) REFERENCES retail.offline_budget(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,cart_id) REFERENCES retail.suspended_cart(tenant_id,store_id,id),
 CHECK((cart_id IS NULL)=(remaining='[]'::jsonb))
);
CREATE TABLE retail.offline_budget_intent (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,request_id uuid NOT NULL,budget_id uuid NOT NULL,
 payload text NOT NULL,payload_hash text NOT NULL CHECK(payload_hash ~ '^[a-f0-9]{64}$'),
 lines jsonb NOT NULL,total_minor bigint NOT NULL,received_minor bigint NOT NULL,change_minor bigint NOT NULL,
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,budget_id) REFERENCES retail.offline_budget(tenant_id,store_id,id),
 CHECK(total_minor>=0 AND received_minor>=total_minor AND change_minor=received_minor-total_minor)
);
CREATE TABLE retail.offline_budget_exception (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,request_id uuid NOT NULL,reason text NOT NULL,created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,request_id) REFERENCES retail.offline_budget_intent(tenant_id,store_id,request_id)
);
CREATE TABLE retail.offline_budget_review (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,request_id uuid NOT NULL,actor_id uuid NOT NULL,
 action text NOT NULL CHECK(action IN ('APPROVE_LATE','NO_PHYSICAL_SALE')),reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,request_id,action),
 FOREIGN KEY(tenant_id,store_id,request_id) REFERENCES retail.offline_budget_exception(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE TABLE retail.offline_budget_resolution (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,request_id uuid NOT NULL,action text NOT NULL CHECK(action IN ('COMMIT','NO_PHYSICAL_SALE')),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,request_id) REFERENCES retail.offline_budget_intent(tenant_id,store_id,request_id)
);
CREATE TABLE retail.offline_budget_return (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,budget_id uuid NOT NULL,actor_id uuid NOT NULL,reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,budget_id),
 FOREIGN KEY(tenant_id,store_id,budget_id) REFERENCES retail.offline_budget(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
DO $$ DECLARE t text; BEGIN
 FOREACH t IN ARRAY ARRAY['offline_budget','offline_budget_generation','offline_budget_intent','offline_budget_exception','offline_budget_review','offline_budget_resolution','offline_budget_return'] LOOP
  EXECUTE format('CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.%I FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
  EXECUTE format('CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.%I FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 END LOOP;
END $$;
CREATE FUNCTION retail.guard_budget_sale_insert() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
BEGIN
 IF EXISTS(SELECT 1 FROM retail.offline_budget_intent i WHERE i.tenant_id=NEW.tenant_id AND i.store_id=NEW.store_id AND i.request_id=NEW.request_id)
 AND NOT EXISTS(SELECT 1 FROM retail.offline_budget_intent i JOIN retail.offline_budget_resolution r USING(tenant_id,store_id,request_id) JOIN retail.offline_budget b ON b.tenant_id=i.tenant_id AND b.store_id=i.store_id AND b.id=i.budget_id
  WHERE i.tenant_id=NEW.tenant_id AND i.store_id=NEW.store_id AND i.request_id=NEW.request_id AND r.action='COMMIT' AND NEW.shift_id=b.shift_id AND NEW.actor_id=b.cashier_id AND NEW.request_lines=i.lines AND NEW.cash_received_minor=i.received_minor AND NEW.total_minor=i.total_minor AND NEW.noncash_minor=0)
 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_REQUIRED'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER offline_budget_sale_guard BEFORE INSERT ON retail.sale FOR EACH ROW EXECUTE FUNCTION retail.guard_budget_sale_insert();

CREATE FUNCTION retail.api_offline_budget_reserve(p_hash text,p_id uuid,p_shift uuid,p_terminal uuid,p_lines jsonb,p_ttl integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; b retail.offline_budget; sh retail.cash_shift;c retail.suspended_cart;facts jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_id IS NULL OR p_terminal IS NULL OR p_shift IS NULL OR p_ttl IS NULL OR p_ttl NOT BETWEEN 30 AND 1800 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||p_id,0));
 SELECT * INTO sh FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_shift FOR UPDATE;
 IF NOT FOUND OR sh.actor_id<>a.staff_id OR sh.register_id<>p_terminal THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SHIFT_FORBIDDEN'; END IF;
 SELECT * INTO b FROM retail.offline_budget WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_id;
 IF FOUND THEN
  IF ROW(b.shift_id,b.terminal_id,b.cashier_id,b.grant_snapshot->'lines',(b.grant_snapshot->>'ttlSeconds')::integer) IS DISTINCT FROM ROW(p_shift,p_terminal,a.staff_id,p_lines,p_ttl) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  IF b.expires_at<=clock_timestamp() OR EXISTS(SELECT 1 FROM retail.offline_budget_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND budget_id=p_id) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
  RETURN b.grant_snapshot;
 END IF;
 IF sh.closed_at IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_CLOSED'; END IF;
 IF EXISTS(SELECT 1 FROM retail.sale WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_id)
  OR EXISTS(SELECT 1 FROM retail.cart_command WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_id)
  OR EXISTS(SELECT 1 FROM retail.offline_budget_intent WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_id)
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 PERFORM retail.api_cart_command(p_hash,p_id,'hold',jsonb_build_object('shiftId',p_shift,'ttlSeconds',p_ttl,'lines',p_lines));
 SELECT * INTO STRICT c FROM retail.suspended_cart WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_id;
 SELECT jsonb_agg(jsonb_build_object('allocationId',gen_random_uuid(),'productId',cl.product_id,'quantity',cl.quantity::text,'priceVersion',cl.price_version::text,'priceMinor',pp.price_minor::text,'baseUnit',p.base_unit::text) ORDER BY cl.product_id)
 INTO facts FROM retail.cart_line cl JOIN retail.product_price pp USING(tenant_id,store_id,product_id) JOIN retail.product p ON p.tenant_id=cl.tenant_id AND p.id=cl.product_id
 WHERE cl.tenant_id=a.tenant_id AND cl.store_id=a.store_id AND cl.cart_id=p_id AND pp.version=cl.price_version;
 facts:=jsonb_build_object('budgetId',p_id,'tenantId',a.tenant_id,'storeId',a.store_id,'terminalId',p_terminal,'shiftId',p_shift,'cashierId',a.staff_id,'issuedAtMs',floor(extract(epoch FROM c.created_at)*1000)::bigint::text,'expiresAtMs',floor(extract(epoch FROM c.expires_at)*1000)::bigint::text,'ttlSeconds',p_ttl,'allocations',facts,'lines',p_lines);
 INSERT INTO retail.offline_budget VALUES(a.tenant_id,a.store_id,p_id,p_shift,p_terminal,a.staff_id,c.created_at,c.expires_at,facts);
 INSERT INTO retail.offline_budget_generation(tenant_id,store_id,budget_id,version,cart_id,remaining) VALUES(a.tenant_id,a.store_id,p_id,1,p_id,p_lines);
 RETURN facts;
END $$;

CREATE FUNCTION retail.api_offline_budget_reconcile(p_hash text,p_budget uuid,p_payload text,p_digest text,p_total bigint,p_received bigint,p_change bigint)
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
  IF exc IS NOT NULL AND NOT EXISTS(SELECT 1 FROM retail.offline_budget_review WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req AND action='APPROVE_LATE') THEN failure:=exc;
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

CREATE FUNCTION retail.api_offline_budget_review(p_hash text,p_request uuid,p_action text,p_reason text,p_verified boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;b retail.offline_budget;i retail.offline_budget_intent;v retail.offline_budget_review; r retail.offline_budget_resolution;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_request IS NULL OR p_action IS NULL OR p_action NOT IN ('APPROVE_LATE','NO_PHYSICAL_SALE') OR p_verified IS DISTINCT FROM true OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 SELECT * INTO i FROM retail.offline_budget_intent WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 SELECT * INTO STRICT b FROM retail.offline_budget WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=i.budget_id;
 IF b.cashier_id=a.staff_id THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 PERFORM 1 FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=b.shift_id FOR UPDATE;
 SELECT * INTO v FROM retail.offline_budget_review WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request AND action=p_action;
 IF FOUND THEN
  IF ROW(v.actor_id,v.reason) IS DISTINCT FROM ROW(a.staff_id,p_reason) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 ELSE
  IF NOT EXISTS(SELECT 1 FROM retail.offline_budget_exception WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request) OR EXISTS(SELECT 1 FROM retail.offline_budget_resolution WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
  INSERT INTO retail.offline_budget_review(tenant_id,store_id,request_id,actor_id,action,reason) VALUES(a.tenant_id,a.store_id,p_request,a.staff_id,p_action,p_reason);
  IF p_action='NO_PHYSICAL_SALE' THEN INSERT INTO retail.offline_budget_resolution(tenant_id,store_id,request_id,action) VALUES(a.tenant_id,a.store_id,p_request,p_action); END IF;
 END IF;
 RETURN jsonb_build_object('requestId',p_request,'status',p_action);
END $$;

CREATE FUNCTION retail.api_offline_budget_return(p_hash text,p_budget uuid,p_reason text,p_verified boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;b retail.offline_budget;g retail.offline_budget_generation;v retail.offline_budget_return;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_verified IS DISTINCT FROM true OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 SELECT * INTO b FROM retail.offline_budget WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_budget;
 IF NOT FOUND OR b.cashier_id=a.staff_id THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 PERFORM 1 FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=b.shift_id FOR UPDATE;
 SELECT * INTO v FROM retail.offline_budget_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND budget_id=p_budget;
 IF FOUND THEN
  IF ROW(v.actor_id,v.reason) IS DISTINCT FROM ROW(a.staff_id,p_reason) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 ELSE
  IF EXISTS(SELECT 1 FROM retail.offline_budget_intent i WHERE i.tenant_id=a.tenant_id AND i.store_id=a.store_id AND i.budget_id=p_budget AND NOT EXISTS(SELECT 1 FROM retail.offline_budget_resolution r WHERE r.tenant_id=i.tenant_id AND r.store_id=i.store_id AND r.request_id=i.request_id)) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
  SELECT * INTO STRICT g FROM retail.offline_budget_generation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND budget_id=p_budget ORDER BY version DESC LIMIT 1;
  IF g.cart_id IS NOT NULL AND b.expires_at>clock_timestamp() THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
  IF g.cart_id IS NOT NULL THEN
   PERFORM retail.release_cart_stock(a.tenant_id,a.store_id,g.cart_id,a.staff_id);
   UPDATE retail.suspended_cart SET status='RELEASED',finished_at=clock_timestamp() WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=g.cart_id AND status='HELD';
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
   INSERT INTO retail.offline_budget_generation(tenant_id,store_id,budget_id,version,remaining) VALUES(a.tenant_id,a.store_id,p_budget,g.version+1,'[]');
  END IF;
  INSERT INTO retail.offline_budget_return(tenant_id,store_id,budget_id,actor_id,reason) VALUES(a.tenant_id,a.store_id,p_budget,a.staff_id,p_reason);
 END IF;
 RETURN jsonb_build_object('budgetId',p_budget,'status','RETURNED');
END $$;

CREATE FUNCTION retail.api_offline_budget_status(p_hash text,p_budget uuid,p_after uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;b retail.offline_budget;g retail.offline_budget_generation;returned boolean;pending bigint;page jsonb;next_id uuid;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 SELECT * INTO b FROM retail.offline_budget WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_budget;
 IF NOT FOUND OR (a.role<>'ADMIN' AND b.cashier_id<>a.staff_id) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 PERFORM 1 FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=b.shift_id FOR SHARE;
 SELECT * INTO STRICT g FROM retail.offline_budget_generation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND budget_id=p_budget ORDER BY version DESC LIMIT 1;
 SELECT EXISTS(SELECT 1 FROM retail.offline_budget_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND budget_id=p_budget) INTO returned;
 SELECT count(*) INTO pending FROM retail.offline_budget_intent i WHERE i.tenant_id=a.tenant_id AND i.store_id=a.store_id AND i.budget_id=p_budget AND NOT EXISTS(SELECT 1 FROM retail.offline_budget_resolution r WHERE r.tenant_id=i.tenant_id AND r.store_id=i.store_id AND r.request_id=i.request_id);
 WITH rows AS (
  SELECT i.request_id,jsonb_build_object('requestId',i.request_id,'payloadHash',i.payload_hash,'totalMinor',i.total_minor::text,'receivedMinor',i.received_minor::text,'changeMinor',i.change_minor::text,
    'resolution',coalesce(r.action,'PENDING_REVIEW'),'exceptionReason',e.reason,
    'review',(SELECT v.action FROM retail.offline_budget_review v WHERE v.tenant_id=i.tenant_id AND v.store_id=i.store_id AND v.request_id=i.request_id ORDER BY v.created_at DESC,v.action LIMIT 1)) AS item
  FROM retail.offline_budget_intent i LEFT JOIN retail.offline_budget_exception e USING(tenant_id,store_id,request_id) LEFT JOIN retail.offline_budget_resolution r USING(tenant_id,store_id,request_id)
  WHERE i.tenant_id=a.tenant_id AND i.store_id=a.store_id AND i.budget_id=p_budget AND (p_after IS NULL OR i.request_id>p_after)
  ORDER BY i.request_id LIMIT 101
 ), numbered AS (SELECT *,row_number() OVER(ORDER BY request_id) AS n FROM rows)
 SELECT coalesce(jsonb_agg(item ORDER BY request_id) FILTER(WHERE n<=100),'[]'::jsonb),
  CASE WHEN count(*)>100 THEN (array_agg(request_id ORDER BY n))[100] ELSE NULL END INTO page,next_id FROM numbered;
 RETURN jsonb_build_object('budgetId',p_budget,'state',CASE WHEN returned THEN 'RETURNED' WHEN b.expires_at<=clock_timestamp() THEN 'EXPIRED' ELSE 'ACTIVE' END,'remaining',g.remaining,'pendingCount',pending::text,'intents',page,'nextAfter',next_id);
END $$;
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
 IF p_action='checkout-mixed' OR (p_action='checkout' AND p_input ? 'discounts') THEN PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||p_request,0)); END IF;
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
       sale:=retail.checkout_tenders(a.tenant_id,a.store_id,sh.id,a.staff_id,p_request,priced_lines,(p_input->>'receivedMinor')::bigint,p_input->'paymentIds');
     ELSIF p_input ? 'discounts' THEN
       sale:=retail.checkout_cash(a.tenant_id,a.store_id,sh.id,a.staff_id,p_request,priced_lines,(p_input->>'receivedMinor')::bigint);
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
CREATE OR REPLACE FUNCTION retail.expire_one_cart() RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE sh retail.cash_shift; c retail.suspended_cart; actor uuid;
BEGIN
 SELECT s.* INTO sh FROM retail.cash_shift s WHERE s.closed_at IS NULL AND EXISTS(
   SELECT 1 FROM retail.suspended_cart h WHERE h.tenant_id=s.tenant_id AND h.store_id=s.store_id AND h.shift_id=s.id AND h.status='HELD' AND h.expires_at<=clock_timestamp() AND NOT EXISTS(SELECT 1 FROM retail.offline_sale_lease l WHERE l.tenant_id=h.tenant_id AND l.store_id=h.store_id AND l.request_id=h.id) AND NOT EXISTS(SELECT 1 FROM retail.offline_budget_generation g WHERE g.tenant_id=h.tenant_id AND g.store_id=h.store_id AND g.cart_id=h.id)
 AND EXISTS(SELECT 1 FROM retail.staff st JOIN retail.staff_store m ON m.tenant_id=st.tenant_id AND m.staff_id=st.id WHERE st.tenant_id=h.tenant_id AND m.store_id=h.store_id AND st.active AND m.active AND (st.id=h.actor_id OR st.role='ADMIN'))
 ) ORDER BY s.tenant_id,s.store_id,s.id FOR UPDATE OF s SKIP LOCKED LIMIT 1;
 IF NOT FOUND THEN RETURN false; END IF;
 SELECT h.* INTO c FROM retail.suspended_cart h WHERE h.tenant_id=sh.tenant_id AND h.store_id=sh.store_id AND h.shift_id=sh.id AND h.status='HELD' AND h.expires_at<=clock_timestamp() AND NOT EXISTS(SELECT 1 FROM retail.offline_sale_lease l WHERE l.tenant_id=h.tenant_id AND l.store_id=h.store_id AND l.request_id=h.id) AND NOT EXISTS(SELECT 1 FROM retail.offline_budget_generation g WHERE g.tenant_id=h.tenant_id AND g.store_id=h.store_id AND g.cart_id=h.id) AND EXISTS(SELECT 1 FROM retail.staff st JOIN retail.staff_store m ON m.tenant_id=st.tenant_id AND m.staff_id=st.id WHERE st.tenant_id=h.tenant_id AND m.store_id=h.store_id AND st.active AND m.active AND (st.id=h.actor_id OR st.role='ADMIN')) ORDER BY h.expires_at,h.id FOR UPDATE OF h LIMIT 1;
 IF NOT FOUND THEN RETURN false; END IF;
 SELECT st.id INTO actor FROM retail.staff st JOIN retail.staff_store m ON m.tenant_id=st.tenant_id AND m.staff_id=st.id WHERE st.tenant_id=c.tenant_id AND m.store_id=c.store_id AND st.active AND m.active AND (st.id=c.actor_id OR st.role='ADMIN') ORDER BY (st.id=c.actor_id) DESC,st.id LIMIT 1 FOR SHARE OF st,m;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CART_EXPIRY_ACTOR_REQUIRED'; END IF;
 PERFORM retail.release_cart_stock(c.tenant_id,c.store_id,c.id,actor);
 UPDATE retail.suspended_cart SET status='EXPIRED',finished_at=clock_timestamp() WHERE tenant_id=c.tenant_id AND store_id=c.store_id AND id=c.id;
 RETURN true;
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
  IF EXISTS(SELECT 1 FROM retail.suspended_cart WHERE tenant_id=p_tenant AND store_id=p_store AND shift_id=p_shift AND status='HELD') OR EXISTS(SELECT 1 FROM retail.offline_budget b WHERE b.tenant_id=p_tenant AND b.store_id=p_store AND b.shift_id=p_shift AND NOT EXISTS(SELECT 1 FROM retail.offline_budget_return r WHERE r.tenant_id=b.tenant_id AND r.store_id=b.store_id AND r.budget_id=b.id)) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_HAS_HELD_CARTS'; END IF;
  SELECT (v.opening_minor::numeric+COALESCE(sum(CASE WHEN kind IN ('SALE','ENTRY') THEN amount_minor ELSE -amount_minor END),0)
    -(SELECT coalesce(sum(coalesce(cash_refund_minor,refund_minor)),0) FROM retail.sale_refund WHERE tenant_id=p_tenant AND store_id=p_store AND shift_id=p_shift))::bigint
  INTO expected FROM retail.cash_movement WHERE tenant_id=p_tenant AND store_id=p_store AND shift_id=p_shift;
  UPDATE retail.cash_shift SET close_request_id=p_request,closed_at=clock_timestamp(),close_actor_id=p_actor,expected_minor=expected,counted_minor=p_counted,difference_minor=p_counted-expected
  WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_shift RETURNING * INTO v;
  INSERT INTO retail.outbox(tenant_id,store_id,event_type,aggregate_id,payload)
  VALUES(p_tenant,p_store,'cash.shift.closed.v1',p_shift,jsonb_build_object('shift_id',p_shift,'expected_minor',v.expected_minor::text,'counted_minor',v.counted_minor::text,'difference_minor',v.difference_minor::text,'closed_at',v.closed_at));
  RETURN v;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
