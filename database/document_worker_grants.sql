-- Separate non-login role; assign one isolated service login and explicit scope per store.
DO $$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='retail_document_worker' AND NOT (rolcanlogin OR rolsuper OR rolbypassrls OR rolcreaterole OR rolcreatedb OR rolreplication)) OR pg_has_role('retail_api_runtime','retail_document_worker','MEMBER') OR pg_has_role('retail_payment_verifier','retail_document_worker','MEMBER') THEN RAISE EXCEPTION 'INVALID_DOCUMENT_WORKER_ROLE'; END IF;
END $$;
GRANT USAGE ON SCHEMA retail TO retail_document_worker;
GRANT EXECUTE ON FUNCTION retail.claim_document_delivery(uuid,uuid,uuid),retail.finish_document_delivery(uuid,uuid,uuid,uuid,text,text,text) TO retail_document_worker;
GRANT EXECUTE ON FUNCTION retail.authorize_document_dispatch(uuid,uuid,uuid,uuid) TO retail_document_worker;
