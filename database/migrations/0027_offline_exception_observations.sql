BEGIN;
-- Immutable distinct failure observations. Automatic retry must not overwrite the
-- first failure or discard a new commercial reason discovered after review.
CREATE TABLE retail.offline_exception_observation (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,kind text NOT NULL CHECK(kind IN ('QUOTE','BUDGET')),
 request_id uuid NOT NULL,quote_request_id uuid,budget_request_id uuid,
 payload_hash text NOT NULL CHECK(payload_hash ~ '^[a-f0-9]{64}$'),
 reason text NOT NULL CHECK(reason ~ '^[A-Z_]{1,100}$'),
 observed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,kind,request_id,reason),
 FOREIGN KEY(tenant_id,store_id,quote_request_id) REFERENCES retail.offline_quote_exception(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,budget_request_id) REFERENCES retail.offline_budget_exception(tenant_id,store_id,request_id),
 CHECK((kind='QUOTE' AND quote_request_id IS NOT NULL AND quote_request_id=request_id AND budget_request_id IS NULL)
 OR (kind='BUDGET' AND budget_request_id IS NOT NULL AND budget_request_id=request_id AND quote_request_id IS NULL))
);
INSERT INTO retail.offline_exception_observation(tenant_id,store_id,kind,request_id,quote_request_id,payload_hash,reason,observed_at)
 SELECT tenant_id,store_id,'QUOTE',request_id,request_id,payload_hash,reason,created_at FROM retail.offline_quote_exception;
INSERT INTO retail.offline_exception_observation(tenant_id,store_id,kind,request_id,budget_request_id,payload_hash,reason,observed_at)
 SELECT e.tenant_id,e.store_id,'BUDGET',e.request_id,e.request_id,i.payload_hash,e.reason,e.created_at FROM retail.offline_budget_exception e JOIN retail.offline_budget_intent i USING(tenant_id,store_id,request_id);
CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.offline_exception_observation FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.offline_exception_observation FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation();

CREATE FUNCTION retail.observe_offline_exception(p_tenant uuid,p_store uuid,p_kind text,p_request uuid,p_digest text,p_result jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
BEGIN
 IF p_result->>'outcome'='PENDING_REVIEW' THEN
  IF ROW(p_result->>'tenantId',p_result->>'storeId',p_result->>'requestId',p_result->>'payloadHash')
   IS DISTINCT FROM ROW(p_tenant::text,p_store::text,p_request::text,p_digest) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OFFLINE_INTENT'; END IF;
  INSERT INTO retail.offline_exception_observation(tenant_id,store_id,kind,request_id,quote_request_id,budget_request_id,payload_hash,reason)
   VALUES(p_tenant,p_store,p_kind,p_request,CASE WHEN p_kind='QUOTE' THEN p_request END,CASE WHEN p_kind='BUDGET' THEN p_request END,p_digest,p_result->>'reason')
   ON CONFLICT DO NOTHING;
 END IF;
 RETURN p_result;
END $$;
CREATE OR REPLACE FUNCTION retail.api_offline_reconcile_trusted(p_hash text,p_payload text,p_digest text,p_total bigint,p_received bigint,p_change bigint,p_proof text)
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
 RETURN retail.observe_offline_exception(a.tenant_id,a.store_id,'QUOTE',l.request_id,p_digest,retail.reconcile_offline_quote(p_hash,p_payload,p_digest,p_total,p_received,p_change,reason));
END $$;
CREATE OR REPLACE FUNCTION retail.api_offline_budget_reconcile_trusted(p_hash text,p_budget uuid,p_payload text,p_digest text,p_total bigint,p_received bigint,p_change bigint,p_proof text)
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
 RETURN retail.observe_offline_exception(a.tenant_id,a.store_id,'BUDGET',req,p_digest,retail.reconcile_offline_budget(p_hash,p_budget,p_payload,p_digest,p_total,p_received,p_change,reason));
END $$;

-- Read-only independent administrative case dossier. The reported amounts are
-- claims from the exact terminal intent, not observed physical cash or a sale.
CREATE FUNCTION retail.api_offline_exception_case(p_hash text,p_kind text,p_request uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;c record;observations jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' OR p_kind IS NULL OR p_kind NOT IN ('QUOTE','BUDGET') OR p_request IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 IF p_kind='QUOTE' THEN
  SELECT e.payload_hash,e.reason,e.total_minor,e.received_minor,e.change_minor,l.shift_id,l.terminal_id,l.cashier_id,
   coalesce(r.action,'PENDING_REVIEW') AS state
   INTO c FROM retail.offline_quote_exception e JOIN retail.offline_sale_lease l USING(tenant_id,store_id,request_id)
   LEFT JOIN retail.offline_sale_resolution r USING(tenant_id,store_id,request_id)
   WHERE e.tenant_id=a.tenant_id AND e.store_id=a.store_id AND e.request_id=p_request;
 ELSE
  SELECT i.payload_hash,e.reason,i.total_minor,i.received_minor,i.change_minor,b.shift_id,b.terminal_id,b.cashier_id,
   coalesce(r.action,'PENDING_REVIEW') AS state
   INTO c FROM retail.offline_budget_exception e JOIN retail.offline_budget_intent i USING(tenant_id,store_id,request_id)
   JOIN retail.offline_budget b ON (b.tenant_id,b.store_id,b.id)=(i.tenant_id,i.store_id,i.budget_id)
   LEFT JOIN retail.offline_budget_resolution r ON (r.tenant_id,r.store_id,r.request_id)=(i.tenant_id,i.store_id,i.request_id)
   WHERE e.tenant_id=a.tenant_id AND e.store_id=a.store_id AND e.request_id=p_request;
 END IF;
 IF NOT FOUND OR c.cashier_id=a.staff_id THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('reason',reason,'observedAt',observed_at) ORDER BY observed_at,reason),'[]'::jsonb) INTO observations
 FROM retail.offline_exception_observation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND kind=p_kind AND request_id=p_request;
 RETURN jsonb_build_object('kind',p_kind,'requestId',p_request,'payloadHash',c.payload_hash,'firstReason',c.reason,'state',c.state,
  'shiftId',c.shift_id,'terminalId',c.terminal_id,'cashierId',c.cashier_id,
  'reportedTotalMinor',c.total_minor::text,'reportedReceivedMinor',c.received_minor::text,'reportedChangeMinor',c.change_minor::text,
  'observations',observations,'physicalEvidenceVerified',false);
END $$;
REVOKE ALL ON FUNCTION retail.observe_offline_exception(uuid,uuid,text,uuid,text,jsonb),retail.api_offline_exception_case(text,text,uuid) FROM PUBLIC;
REVOKE ALL ON TABLE retail.offline_exception_observation FROM PUBLIC;
COMMIT;
