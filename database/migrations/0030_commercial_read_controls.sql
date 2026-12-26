-- P02: advisory catalog preview, exact scale quote and scoped stock reconciliation.
-- No table writes, fiscal assumptions, permission expansion to raw data or historical rewrites.
BEGIN;
CREATE INDEX stock_valuation_product_audit ON retail.stock_valuation(tenant_id,store_id,product_id);
CREATE INDEX stock_lot_product_audit ON retail.stock_lot(tenant_id,store_id,product_id);
CREATE FUNCTION retail.api_catalog_import_preview(p_hash text,p_rows jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SUPPLY_ADMIN_REQUIRED'; END IF;
 IF jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows)>50 THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLY_COMMAND';
 END IF;
 WITH rows AS MATERIALIZED (
  SELECT (x->>'rowNumber')::integer AS n,(x->>'productId')::uuid AS pid,(x->>'categoryId')::uuid AS cid,
   x->>'sku' AS sku,(x->>'minimum')::bigint AS min_qty,(x->>'maximum')::bigint AS max_qty,x->'codes' AS codes
  FROM jsonb_array_elements(p_rows) x
 ), codes AS MATERIALIZED (
  SELECT r.n,c->>'code' AS code FROM rows r CROSS JOIN LATERAL jsonb_array_elements(r.codes) c
 ), errors AS (
  SELECT r.n,array_remove(ARRAY[
   CASE WHEN r.min_qty>r.max_qty THEN 'THRESHOLD_ORDER' END,
   CASE WHEN (SELECT count(*) FROM rows t WHERE t.pid=r.pid)>1 THEN 'DUPLICATE_PRODUCT_ID' END,
   CASE WHEN (SELECT count(*) FROM rows t WHERE t.sku=r.sku)>1 THEN 'DUPLICATE_SKU' END,
   CASE WHEN EXISTS(SELECT 1 FROM codes c WHERE c.n=r.n AND (SELECT count(*) FROM codes t WHERE t.code=c.code)>1) THEN 'DUPLICATE_CODE' END,
   CASE WHEN NOT EXISTS(SELECT 1 FROM retail.category c WHERE c.tenant_id=a.tenant_id AND c.id=r.cid) THEN 'CATEGORY_UNAVAILABLE' END,
   CASE WHEN EXISTS(SELECT 1 FROM retail.product p WHERE p.tenant_id=a.tenant_id AND p.id=r.pid) THEN 'PRODUCT_ID_EXISTS' END,
   CASE WHEN EXISTS(SELECT 1 FROM retail.product p WHERE p.tenant_id=a.tenant_id AND p.sku=r.sku) THEN 'SKU_EXISTS' END,
   CASE WHEN EXISTS(SELECT 1 FROM codes c JOIN retail.product_code pc ON pc.tenant_id=a.tenant_id AND pc.code=c.code WHERE c.n=r.n) THEN 'CODE_EXISTS' END
  ],NULL) AS problems FROM rows r
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('rowNumber',n,'errors',to_jsonb(problems)) ORDER BY n),'[]'::jsonb) INTO result FROM errors;
 RETURN result;
END $$;
-- Meter readings are untrusted numeric inputs, never proof of physical device authenticity.
-- Server price and exact half-up arithmetic match checkout; quote is not a reservation.
CREATE FUNCTION retail.api_weight_quote(p_hash text,p_product uuid,p_version bigint,p_gross bigint,p_tare bigint,p_resolution bigint,p_stable boolean)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; item record; net bigint; total bigint;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_product IS NULL OR p_version IS NULL OR p_version<=0 OR p_gross IS NULL OR p_tare IS NULL OR p_resolution IS NULL
   OR p_stable IS DISTINCT FROM true OR p_resolution<=0 OR p_tare<0 OR p_gross<=p_tare THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_WEIGHT_READING';
 END IF;
 IF mod(p_gross,p_resolution)<>0 OR mod(p_tare,p_resolution)<>0 THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_WEIGHT_READING';
 END IF;
 SELECT c.version,pp.price_minor INTO item FROM retail.product p
 JOIN retail.current_price c ON c.tenant_id=p.tenant_id AND c.product_id=p.id AND c.store_id=a.store_id
 JOIN retail.product_price pp ON pp.tenant_id=c.tenant_id AND pp.store_id=c.store_id AND pp.product_id=c.product_id AND pp.version=c.version
 WHERE p.tenant_id=a.tenant_id AND p.id=p_product AND p.active AND p.base_unit='GRAM';
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='PRICE_UNAVAILABLE'; END IF;
 IF item.version<>p_version THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='STALE_PRICE'; END IF;
 net:=p_gross-p_tare; total:=retail.round_cost(item.price_minor::numeric*net,1000);
 RETURN jsonb_build_object('productId',p_product,'quantity',net::text,'priceVersion',item.version::text,'priceMinor',item.price_minor::text,'totalMinor',total::text,'basis','UNVERIFIED_SCALE_READING','reserved',false);
