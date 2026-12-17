BEGIN;
-- Global infrastructure telemetry, never returned to a tenant-facing endpoint.
CREATE TABLE retail.worker_incident (
 id uuid PRIMARY KEY, instance_id uuid NOT NULL,
 worker text NOT NULL CHECK(worker IN ('cart_expiry','inventory_alerts')),
 state text NOT NULL CHECK(state IN ('FAILED','RECOVERED')),
 category text NOT NULL CHECK(category IN ('LOCK_TIMEOUT','STATEMENT_TIMEOUT','POOL_TIMEOUT','TRANSACTION_TIMEOUT','DEADLOCK','SERIALIZATION','CONNECTION','OTHER','RECOVERED')),
 duration_ms integer NOT NULL CHECK(duration_ms BETWEEN 0 AND 2147483647),
 recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 CHECK((state='RECOVERED')=(category='RECOVERED'))
);
CREATE INDEX worker_incident_recent ON retail.worker_incident(worker,recorded_at DESC);
CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.worker_incident FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.worker_incident FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE FUNCTION retail.record_worker_incident(p_id uuid,p_instance uuid,p_worker text,p_state text,p_category text,p_duration integer) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE old retail.worker_incident;
BEGIN
 INSERT INTO retail.worker_incident(id,instance_id,worker,state,category,duration_ms)
 VALUES(p_id,p_instance,p_worker,p_state,p_category,p_duration) ON CONFLICT(id) DO NOTHING;
 SELECT * INTO STRICT old FROM retail.worker_incident WHERE id=p_id;
 IF ROW(old.instance_id,old.worker,old.state,old.category,old.duration_ms) IS DISTINCT FROM ROW(p_instance,p_worker,p_state,p_category,p_duration) THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT';
 END IF;
 RETURN true;
END $$;
REVOKE ALL ON TABLE retail.worker_incident FROM PUBLIC;
REVOKE ALL ON FUNCTION retail.record_worker_incident(uuid,uuid,text,text,text,integer) FROM PUBLIC;
COMMIT;
