BEGIN;
-- Versioned store/product replenishment policy. No implicit defaults or automatic purchase.
CREATE TABLE retail.replenishment_policy (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,product_id uuid NOT NULL,version bigint NOT NULL CHECK(version>0),
 request_id uuid NOT NULL,actor_id uuid NOT NULL,
 lead_days integer NOT NULL CHECK(lead_days BETWEEN 0 AND 365),
 safety_days integer NOT NULL CHECK(safety_days BETWEEN 0 AND 365),
 shelf_days integer CHECK(shelf_days BETWEEN 1 AND 3650),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,product_id,version),UNIQUE(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,product_id) REFERENCES retail.stock_value(tenant_id,store_id,product_id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.replenishment_policy FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.replenishment_policy FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE FUNCTION retail.api_replenishment_policy(p_hash text,p_request uuid,p_product uuid,p_version bigint,p_lead integer,p_safety integer,p_shelf integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;old retail.admin_command;v bigint;input jsonb;result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_request IS NULL OR p_product IS NULL OR p_version IS NULL OR p_version<0 OR p_lead IS NULL OR p_lead NOT BETWEEN 0 AND 365 OR p_safety IS NULL OR p_safety NOT BETWEEN 0 AND 365 OR (p_shelf IS NOT NULL AND p_shelf NOT BETWEEN 1 AND 3650) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_REPLENISHMENT_POLICY'; END IF;
 input:=jsonb_build_object('productId',p_product,'expectedVersion',p_version::text,'leadDays',p_lead,'safetyDays',p_safety,'shelfDays',p_shelf);
 PERFORM pg_advisory_xact_lock(hashtextextended('supply:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 SELECT * INTO old FROM retail.admin_command WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 IF FOUND THEN
   IF ROW(old.actor_id,old.action,old.input) IS DISTINCT FROM ROW(a.staff_id,'replenishment-policy'::text,input) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
   RETURN old.result;
 END IF;
 PERFORM 1 FROM retail.stock_value WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=p_product FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLY_PRODUCT_UNAVAILABLE'; END IF;
 SELECT coalesce(max(version),0) INTO v FROM retail.replenishment_policy WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=p_product;
 IF v<>p_version THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='STALE_REPLENISHMENT_POLICY'; END IF;
 INSERT INTO retail.replenishment_policy(tenant_id,store_id,product_id,version,request_id,actor_id,lead_days,safety_days,shelf_days)
 VALUES(a.tenant_id,a.store_id,p_product,v+1,p_request,a.staff_id,p_lead,p_safety,p_shelf);
 result:=input-'expectedVersion'||jsonb_build_object('version',(v+1)::text);
 INSERT INTO retail.admin_command(tenant_id,store_id,request_id,actor_id,action,input,result) VALUES(a.tenant_id,a.store_id,p_request,a.staff_id,'replenishment-policy',input,result);
 RETURN result;
END $$;
CREATE FUNCTION retail.api_replenishment(p_hash text,p_from date,p_to date,p_after uuid,p_limit integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;today date:=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date; start_at timestamptz;end_at timestamptz;days integer;result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_from IS NULL OR p_to IS NULL OR p_from>p_to OR p_to>today OR p_to-p_from>365 OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_FINANCE_PERIOD'; END IF;
 start_at:=p_from::timestamp AT TIME ZONE 'America/Bogota';end_at:=(p_to+1)::timestamp AT TIME ZONE 'America/Bogota';days:=p_to-p_from+1;
 WITH page AS (
 SELECT p.id,p.sku,p.name,p.base_unit::text AS unit,v.minimum,v.maximum
 FROM retail.stock_value v JOIN retail.product p ON p.tenant_id=v.tenant_id AND p.id=v.product_id
 WHERE v.tenant_id=a.tenant_id AND v.store_id=a.store_id AND p.active AND (p_after IS NULL OR p.id>p_after) ORDER BY p.id LIMIT p_limit
 ), sales AS (
 SELECT l.product_id,sum(l.quantity) AS qty FROM retail.sale_line l JOIN retail.sale s ON s.tenant_id=l.tenant_id AND s.store_id=l.store_id AND s.id=l.sale_id JOIN page p ON p.id=l.product_id
 WHERE l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND s.created_at>=start_at AND s.created_at<end_at GROUP BY l.product_id
 ), refunds AS (
 SELECT r.product_id,sum(r.quantity) AS qty FROM retail.sale_refund r JOIN page p ON p.id=r.product_id
 WHERE r.tenant_id=a.tenant_id AND r.store_id=a.store_id AND r.created_at>=start_at AND r.created_at<end_at GROUP BY r.product_id
 ), facts AS (
 SELECT p.*,rp.version,rp.lead_days,rp.safety_days,rp.shelf_days,
 coalesce(s.qty,0) AS sold,coalesce(r.qty,0) AS refunded,greatest(coalesce(s.qty,0)-coalesce(r.qty,0),0) AS demand,
 coalesce(l.available,0) AS available,coalesce(l.expired,0) AS expired,coalesce(o.incoming,0) AS incoming
 FROM page p
 LEFT JOIN sales s ON s.product_id=p.id LEFT JOIN refunds r ON r.product_id=p.id
 LEFT JOIN LATERAL (SELECT version,lead_days,safety_days,shelf_days FROM retail.replenishment_policy WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=p.id ORDER BY version DESC LIMIT 1) rp ON true
 LEFT JOIN LATERAL (SELECT sum(remaining-reserved) FILTER(WHERE expires_on IS NULL OR expires_on>=today) AS available,sum(remaining) FILTER(WHERE expires_on<today) AS expired FROM retail.stock_lot WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=p.id) l ON true
 LEFT JOIN LATERAL (SELECT sum(ordered-received) AS incoming FROM retail.purchase_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=p.id) o ON true
 ), targets AS (
 SELECT *,greatest(minimum::numeric,round(demand*(lead_days+safety_days)/days)) AS raw_target,
 CASE WHEN demand>0 THEN round(available*days/demand) ELSE NULL END AS cover_days,
 CASE WHEN shelf_days IS NOT NULL THEN round(demand*shelf_days/days) ELSE NULL END AS shelf_cap
 FROM facts
 ), suggestions AS (
 SELECT *,CASE WHEN version IS NULL THEN NULL ELSE least(maximum::numeric,raw_target) END AS target,
 CASE WHEN version IS NULL THEN NULL ELSE greatest(0,least(maximum::numeric,raw_target,coalesce(shelf_cap,maximum::numeric))-available-incoming) END AS suggestion
 FROM targets
 )
 SELECT jsonb_build_object('from',p_from,'to',p_to,'asOfDay',today,'includesPartialDay',p_to=today,'windowDays',days::text,'basis','NET_EVENT_DATE','items',
 coalesce(jsonb_agg(jsonb_build_object('id',id,'sku',sku,'name',name,'unit',unit,'policyVersion',version::text,'leadDays',lead_days,'safetyDays',safety_days,'shelfDays',shelf_days,'soldQuantity',sold::text,'returnedQuantity',refunded::text,'netDemand',demand::text,'availableQuantity',available::text,'expiredQuantity',expired::text,'incomingQuantity',incoming::text,'minimum',minimum::text,'maximum',maximum::text,'daysOfStock',cover_days::text,'targetQuantity',target::text,'suggestedOrderQuantity',suggestion::text,'status',CASE WHEN version IS NULL THEN 'POLICY_REQUIRED' WHEN demand=0 THEN 'NO_NET_DEMAND' ELSE 'OBSERVED' END,'cappedByMaxStock',version IS NOT NULL AND raw_target>maximum,'cappedByShelfLife',version IS NOT NULL AND shelf_cap IS NOT NULL AND shelf_cap<least(maximum::numeric,raw_target)) ORDER BY id),'[]'::jsonb))
 INTO result FROM suggestions;
 RETURN result;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