END $$;
-- Snapshot, one scoped product. Reconstruct physical/reserved ledger and present valuation
-- independently from opening evidence + signed valuation deltas. No arbitrary reconciliation write.
CREATE FUNCTION retail.api_stock_audit(p_hash text,p_product uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;b retail.stock_balance;v retail.stock_value; has_value boolean;
 ledger_qty numeric;ledger_reserved numeric; movements bigint;chain_ok boolean;
 opening_qty numeric:=0;opening_cost numeric:=0;opening_version bigint:=0;opening_count integer;
 lot_qty numeric;lot_reserved numeric;origins_missing bigint;valuation_qty numeric;valuation_cost numeric;
 valuation_count bigint;valuation_bad bigint;value_chain_ok boolean;physical_ok boolean;value_ok boolean;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SUPPLY_ADMIN_REQUIRED'; END IF;
 SELECT * INTO b FROM retail.stock_balance WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=p_product;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLY_PRODUCT_UNAVAILABLE'; END IF;
 SELECT coalesce(sum(m.physical_delta),0),coalesce(sum(m.reserved_delta),0),count(*),
  coalesce(bool_and(m.physical_after=m.running_qty AND m.reserved_after=m.running_reserved AND m.balance_version=m.rn),true)
 INTO ledger_qty,ledger_reserved,movements,chain_ok
 FROM (SELECT physical_delta,reserved_delta,physical_after,reserved_after,balance_version,
  sum(physical_delta) OVER w AS running_qty,sum(reserved_delta) OVER w AS running_reserved,row_number() OVER w AS rn
  FROM retail.stock_movement WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=p_product
  WINDOW w AS (ORDER BY balance_version ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)) m;
 physical_ok:=chain_ok AND b.on_hand=ledger_qty AND b.reserved=ledger_reserved AND b.version=movements;
 SELECT * INTO v FROM retail.stock_value WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=p_product;
 has_value:=FOUND;
 IF has_value THEN
  SELECT coalesce(sum(o.quantity),0),coalesce(sum(o.cost_minor),0),coalesce(max(o.observed_version),0),count(*)::integer
   INTO opening_qty,opening_cost,opening_version,opening_count FROM (
    SELECT quantity,cost_minor,observed_version FROM retail.legacy_stock_opening WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=p_product
    UNION ALL SELECT quantity,cost_minor,observed_version FROM retail.legacy_opening_group WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=p_product
   ) o;
  SELECT coalesce(sum(l.remaining),0),coalesce(sum(l.reserved),0),count(*) FILTER(WHERE o.id IS NULL)
   INTO lot_qty,lot_reserved,origins_missing FROM retail.stock_lot l
   LEFT JOIN retail.stock_lot_origin o ON o.tenant_id=l.tenant_id AND o.store_id=l.store_id AND o.id=l.id AND o.product_id=l.product_id
   WHERE l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND l.product_id=p_product;
  SELECT coalesce(sum(q.quantity_delta),0)+opening_qty,coalesce(sum(q.cost_delta),0)+opening_cost,count(*),
   count(*) FILTER(WHERE q.quantity_delta<>q.physical_delta OR q.balance_version<=opening_version),
   coalesce(bool_and(q.value_after=opening_cost+q.running_cost),true)
   INTO valuation_qty,valuation_cost,valuation_count,valuation_bad,value_chain_ok
  FROM (SELECT sv.quantity_delta,sv.cost_delta,sv.value_after,m.physical_delta,m.balance_version,
    sum(sv.cost_delta) OVER(ORDER BY m.balance_version ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS running_cost
   FROM retail.stock_valuation sv JOIN retail.stock_movement m ON m.tenant_id=sv.tenant_id AND m.store_id=sv.store_id AND m.request_id=sv.request_id AND m.product_id=sv.product_id
   WHERE sv.tenant_id=a.tenant_id AND sv.store_id=a.store_id AND sv.product_id=p_product) q;
  -- For explicit legacy openings check all subsequent nonzero physical movements have valuation.
  -- A zero-balance track may follow unvalued historical movements; do not retroactively value them.
  IF opening_count=1 AND EXISTS(SELECT 1 FROM retail.stock_movement m
   WHERE m.tenant_id=a.tenant_id AND m.store_id=a.store_id AND m.product_id=p_product AND m.balance_version>opening_version AND m.physical_delta<>0
   AND NOT EXISTS(SELECT 1 FROM retail.stock_valuation sv WHERE sv.tenant_id=m.tenant_id AND sv.store_id=m.store_id AND sv.request_id=m.request_id AND sv.product_id=m.product_id)) THEN
   valuation_bad:=valuation_bad+1;
  END IF;
  value_ok:=opening_count<=1 AND origins_missing=0 AND valuation_bad=0 AND value_chain_ok
   AND v.quantity=b.on_hand AND lot_qty=b.on_hand AND lot_reserved=b.reserved
   AND valuation_qty=v.quantity AND valuation_cost=v.value_minor;
 END IF;
 RETURN jsonb_build_object('productId',b.product_id,'basis','LEDGER_SNAPSHOT','physicalQuantity',b.on_hand::text,'reservedQuantity',b.reserved::text,
  'stockVersion',b.version::text,'movementCount',movements::text,'ledgerPhysical',ledger_qty::text,'ledgerReserved',ledger_reserved::text,
  'physicalReconciled',physical_ok,'valuationKnown',has_value,'lotQuantity',lot_qty::text,'lotReserved',lot_reserved::text,
  'openingQuantity',CASE WHEN has_value THEN opening_qty::text END,'openingCostMinor',CASE WHEN has_value THEN opening_cost::text END,
  'valuationQuantity',valuation_qty::text,'expectedValueMinor',valuation_cost::text,'actualValueMinor',CASE WHEN has_value THEN v.value_minor::text END,
  'valuationReconciled',value_ok,'status',CASE WHEN NOT physical_ok OR (has_value AND NOT value_ok) THEN 'DIVERGED' WHEN NOT has_value THEN 'PHYSICAL_ONLY_UNVALUED' ELSE 'RECONCILED' END);
END $$;
REVOKE ALL ON FUNCTION retail.api_catalog_import_preview(text,jsonb),retail.api_weight_quote(text,uuid,bigint,bigint,bigint,bigint,boolean),retail.api_stock_audit(text,uuid) FROM PUBLIC;
COMMIT;
