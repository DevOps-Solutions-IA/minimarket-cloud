BEGIN;
CREATE FUNCTION retail.api_operational_status(p_hash text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; at_time timestamptz:=clock_timestamp(); q record;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 -- Count only the authenticated store; never return a recipient or provider reference.
 WITH jobs AS (
  SELECT count(*) FILTER(WHERE status='PENDING') AS pending,count(*) FILTER(WHERE status='RETRY') AS retry,
   count(*) FILTER(WHERE status='FAILED') AS failed,count(*) FILTER(WHERE status='UNCERTAIN') AS uncertain,
   count(*) FILTER(WHERE status='CLAIMED' AND lease_until<=at_time) AS stale,
   count(*) FILTER(WHERE status IN('PENDING','RETRY') AND next_at<=at_time-interval '5 minutes') AS overdue
  FROM retail.document_delivery_job WHERE tenant_id=a.tenant_id AND store_id=a.store_id
 ), carts AS (
  SELECT count(*) AS held,count(*) FILTER(WHERE sc.expires_at<=at_time-interval '10 seconds' AND l.request_id IS NULL) AS stale
  FROM retail.suspended_cart sc LEFT JOIN retail.offline_sale_lease l ON l.tenant_id=sc.tenant_id AND l.store_id=sc.store_id AND l.request_id=sc.id
  WHERE sc.tenant_id=a.tenant_id AND sc.store_id=a.store_id AND sc.status='HELD'
 ), offline AS (
  SELECT count(*) AS expired FROM retail.offline_sale_lease l WHERE l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND l.expires_at<=at_time
   AND NOT EXISTS(SELECT 1 FROM retail.offline_sale_resolution r WHERE r.tenant_id=l.tenant_id AND r.store_id=l.store_id AND r.request_id=l.request_id)
 )
 SELECT jsonb_build_object('asOf',at_time,'delivery',jsonb_build_object('pending',j.pending::text,'retry',j.retry::text,'failed',j.failed::text,'uncertain',j.uncertain::text,'staleClaimed',j.stale::text,'overdue',j.overdue::text),'cart',jsonb_build_object('held',carts.held::text,'staleHeld',carts.stale::text),'expiredOffline',offline.expired::text,
 'alerts',to_jsonb(array_remove(ARRAY[CASE WHEN j.failed>0 THEN 'DELIVERY_FAILED' END,CASE WHEN j.uncertain>0 THEN 'DELIVERY_UNCERTAIN' END,CASE WHEN j.stale>0 THEN 'DELIVERY_STALE_CLAIM' END,CASE WHEN j.overdue>0 THEN 'DELIVERY_OVERDUE' END,CASE WHEN carts.stale>0 THEN 'CART_EXPIRY_OVERDUE' END,CASE WHEN offline.expired>0 THEN 'OFFLINE_RESOLUTION_REQUIRED' END],NULL))) AS result
 INTO q FROM jobs j CROSS JOIN carts CROSS JOIN offline;
 RETURN q.result;
END $$;
REVOKE ALL ON FUNCTION retail.api_operational_status(text) FROM PUBLIC;
COMMIT;
