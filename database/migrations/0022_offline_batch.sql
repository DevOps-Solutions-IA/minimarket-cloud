BEGIN;
CREATE TABLE retail.offline_reserve_batch (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,shift_id uuid NOT NULL,terminal_id uuid NOT NULL,actor_id uuid NOT NULL,
 input jsonb NOT NULL,quotes jsonb NOT NULL,created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,shift_id) REFERENCES retail.cash_shift(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,terminal_id) REFERENCES retail.register(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.offline_reserve_batch FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.offline_reserve_batch FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE FUNCTION retail.api_offline_reserve_batch(p_hash text,p_batch uuid,p_shift uuid,p_terminal uuid,p_intents jsonb,p_ttl integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; prior retail.offline_reserve_batch; sh retail.cash_shift; item jsonb; req uuid; result jsonb:='[]'::jsonb; payload jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_batch IS NULL OR p_shift IS NULL OR p_terminal IS NULL OR p_ttl IS NULL OR p_ttl NOT BETWEEN 30 AND 1800 OR jsonb_typeof(p_intents) IS DISTINCT FROM 'array' OR jsonb_array_length(p_intents) NOT BETWEEN 2 AND 10 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(p_intents) i WHERE jsonb_typeof(i)<>'object' OR NOT(i ?& ARRAY['requestId','lines']) OR (i-ARRAY['requestId','lines'])<>'{}'::jsonb OR jsonb_typeof(i->'requestId') IS DISTINCT FROM 'string' OR (i->>'requestId')::uuid=p_batch OR jsonb_typeof(i->'lines') IS DISTINCT FROM 'array' OR jsonb_array_length(i->'lines') NOT BETWEEN 1 AND 50)
 OR (SELECT count(DISTINCT (i->>'requestId')::uuid) FROM jsonb_array_elements(p_intents) i)<>jsonb_array_length(p_intents)
 OR (SELECT sum(jsonb_array_length(i->'lines')) FROM jsonb_array_elements(p_intents) i)>100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
 payload:=jsonb_build_object('shiftId',p_shift,'terminalId',p_terminal,'intents',p_intents,'ttlSeconds',p_ttl);
 PERFORM pg_advisory_xact_lock(hashtextextended('offline-batch:'||a.tenant_id||':'||a.store_id||':'||p_batch,0));
 SELECT * INTO prior FROM retail.offline_reserve_batch WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_batch;
 IF FOUND THEN
   IF ROW(prior.actor_id,prior.input) IS DISTINCT FROM ROW(a.staff_id,payload) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
   IF EXISTS(SELECT 1 FROM jsonb_array_elements(prior.quotes) q WHERE NOT EXISTS(SELECT 1 FROM retail.offline_sale_lease l JOIN retail.suspended_cart c ON c.tenant_id=l.tenant_id AND c.store_id=l.store_id AND c.id=l.request_id WHERE l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND l.request_id=(q->>'requestId')::uuid AND l.expires_at>clock_timestamp() AND c.status='HELD')) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_UNAVAILABLE'; END IF;
   RETURN jsonb_build_object('batchId',p_batch,'quotes',prior.quotes);
 END IF;
 -- Take all checkout keys first, then all cart keys before locking the shift.
 FOR req IN SELECT (i->>'requestId')::uuid FROM jsonb_array_elements(p_intents) i ORDER BY 1 LOOP
   PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||req,0));
 END LOOP;
 FOR req IN SELECT (i->>'requestId')::uuid FROM jsonb_array_elements(p_intents) i ORDER BY 1 LOOP
   PERFORM pg_advisory_xact_lock(hashtextextended('cart:'||a.tenant_id||':'||a.store_id||':'||req,0));
 END LOOP;
 SELECT * INTO sh FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_shift FOR UPDATE;
 IF NOT FOUND OR sh.actor_id<>a.staff_id OR sh.register_id<>p_terminal THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SHIFT_FORBIDDEN'; END IF;
 IF sh.closed_at IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_CLOSED'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(p_intents) i JOIN retail.offline_sale_lease l ON l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND l.request_id=(i->>'requestId')::uuid) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 -- Canonical reservation performs every stock/price/version/cap check. Any failure rolls back the whole batch.
 FOR item IN SELECT value FROM jsonb_array_elements(p_intents) LOOP
   result:=result||jsonb_build_array(retail.api_offline_reserve(p_hash,(item->>'requestId')::uuid,p_shift,p_terminal,item->'lines',p_ttl));
 END LOOP;
 INSERT INTO retail.offline_reserve_batch(tenant_id,store_id,id,shift_id,terminal_id,actor_id,input,quotes) VALUES(a.tenant_id,a.store_id,p_batch,p_shift,p_terminal,a.staff_id,payload,result);
 RETURN jsonb_build_object('batchId',p_batch,'quotes',result);
END $$;
REVOKE ALL ON FUNCTION retail.api_offline_reserve_batch(text,uuid,uuid,uuid,jsonb,integer) FROM PUBLIC;
COMMIT;
