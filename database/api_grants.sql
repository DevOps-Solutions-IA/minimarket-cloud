-- Run as a trusted schema owner in a target database, after creating a NOLOGIN
-- retail_api_runtime role. Assign a separate restricted login to that role.
-- Never grant low-level stock or cash functions, credential tables or raw DML.
DO $$
BEGIN
  IF NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='retail_api_runtime' AND NOT (rolcanlogin OR rolsuper OR rolbypassrls OR rolcreaterole OR rolcreatedb OR rolreplication)) THEN
    RAISE EXCEPTION 'INVALID_API_RUNTIME_ROLE';
  END IF;
  IF EXISTS(SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace JOIN pg_roles r ON r.oid=p.proowner WHERE n.nspname='retail' AND p.prosecdef AND (r.rolsuper OR r.rolcanlogin OR r.rolbypassrls OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication)) THEN
    RAISE EXCEPTION 'INVALID_SECURITY_DEFINER_OWNER';
  END IF;
END $$;
GRANT USAGE ON SCHEMA retail TO retail_api_runtime;
GRANT EXECUTE ON FUNCTION retail.auth_lookup(uuid,uuid,text),retail.auth_issue(uuid,uuid,uuid,bigint,retail.staff_role,text,bigint),retail.auth_identity(text),retail.auth_revoke(text),retail.api_catalog(text,uuid,integer),retail.api_open(text,uuid,uuid,bigint),retail.api_checkout(text,uuid,uuid,jsonb,bigint),retail.api_close(text,uuid,uuid,bigint),retail.api_cash_movement(text,uuid,uuid,retail.cash_kind,bigint,text) TO retail_api_runtime;

GRANT EXECUTE ON FUNCTION retail.api_supply_command(text,uuid,text,jsonb),retail.api_supply_report(text,uuid),retail.api_purchase_report(text,uuid) TO retail_api_runtime;

GRANT EXECUTE ON FUNCTION retail.api_reconcile_command(text,uuid,text,jsonb),retail.api_liability(text,uuid),retail.api_finance_period(text,date,date) TO retail_api_runtime;

GRANT EXECUTE ON FUNCTION retail.api_cart_command(text,uuid,text,jsonb),retail.api_cart_list(text,uuid),retail.expire_one_cart() TO retail_api_runtime;

GRANT EXECUTE ON FUNCTION retail.api_cash_daily(text,date) TO retail_api_runtime;

GRANT EXECUTE ON FUNCTION retail.api_checkout_mixed(text,uuid,uuid,jsonb,bigint,jsonb),retail.api_payment_daily(text,date) TO retail_api_runtime;

GRANT EXECUTE ON FUNCTION retail.api_cancel_sale(text,uuid,uuid,uuid,text),retail.api_finalize_day(text,uuid,date),retail.api_get_final_day(text,date),retail.api_staff_manage(text,uuid,text,uuid,text,text,bigint,text),retail.api_staff_list(text,uuid,integer),retail.api_analytics(text,date,date,integer) TO retail_api_runtime;
GRANT EXECUTE ON FUNCTION retail.api_recovery_issue(text,text),retail.api_recovery_target(uuid,uuid,text,text),retail.api_recovery_complete(uuid,uuid,text,text,text,text,bigint) TO retail_api_runtime;

GRANT EXECUTE ON FUNCTION retail.api_refund_mixed(text,uuid,text,jsonb),retail.api_reconcile_day(text,uuid,date,text),retail.api_day_revisions(text,date,bigint,integer),retail.scan_one_alert_store(),retail.api_refresh_alerts(text),retail.api_alert_history(text,bigint,integer) TO retail_api_runtime;

GRANT EXECUTE ON FUNCTION retail.api_replenishment_policy(text,uuid,uuid,bigint,integer,integer,integer),retail.api_replenishment(text,date,date,uuid,integer) TO retail_api_runtime;

GRANT EXECUTE ON FUNCTION retail.api_closure_report(text,text,uuid) TO retail_api_runtime;

GRANT EXECUTE ON FUNCTION retail.api_delivery_target(text,uuid,bigint,text,boolean) TO retail_api_runtime;

GRANT EXECUTE ON FUNCTION retail.api_offline_abandon(text,uuid,text,boolean) TO retail_api_runtime;

GRANT EXECUTE ON FUNCTION retail.api_discount_authorize(text,uuid,uuid,jsonb,text),retail.api_sale_receipt(text,uuid),retail.api_weight_label(text,text),retail.api_operating_result(text,date,date) TO retail_api_runtime;

GRANT EXECUTE ON FUNCTION retail.api_operational_status(text) TO retail_api_runtime;


GRANT EXECUTE ON FUNCTION retail.record_worker_incident(uuid,uuid,text,text,text,integer) TO retail_api_runtime;
GRANT EXECUTE ON FUNCTION retail.api_offline_budget_review(text,uuid,text,text,boolean),retail.api_offline_budget_return(text,uuid,text,boolean),retail.api_offline_budget_status(text,uuid,uuid) TO retail_api_runtime;
GRANT EXECUTE ON FUNCTION retail.api_offline_reserve_trusted(text,uuid,uuid,uuid,jsonb,integer,text),retail.api_offline_reserve_batch_trusted(text,uuid,uuid,uuid,jsonb,integer,text),retail.api_offline_budget_reserve_trusted(text,uuid,uuid,uuid,jsonb,integer,text),retail.api_offline_reconcile_trusted(text,text,text,bigint,bigint,bigint,text),retail.api_offline_budget_reconcile_trusted(text,uuid,text,text,bigint,bigint,bigint,text),retail.api_offline_quote_review(text,uuid,text,text,boolean),retail.api_offline_quote_status(text,uuid),retail.api_offline_terminal_enroll(text,uuid,uuid,text,text),retail.api_offline_terminal_revoke(text,uuid,text),retail.api_offline_terminal_status(text,uuid),retail.api_offline_terminal_recover(text,text,uuid,uuid,text,text,boolean) TO retail_api_runtime;
GRANT EXECUTE ON FUNCTION retail.api_offline_exception_case(text,text,uuid) TO retail_api_runtime;
GRANT EXECUTE ON FUNCTION retail.api_offline_historical_price_approve(text,text,uuid,text,text,bigint,text,boolean) TO retail_api_runtime;

-- B02: admission only; no raw bucket reads, writes, time or limit override.
GRANT EXECUTE ON FUNCTION retail.auth_rate_admit(text,text,text) TO retail_api_runtime;

-- P02: scoped read-only commercial controls, no raw ledger access.
GRANT EXECUTE ON FUNCTION retail.api_catalog_import_preview(text,jsonb),retail.api_weight_quote(text,uuid,bigint,bigint,bigint,bigint,boolean),retail.api_stock_audit(text,uuid) TO retail_api_runtime;

-- B03/B07 online promotions; internal rule selector, raw ledger and controlled checkout remain private.
GRANT EXECUTE ON FUNCTION retail.api_promotion_create(text,uuid,uuid,integer,bigint,integer,timestamptz,timestamptz,text),retail.api_promotion_revoke(text,uuid,uuid,text),retail.api_promotion_list(text,uuid,uuid,integer),retail.api_promotion_quote(text,uuid,jsonb),retail.api_sale_promotion_evidence(text,uuid),retail.api_checkout_online(text,uuid,uuid,jsonb,bigint,text),retail.api_checkout_mixed_online(text,uuid,uuid,jsonb,bigint,jsonb,text) TO retail_api_runtime;
