BEGIN;
-- Explicit admin-authorized target. Opaque provisioner identifier, never a guessed phone/JID.
CREATE TABLE retail.document_delivery_target (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,version bigint NOT NULL CHECK(version>0),actor_id uuid NOT NULL,
 request_id uuid NOT NULL,target text NOT NULL CHECK(length(btrim(target)) BETWEEN 1 AND 200),
 enabled boolean NOT NULL,created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,version),UNIQUE(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE TABLE retail.document_delivery_job (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL DEFAULT gen_random_uuid(),kind text NOT NULL,closure_id uuid NOT NULL,
 target_version bigint NOT NULL,status text NOT NULL DEFAULT 'PENDING' CHECK(status IN ('PENDING','CLAIMED','RETRY','UNCERTAIN','DELIVERED','FAILED','CANCELLED')),
 attempts integer NOT NULL DEFAULT 0 CHECK(attempts BETWEEN 0 AND 5),next_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 lease_id uuid,lease_until timestamptz,document_sha256 text,provider_reference text,
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),UNIQUE(tenant_id,store_id,kind,closure_id),
 FOREIGN KEY(tenant_id,store_id,kind,closure_id) REFERENCES retail.closure_report(tenant_id,store_id,kind,closure_id),
 FOREIGN KEY(tenant_id,store_id,target_version) REFERENCES retail.document_delivery_target(tenant_id,store_id,version)
);
CREATE TRIGGER immutable_delete BEFORE DELETE ON retail.document_delivery_job FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.document_delivery_job FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE INDEX document_delivery_due ON retail.document_delivery_job(tenant_id,store_id,next_at) WHERE status IN ('PENDING','RETRY','CLAIMED');
CREATE TABLE retail.document_delivery_event (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id bigint GENERATED ALWAYS AS IDENTITY,job_id uuid NOT NULL,
 state text NOT NULL,attempt integer NOT NULL,reason text NOT NULL,created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,job_id) REFERENCES retail.document_delivery_job(tenant_id,store_id,id)
);
DO $$ DECLARE t text; BEGIN
 FOREACH t IN ARRAY ARRAY['document_delivery_target','document_delivery_event'] LOOP
 EXECUTE format('CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.%I FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 EXECUTE format('CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.%I FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 END LOOP;
END $$;
CREATE FUNCTION retail.api_delivery_target(p_hash text,p_request uuid,p_expected bigint,p_target text,p_enabled boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;old retail.document_delivery_target;v bigint;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_request IS NULL OR p_expected IS NULL OR p_expected<0 OR p_target IS NULL OR p_enabled IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_DELIVERY_TARGET'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('delivery-target:'||a.tenant_id||':'||a.store_id,0));
 SELECT * INTO old FROM retail.document_delivery_target WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 IF FOUND THEN
  IF ROW(old.actor_id,old.version,old.target,old.enabled) IS DISTINCT FROM ROW(a.staff_id,p_expected+1,p_target,p_enabled) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  RETURN jsonb_build_object('version',old.version::text,'enabled',old.enabled);
 END IF;
 SELECT coalesce(max(version),0) INTO v FROM retail.document_delivery_target WHERE tenant_id=a.tenant_id AND store_id=a.store_id;
 IF v<>p_expected THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='STALE_DELIVERY_TARGET'; END IF;
 INSERT INTO retail.document_delivery_target(tenant_id,store_id,version,actor_id,request_id,target,enabled) VALUES(a.tenant_id,a.store_id,v+1,a.staff_id,p_request,p_target,p_enabled);
 RETURN jsonb_build_object('version',(v+1)::text,'enabled',p_enabled);
END $$;
-- Only new daily closures are automatically enqueued; no historical fan-out.
CREATE FUNCTION retail.enqueue_document_delivery() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE t retail.document_delivery_target;j uuid;
BEGIN
 IF NEW.kind<>'DAY' THEN RETURN NEW; END IF;
 SELECT * INTO t FROM retail.document_delivery_target WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id ORDER BY version DESC LIMIT 1;
 IF NOT FOUND OR NOT t.enabled THEN RETURN NEW; END IF;
 INSERT INTO retail.document_delivery_job(tenant_id,store_id,kind,closure_id,target_version)
 VALUES(NEW.tenant_id,NEW.store_id,NEW.kind,NEW.closure_id,t.version) RETURNING id INTO j;
 INSERT INTO retail.document_delivery_event(tenant_id,store_id,job_id,state,attempt,reason) VALUES(NEW.tenant_id,NEW.store_id,j,'PENDING',0,'CAPTURED');
 RETURN NEW;
END $$;
CREATE TRIGGER document_delivery_enqueue AFTER INSERT ON retail.closure_report FOR EACH ROW EXECUTE FUNCTION retail.enqueue_document_delivery();
-- Provisioning is owner-only; the worker cannot authorize its own scope.
CREATE TABLE retail.document_worker_scope (
 login_role name NOT NULL,tenant_id uuid NOT NULL,store_id uuid NOT NULL,
 PRIMARY KEY(login_role,tenant_id,store_id),
 FOREIGN KEY(tenant_id,store_id) REFERENCES retail.store(tenant_id,id)
);
-- Claim scoped to worker's configured tenant/store. Lease expiry is UNKNOWN, never automatic resend.
CREATE FUNCTION retail.claim_document_delivery(p_tenant uuid,p_store uuid,p_lease uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE j retail.document_delivery_job;t retail.document_delivery_target;facts jsonb;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM retail.document_worker_scope WHERE login_role=session_user AND tenant_id=p_tenant AND store_id=p_store) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='DELIVERY_SCOPE_DENIED'; END IF;
 IF p_lease IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_DELIVERY_LEASE'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('delivery-target:'||p_tenant||':'||p_store,0));
 SELECT * INTO t FROM retail.document_delivery_target WHERE tenant_id=p_tenant AND store_id=p_store ORDER BY version DESC LIMIT 1;
 SELECT * INTO j FROM retail.document_delivery_job WHERE tenant_id=p_tenant AND store_id=p_store AND ((status IN ('PENDING','RETRY') AND next_at<=clock_timestamp()) OR (status='CLAIMED' AND lease_until<=clock_timestamp())) ORDER BY next_at,id LIMIT 1 FOR UPDATE SKIP LOCKED;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF j.status='CLAIMED' THEN
  UPDATE retail.document_delivery_job SET status='UNCERTAIN' WHERE tenant_id=p_tenant AND store_id=p_store AND id=j.id;
  INSERT INTO retail.document_delivery_event(tenant_id,store_id,job_id,state,attempt,reason) VALUES(p_tenant,p_store,j.id,'UNCERTAIN',j.attempts,'LEASE_EXPIRED');
  RETURN NULL;
 END IF;
 IF t.version IS DISTINCT FROM j.target_version OR t.enabled IS DISTINCT FROM true THEN
  UPDATE retail.document_delivery_job SET status='CANCELLED' WHERE tenant_id=p_tenant AND store_id=p_store AND id=j.id;
  INSERT INTO retail.document_delivery_event(tenant_id,store_id,job_id,state,attempt,reason) VALUES(p_tenant,p_store,j.id,'CANCELLED',j.attempts,'TARGET_CHANGED');
  RETURN NULL;
 END IF;
 UPDATE retail.document_delivery_job SET status='CLAIMED',attempts=attempts+1,lease_id=p_lease,lease_until=clock_timestamp()+interval '2 minutes' WHERE tenant_id=p_tenant AND store_id=p_store AND id=j.id;
 INSERT INTO retail.document_delivery_event(tenant_id,store_id,job_id,state,attempt,reason) VALUES(p_tenant,p_store,j.id,'CLAIMED',j.attempts+1,'CLAIM');
 SELECT snapshot INTO STRICT facts FROM retail.closure_report WHERE tenant_id=p_tenant AND store_id=p_store AND kind=j.kind AND closure_id=j.closure_id;
 RETURN jsonb_build_object('id',j.id,'leaseId',p_lease,'attempt',j.attempts+1,'target',t.target,'snapshot',facts);
END $$;
CREATE FUNCTION retail.finish_document_delivery(p_tenant uuid,p_store uuid,p_id uuid,p_lease uuid,p_outcome text,p_digest text,p_reference text)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE j retail.document_delivery_job;state text;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM retail.document_worker_scope WHERE login_role=session_user AND tenant_id=p_tenant AND store_id=p_store) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='DELIVERY_SCOPE_DENIED'; END IF;
 SELECT * INTO j FROM retail.document_delivery_job WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_id FOR UPDATE;
 IF NOT FOUND OR j.lease_id IS DISTINCT FROM p_lease OR p_lease IS NULL OR j.status NOT IN ('CLAIMED','UNCERTAIN') THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='DELIVERY_LEASE_INVALID'; END IF;
 IF p_outcome='DELIVERED' AND p_digest ~ '^[a-f0-9]{64}$' AND length(btrim(p_reference)) BETWEEN 1 AND 200 THEN
  state:='DELIVERED';
 ELSIF p_outcome='NOT_SENT' AND j.status='CLAIMED' AND j.lease_until>clock_timestamp() AND p_reference IS NULL AND p_digest IS NULL THEN
  state:=CASE WHEN j.attempts>=5 THEN 'FAILED' ELSE 'RETRY' END;
 ELSIF p_outcome='UNKNOWN' AND p_reference IS NULL AND p_digest IS NULL THEN state:='UNCERTAIN';
 ELSE RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_DELIVERY_OUTCOME'; END IF;
 UPDATE retail.document_delivery_job SET status=state,next_at=clock_timestamp()+make_interval(secs=>30*j.attempts),document_sha256=p_digest,provider_reference=p_reference WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_id;
 INSERT INTO retail.document_delivery_event(tenant_id,store_id,job_id,state,attempt,reason) VALUES(p_tenant,p_store,p_id,state,j.attempts,p_outcome);
 RETURN state;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
