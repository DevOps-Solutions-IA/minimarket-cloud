BEGIN;
-- A claim alone is not authorization to send. Recheck the current target at dispatch.
CREATE FUNCTION retail.authorize_document_dispatch(p_tenant uuid,p_store uuid,p_id uuid,p_lease uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE j retail.document_delivery_job;t retail.document_delivery_target;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM retail.document_worker_scope WHERE login_role=session_user AND tenant_id=p_tenant AND store_id=p_store) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='DELIVERY_SCOPE_DENIED'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('delivery-target:'||p_tenant||':'||p_store,0));
 SELECT * INTO j FROM retail.document_delivery_job WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_id FOR UPDATE;
 IF NOT FOUND OR p_lease IS NULL OR j.lease_id IS DISTINCT FROM p_lease OR j.status<>'CLAIMED' THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='DELIVERY_LEASE_INVALID'; END IF;
 IF EXISTS(SELECT 1 FROM retail.document_delivery_event WHERE tenant_id=p_tenant AND store_id=p_store AND job_id=j.id AND attempt=j.attempts AND reason='DISPATCH_AUTHORIZED') THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='DELIVERY_ALREADY_DISPATCHED'; END IF;
 IF j.lease_until<=clock_timestamp() THEN
  UPDATE retail.document_delivery_job SET status='UNCERTAIN' WHERE tenant_id=p_tenant AND store_id=p_store AND id=j.id;
  INSERT INTO retail.document_delivery_event(tenant_id,store_id,job_id,state,attempt,reason) VALUES(p_tenant,p_store,j.id,'UNCERTAIN',j.attempts,'LEASE_EXPIRED');
  RETURN false;
 END IF;
 SELECT * INTO t FROM retail.document_delivery_target WHERE tenant_id=p_tenant AND store_id=p_store ORDER BY version DESC LIMIT 1;
 IF t.version IS DISTINCT FROM j.target_version OR t.enabled IS DISTINCT FROM true THEN
  UPDATE retail.document_delivery_job SET status='CANCELLED' WHERE tenant_id=p_tenant AND store_id=p_store AND id=j.id;
  INSERT INTO retail.document_delivery_event(tenant_id,store_id,job_id,state,attempt,reason) VALUES(p_tenant,p_store,j.id,'CANCELLED',j.attempts,'TARGET_CHANGED_BEFORE_DISPATCH');
  RETURN false;
 END IF;
 INSERT INTO retail.document_delivery_event(tenant_id,store_id,job_id,state,attempt,reason) VALUES(p_tenant,p_store,j.id,'CLAIMED',j.attempts,'DISPATCH_AUTHORIZED');
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION retail.authorize_document_dispatch(uuid,uuid,uuid,uuid) FROM PUBLIC;
COMMIT;
