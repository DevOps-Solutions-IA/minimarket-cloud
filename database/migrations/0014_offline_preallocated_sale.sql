BEGIN;
-- One preallocated cash intent per reservation; not a general offline stock pool.
CREATE TABLE retail.offline_sale_lease (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,request_id uuid NOT NULL,
 terminal_id uuid NOT NULL,shift_id uuid NOT NULL,cashier_id uuid NOT NULL,
 issued_at timestamptz NOT NULL,expires_at timestamptz NOT NULL,quote jsonb NOT NULL,
 PRIMARY KEY(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,request_id) REFERENCES retail.suspended_cart(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,shift_id) REFERENCES retail.cash_shift(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,cashier_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
 FOREIGN KEY(tenant_id,store_id,terminal_id) REFERENCES retail.register(tenant_id,store_id,id),
 CHECK(expires_at>issued_at)
);
CREATE TABLE retail.offline_sale_resolution (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,request_id uuid NOT NULL,actor_id uuid NOT NULL,
 action text NOT NULL CHECK(action IN ('COMMIT','ABANDONED')),
 payload_hash text,received_minor bigint,reason text NOT NULL,created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,request_id) REFERENCES retail.offline_sale_lease(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
 CHECK((action='COMMIT' AND payload_hash ~ '^[a-f0-9]{64}$' AND received_minor>=0 AND received_minor IS NOT NULL AND payload_hash IS NOT NULL) OR (action='ABANDONED' AND payload_hash IS NULL AND received_minor IS NULL))
);
DO $$ DECLARE t text;BEGIN
 FOREACH t IN ARRAY ARRAY['offline_sale_lease','offline_sale_resolution'] LOOP
  EXECUTE format('CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.%I FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
  EXECUTE format('CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.%I FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 END LOOP;
END $$;
CREATE FUNCTION retail.guard_offline_sale_insert() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
BEGIN
 IF EXISTS(SELECT 1 FROM retail.offline_sale_lease l WHERE l.tenant_id=NEW.tenant_id AND l.store_id=NEW.store_id AND l.request_id=NEW.request_id)
 AND NOT EXISTS(SELECT 1 FROM retail.offline_sale_resolution r JOIN retail.offline_sale_lease l USING(tenant_id,store_id,request_id)
 WHERE r.tenant_id=NEW.tenant_id AND r.store_id=NEW.store_id AND r.request_id=NEW.request_id AND r.action='COMMIT' AND r.actor_id=NEW.actor_id AND l.shift_id=NEW.shift_id AND r.received_minor=NEW.cash_received_minor AND NEW.noncash_minor=0 AND EXISTS(SELECT 1 FROM retail.suspended_cart c WHERE c.tenant_id=l.tenant_id AND c.store_id=l.store_id AND c.id=l.request_id AND c.request_lines=NEW.request_lines AND c.status='HELD'))
 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_REQUIRED'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER offline_sale_guard BEFORE INSERT ON retail.sale FOR EACH ROW EXECUTE FUNCTION retail.guard_offline_sale_insert();

CREATE FUNCTION retail.api_offline_reserve(p_hash text,p_request uuid,p_shift uuid,p_terminal uuid,p_lines jsonb,p_ttl integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; sh retail.cash_shift; l retail.offline_sale_lease; c retail.suspended_cart; facts jsonb; total bigint; issued timestamptz; expires timestamptz;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_request IS NULL OR p_shift IS NULL OR p_terminal IS NULL OR p_ttl IS NULL OR p_ttl NOT BETWEEN 30 AND 1800 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 SELECT * INTO l FROM retail.offline_sale_lease WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 IF FOUND THEN
  SELECT * INTO STRICT c FROM retail.suspended_cart WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_request;
  IF ROW(l.cashier_id,l.shift_id,l.terminal_id,c.request_lines) IS DISTINCT FROM ROW(a.staff_id,p_shift,p_terminal,p_lines) OR (l.quote->>'ttlSeconds')::integer<>p_ttl THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  IF c.status<>'HELD' OR l.expires_at<=clock_timestamp() THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
  RETURN l.quote;
 END IF;
 IF EXISTS(SELECT 1 FROM retail.sale WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request)
 OR EXISTS(SELECT 1 FROM retail.cart_command WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request)
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 SELECT * INTO sh FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_shift;
 IF NOT FOUND OR sh.actor_id<>a.staff_id OR sh.register_id<>p_terminal THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SHIFT_FORBIDDEN'; END IF;
 PERFORM retail.api_cart_command(p_hash,p_request,'hold',jsonb_build_object('shiftId',p_shift,'ttlSeconds',p_ttl,'lines',p_lines));
 SELECT * INTO STRICT c FROM retail.suspended_cart WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_request;
 issued:=c.created_at;expires:=c.expires_at;
 SELECT jsonb_agg(jsonb_build_object('allocationId',gen_random_uuid(),'productId',cl.product_id,'quantity',cl.quantity::text,'priceVersion',cl.price_version::text,'priceMinor',pp.price_minor::text,'baseUnit',p.base_unit::text) ORDER BY cl.product_id),
 sum(retail.round_cost(pp.price_minor::numeric*cl.quantity,CASE WHEN p.base_unit='GRAM' THEN 1000 ELSE 1 END))::bigint
 INTO facts,total FROM retail.cart_line cl JOIN retail.product_price pp USING(tenant_id,store_id,product_id) JOIN retail.product p ON p.tenant_id=cl.tenant_id AND p.id=cl.product_id
 WHERE cl.tenant_id=a.tenant_id AND cl.store_id=a.store_id AND cl.cart_id=p_request AND pp.version=cl.price_version;
 facts:=jsonb_build_object('requestId',p_request,'tenantId',a.tenant_id,'storeId',a.store_id,'terminalId',p_terminal,'shiftId',p_shift,'cashierId',a.staff_id,'issuedAtMs',floor(extract(epoch FROM issued)*1000)::bigint::text,'expiresAtMs',floor(extract(epoch FROM expires)*1000)::bigint::text,'ttlSeconds',p_ttl,'totalMinor',total::text,'allocations',facts);
 INSERT INTO retail.offline_sale_lease VALUES(a.tenant_id,a.store_id,p_request,p_terminal,p_shift,a.staff_id,issued,expires,facts);
 RETURN facts;
END $$;

CREATE FUNCTION retail.api_offline_reconcile(p_hash text,p_payload text,p_digest text,p_total bigint,p_received bigint,p_change bigint)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; q jsonb; l retail.offline_sale_lease;r retail.offline_sale_resolution;sh retail.cash_shift;c retail.suspended_cart;sale retail.sale;lines jsonb;req uuid;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_payload IS NULL OR octet_length(p_payload)>24000 OR p_digest IS NULL OR p_digest<>encode(sha256(convert_to(p_payload,'UTF8')),'hex') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 q:=p_payload::jsonb;
 IF jsonb_typeof(q)<>'object' OR NOT (q ?& ARRAY['tenantId','storeId','terminalId','shiftId','cashierId','requestId','tenderMethod','receivedMinor','lines']) OR (q-ARRAY['tenantId','storeId','terminalId','shiftId','cashierId','requestId','tenderMethod','receivedMinor','lines'])<>'{}'::jsonb OR q->>'tenderMethod' IS DISTINCT FROM 'CASH' OR q->>'receivedMinor' IS DISTINCT FROM p_received::text OR p_total IS NULL OR p_received IS NULL OR p_change IS NULL OR p_total<0 OR p_received<p_total OR p_change<>p_received-p_total THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 IF ROW(q->>'tenantId',q->>'storeId',q->>'cashierId') IS DISTINCT FROM ROW(a.tenant_id::text,a.store_id::text,a.staff_id::text) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 req:=(q->>'requestId')::uuid;
 PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||req,0));
 SELECT * INTO l FROM retail.offline_sale_lease WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req;
 IF NOT FOUND OR ROW(l.cashier_id::text,l.shift_id::text,l.terminal_id::text) IS DISTINCT FROM ROW(q->>'cashierId',q->>'shiftId',q->>'terminalId') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 SELECT * INTO r FROM retail.offline_sale_resolution WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req;
 IF FOUND THEN
  IF r.action<>'COMMIT' OR r.payload_hash<>p_digest OR r.received_minor<>p_received THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
  SELECT * INTO STRICT sale FROM retail.sale WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=req;
 ELSE
  SELECT * INTO STRICT sh FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=l.shift_id FOR UPDATE;
  SELECT * INTO STRICT c FROM retail.suspended_cart WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=req FOR UPDATE;
  IF sh.closed_at IS NOT NULL OR c.status<>'HELD' OR l.expires_at<=clock_timestamp() THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
  IF jsonb_typeof(q->'lines') IS DISTINCT FROM 'array' OR jsonb_array_length(q->'lines') NOT BETWEEN 1 AND 50 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(q->'lines') x WHERE jsonb_typeof(x)<>'object' OR NOT (x ?& ARRAY['productId','quantity','priceVersion']) OR (x-ARRAY['productId','quantity','priceVersion'])<>'{}'::jsonb OR jsonb_typeof(x->'quantity')<>'string' OR jsonb_typeof(x->'priceVersion')<>'string') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
  SELECT jsonb_agg(jsonb_build_object('product_id',x->>'productId','quantity',x->>'quantity','price_version',x->>'priceVersion') ORDER BY x->>'productId') INTO lines FROM jsonb_array_elements(q->'lines') x;
  IF lines IS DISTINCT FROM (SELECT jsonb_agg(x ORDER BY x->>'product_id') FROM jsonb_array_elements(c.request_lines) x) OR p_total::text<>l.quote->>'totalMinor' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
  IF EXISTS(SELECT 1 FROM retail.cart_lot cl JOIN retail.stock_lot sl ON sl.tenant_id=cl.tenant_id AND sl.store_id=cl.store_id AND sl.id=cl.lot_id WHERE cl.tenant_id=a.tenant_id AND cl.store_id=a.store_id AND cl.cart_id=req AND sl.expires_on<(clock_timestamp() AT TIME ZONE 'America/Bogota')::date) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
  INSERT INTO retail.offline_sale_resolution(tenant_id,store_id,request_id,actor_id,action,payload_hash,received_minor,reason) VALUES(a.tenant_id,a.store_id,req,a.staff_id,'COMMIT',p_digest,p_received,'AUTHENTICATED_TERMINAL_RECONCILIATION');
  PERFORM retail.release_cart_stock(a.tenant_id,a.store_id,req,a.staff_id);
  sale:=retail.checkout_cash(a.tenant_id,a.store_id,l.shift_id,a.staff_id,req,c.request_lines,p_received);
  UPDATE retail.suspended_cart SET status='SOLD',finished_at=clock_timestamp(),sale_id=sale.id WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=req;
 END IF;
 IF ROW(sale.total_minor,sale.cash_received_minor,sale.change_minor) IS DISTINCT FROM ROW(p_total,p_received,p_change) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 RETURN jsonb_build_object('outcome','ACKNOWLEDGED','tenantId',a.tenant_id,'storeId',a.store_id,'terminalId',l.terminal_id,'requestId',req,'payloadHash',p_digest,'saleId',sale.id,'totalMinor',sale.total_minor::text,'receivedMinor',sale.cash_received_minor::text,'changeMinor',sale.change_minor::text);
END $$;

-- No automatic release of expired offline reservations. Only a scoped administrator
-- can attest verified absence of a physical sale after expiry.
CREATE FUNCTION retail.api_offline_abandon(p_hash text,p_request uuid,p_reason text,p_verified boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;l retail.offline_sale_lease;r retail.offline_sale_resolution;c retail.suspended_cart;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_request IS NULL OR p_reason IS NULL OR p_verified IS DISTINCT FROM true OR length(btrim(p_reason)) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 SELECT * INTO l FROM retail.offline_sale_lease WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 IF NOT FOUND OR l.expires_at>clock_timestamp() THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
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
   IF EXISTS(SELECT 1 FROM retail.offline_sale_lease l WHERE l.tenant_id=c.tenant_id AND l.store_id=c.store_id AND l.request_id=c.id) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_REQUIRED'; END IF;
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
CREATE OR REPLACE FUNCTION retail.expire_one_cart() RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE sh retail.cash_shift; c retail.suspended_cart; actor uuid;
BEGIN
 SELECT s.* INTO sh FROM retail.cash_shift s WHERE s.closed_at IS NULL AND EXISTS(
   SELECT 1 FROM retail.suspended_cart h WHERE h.tenant_id=s.tenant_id AND h.store_id=s.store_id AND h.shift_id=s.id AND h.status='HELD' AND h.expires_at<=clock_timestamp() AND NOT EXISTS(SELECT 1 FROM retail.offline_sale_lease l WHERE l.tenant_id=h.tenant_id AND l.store_id=h.store_id AND l.request_id=h.id)
 AND EXISTS(SELECT 1 FROM retail.staff st JOIN retail.staff_store m ON m.tenant_id=st.tenant_id AND m.staff_id=st.id WHERE st.tenant_id=h.tenant_id AND m.store_id=h.store_id AND st.active AND m.active AND (st.id=h.actor_id OR st.role='ADMIN'))
 ) ORDER BY s.tenant_id,s.store_id,s.id FOR UPDATE OF s SKIP LOCKED LIMIT 1;
 IF NOT FOUND THEN RETURN false; END IF;
 SELECT h.* INTO c FROM retail.suspended_cart h WHERE h.tenant_id=sh.tenant_id AND h.store_id=sh.store_id AND h.shift_id=sh.id AND h.status='HELD' AND h.expires_at<=clock_timestamp() AND NOT EXISTS(SELECT 1 FROM retail.offline_sale_lease l WHERE l.tenant_id=h.tenant_id AND l.store_id=h.store_id AND l.request_id=h.id) AND EXISTS(SELECT 1 FROM retail.staff st JOIN retail.staff_store m ON m.tenant_id=st.tenant_id AND m.staff_id=st.id WHERE st.tenant_id=h.tenant_id AND m.store_id=h.store_id AND st.active AND m.active AND (st.id=h.actor_id OR st.role='ADMIN')) ORDER BY h.expires_at,h.id FOR UPDATE OF h LIMIT 1;
 IF NOT FOUND THEN RETURN false; END IF;
 SELECT st.id INTO actor FROM retail.staff st JOIN retail.staff_store m ON m.tenant_id=st.tenant_id AND m.staff_id=st.id WHERE st.tenant_id=c.tenant_id AND m.store_id=c.store_id AND st.active AND m.active AND (st.id=c.actor_id OR st.role='ADMIN') ORDER BY (st.id=c.actor_id) DESC,st.id LIMIT 1 FOR SHARE OF st,m;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CART_EXPIRY_ACTOR_REQUIRED'; END IF;
 PERFORM retail.release_cart_stock(c.tenant_id,c.store_id,c.id,actor);
 UPDATE retail.suspended_cart SET status='EXPIRED',finished_at=clock_timestamp() WHERE tenant_id=c.tenant_id AND store_id=c.store_id AND id=c.id;
 RETURN true;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
