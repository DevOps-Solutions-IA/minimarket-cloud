-- Separate trusted adapter role. No HTTP client or POS login may inherit it.
DO $$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='retail_payment_verifier' AND NOT (rolcanlogin OR rolsuper OR rolbypassrls OR rolcreaterole OR rolcreatedb OR rolreplication)) THEN
  RAISE EXCEPTION 'INVALID_PAYMENT_VERIFIER_ROLE';
 END IF;
 IF pg_has_role('retail_api_runtime','retail_payment_verifier','MEMBER') OR pg_has_role('retail_payment_verifier','retail_api_runtime','MEMBER') THEN
  RAISE EXCEPTION 'PAYMENT_ROLE_SEPARATION_REQUIRED';
 END IF;
END $$;
GRANT USAGE ON SCHEMA retail TO retail_payment_verifier;
GRANT EXECUTE ON FUNCTION retail.record_payment_confirmation(uuid,uuid,uuid,uuid,uuid,text,text,text,bigint,text,text,timestamptz) TO retail_payment_verifier;
GRANT EXECUTE ON FUNCTION retail.record_unapplied_reversal(uuid,uuid,uuid,text,text,timestamptz) TO retail_payment_verifier;
GRANT EXECUTE ON FUNCTION retail.record_completed_refund(uuid,uuid,uuid,uuid,bigint,text,text,timestamptz) TO retail_payment_verifier;
GRANT EXECUTE ON FUNCTION retail.record_partial_refund(uuid,uuid,uuid,uuid,uuid,bigint,text,text,timestamptz) TO retail_payment_verifier;
