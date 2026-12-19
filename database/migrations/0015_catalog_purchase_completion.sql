BEGIN;
CREATE TABLE retail.purchase_cancellation (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,order_id uuid NOT NULL,
 request_id uuid NOT NULL,actor_id uuid NOT NULL,reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,order_id),UNIQUE(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,order_id) REFERENCES retail.purchase_order(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.purchase_cancellation FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.purchase_cancellation FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE OR REPLACE FUNCTION retail.api_supply_command(p_hash text,p_request uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; old retail.admin_command; result jsonb; pid uuid; oid uuid; sid uuid; cid uuid;
 b retail.stock_balance; pl retail.purchase_line; unit retail.base_unit; ver bigint; qty bigint;
 price bigint; cost bigint; expiry date; line jsonb; active_product boolean; imported jsonb:='[]'::jsonb; code_row jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SUPPLY_ADMIN_REQUIRED'; END IF;
 IF p_request IS NULL OR p_action IS NULL OR p_input IS NULL OR jsonb_typeof(p_input)<>'object' THEN
   RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLY_COMMAND';
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('supply:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 SELECT * INTO old FROM retail.admin_command WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 IF FOUND THEN
   IF ROW(old.actor_id,old.action,old.input) IS DISTINCT FROM ROW(a.staff_id,p_action,p_input) THEN
     RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT';
   END IF; RETURN old.result;
 END IF;
 CASE p_action
 WHEN 'catalog-import' THEN
   IF jsonb_typeof(p_input->'rows') IS DISTINCT FROM 'array' OR jsonb_array_length(p_input->'rows') NOT BETWEEN 1 AND 50 THEN
     RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLY_COMMAND';
   END IF;
   -- A single transaction; no opening stock is invented by import.
   FOR line IN SELECT value FROM jsonb_array_elements(p_input->'rows') ORDER BY value->>'sku' LOOP
    IF jsonb_typeof(line) IS DISTINCT FROM 'object'
    OR NOT (line ?& ARRAY['productId','categoryId','sku','name','unit','priceMinor','minimum','maximum','codes'])
    OR (line-ARRAY['productId','categoryId','sku','name','unit','priceMinor','minimum','maximum','codes'])<>'{}'::jsonb
    OR jsonb_typeof(line->'codes') IS DISTINCT FROM 'array' OR jsonb_array_length(line->'codes')>5
    THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLY_COMMAND'; END IF;
    pid:=(line->>'productId')::uuid;cid:=(line->>'categoryId')::uuid;
    INSERT INTO retail.product(tenant_id,id,sku,name,base_unit,category_id)
      VALUES(a.tenant_id,pid,line->>'sku',line->>'name',(line->>'unit')::retail.base_unit,cid);
    INSERT INTO retail.product_price(tenant_id,store_id,product_id,version,price_minor)
      VALUES(a.tenant_id,a.store_id,pid,1,(line->>'priceMinor')::bigint);
    INSERT INTO retail.current_price VALUES(a.tenant_id,a.store_id,pid,1);
    INSERT INTO retail.stock_balance(tenant_id,store_id,product_id) VALUES(a.tenant_id,a.store_id,pid);
    INSERT INTO retail.stock_value(tenant_id,store_id,product_id,minimum,maximum)
      VALUES(a.tenant_id,a.store_id,pid,(line->>'minimum')::bigint,(line->>'maximum')::bigint);
    FOR code_row IN SELECT value FROM jsonb_array_elements(line->'codes') ORDER BY value->>'code' LOOP
      INSERT INTO retail.product_code VALUES(a.tenant_id,pid,code_row->>'code',code_row->>'kind');
    END LOOP;
    imported:=imported||jsonb_build_array(pid);
   END LOOP;
   result:=jsonb_build_object('id',p_request,'importedIds',imported);
 WHEN 'cancel-pending-purchase' THEN
   oid:=(p_input->>'orderId')::uuid;
   -- Serialize against every line receipt in stable order.
   PERFORM 1 FROM retail.purchase_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid ORDER BY product_id FOR UPDATE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PURCHASE_UNAVAILABLE'; END IF;
   IF EXISTS(SELECT 1 FROM retail.purchase_cancellation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid)
   OR NOT EXISTS(SELECT 1 FROM retail.purchase_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid AND received<ordered) THEN
     RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='PURCHASE_NOT_CANCELLABLE';
   END IF;
   INSERT INTO retail.purchase_cancellation(tenant_id,store_id,order_id,request_id,actor_id,reason)
     VALUES(a.tenant_id,a.store_id,oid,p_request,a.staff_id,p_input->>'reason');
   result:=jsonb_build_object('id',oid,'status','CANCELLED_PENDING');
 WHEN 'category' THEN
   INSERT INTO retail.category VALUES(a.tenant_id,p_request,p_input->>'name');
   result:=jsonb_build_object('id',p_request);
 WHEN 'supplier' THEN
   INSERT INTO retail.supplier(tenant_id,id,name) VALUES(a.tenant_id,p_request,p_input->>'name');
   result:=jsonb_build_object('id',p_request);
 WHEN 'product' THEN
   cid:=(p_input->>'categoryId')::uuid;
   INSERT INTO retail.product(tenant_id,id,sku,name,base_unit,category_id)
   VALUES(a.tenant_id,p_request,p_input->>'sku',p_input->>'name',(p_input->>'unit')::retail.base_unit,cid);
   result:=jsonb_build_object('id',p_request);
 WHEN 'product-update' THEN
   pid:=(p_input->>'productId')::uuid;cid:=(p_input->>'categoryId')::uuid;
   UPDATE retail.product SET name=p_input->>'name',category_id=cid,active=(p_input->>'active')::boolean WHERE tenant_id=a.tenant_id AND id=pid;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLY_PRODUCT_UNAVAILABLE'; END IF;
   result:=jsonb_build_object('id',pid);
 WHEN 'code' THEN
   pid:=(p_input->>'productId')::uuid;
   INSERT INTO retail.product_code VALUES(a.tenant_id,pid,p_input->>'code',p_input->>'kind');
   result:=jsonb_build_object('id',pid);
 WHEN 'price' THEN
   pid:=(p_input->>'productId')::uuid; price:=(p_input->>'priceMinor')::bigint;
   SELECT active INTO active_product FROM retail.product WHERE tenant_id=a.tenant_id AND id=pid FOR UPDATE;
   IF NOT FOUND OR NOT active_product THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLY_PRODUCT_UNAVAILABLE'; END IF;
   SELECT version INTO ver FROM retail.current_price WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid;
   ver:=coalesce(ver,0);
   IF ver IS DISTINCT FROM (p_input->>'expectedVersion')::bigint THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='STALE_PRICE'; END IF;
   ver:=ver+1;
   INSERT INTO retail.product_price(tenant_id,store_id,product_id,version,price_minor) VALUES(a.tenant_id,a.store_id,pid,ver,price);
   INSERT INTO retail.current_price VALUES(a.tenant_id,a.store_id,pid,ver)
    ON CONFLICT(tenant_id,store_id,product_id) DO UPDATE SET version=EXCLUDED.version;
   result:=jsonb_build_object('id',pid,'version',ver::text,'priceMinor',price::text);
 WHEN 'track' THEN
   pid:=(p_input->>'productId')::uuid;
   INSERT INTO retail.stock_balance(tenant_id,store_id,product_id) VALUES(a.tenant_id,a.store_id,pid) ON CONFLICT DO NOTHING;
   SELECT * INTO STRICT b FROM retail.stock_balance WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid FOR UPDATE;
   IF b.on_hand<>0 OR b.reserved<>0 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='LEGACY_STOCK_RECONCILIATION_REQUIRED'; END IF;
   INSERT INTO retail.stock_value(tenant_id,store_id,product_id,minimum,maximum)
   VALUES(a.tenant_id,a.store_id,pid,(p_input->>'minimum')::bigint,(p_input->>'maximum')::bigint);
   result:=jsonb_build_object('id',pid);
 WHEN 'order' THEN
   sid:=(p_input->>'supplierId')::uuid;
   PERFORM 1 FROM retail.supplier WHERE tenant_id=a.tenant_id AND id=sid AND active FOR SHARE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLIER_UNAVAILABLE'; END IF;
   IF jsonb_typeof(p_input->'lines') IS DISTINCT FROM 'array' OR jsonb_array_length(p_input->'lines') NOT BETWEEN 1 AND 50 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLY_COMMAND';
   END IF;
   INSERT INTO retail.purchase_order(tenant_id,store_id,id,supplier_id,actor_id) VALUES(a.tenant_id,a.store_id,p_request,sid,a.staff_id);
   FOR line IN SELECT value FROM jsonb_array_elements(p_input->'lines') LOOP
    pid:=(line->>'productId')::uuid;
    SELECT base_unit INTO unit FROM retail.product WHERE tenant_id=a.tenant_id AND id=pid AND active FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLY_PRODUCT_UNAVAILABLE'; END IF;
    -- Reject orders whose full line cost cannot fit before any receipt is made.
    PERFORM retail.round_cost((line->>'unitCostMinor')::numeric*(line->>'quantity')::bigint,CASE WHEN unit='GRAM' THEN 1000 ELSE 1 END);
    INSERT INTO retail.purchase_line(tenant_id,store_id,order_id,product_id,ordered,unit_cost_minor)
    VALUES(a.tenant_id,a.store_id,p_request,pid,(line->>'quantity')::bigint,(line->>'unitCostMinor')::bigint);
   END LOOP;
   result:=jsonb_build_object('id',p_request);
 WHEN 'receive' THEN
   oid:=(p_input->>'orderId')::uuid;pid:=(p_input->>'productId')::uuid;qty:=(p_input->>'quantity')::bigint;
   expiry:=(p_input->>'expiresOn')::date;
   IF qty IS NULL OR qty<=0 OR (expiry IS NOT NULL AND expiry<(clock_timestamp() AT TIME ZONE 'America/Bogota')::date) THEN
     RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_RECEIPT';
   END IF;
   SELECT * INTO pl FROM retail.purchase_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid AND product_id=pid FOR UPDATE;
   IF NOT FOUND OR qty>pl.ordered-pl.received THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='RECEIPT_EXCEEDS_ORDER'; END IF;
   IF EXISTS(SELECT 1 FROM retail.purchase_cancellation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid) THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='PURCHASE_NOT_CANCELLABLE';
   END IF;
   SELECT base_unit INTO STRICT unit FROM retail.product WHERE tenant_id=a.tenant_id AND id=pid;
   -- Cumulative rounding prevents partial receipts from changing total cost.
   cost:=retail.round_cost(pl.unit_cost_minor::numeric*(pl.received+qty),CASE WHEN unit='GRAM' THEN 1000 ELSE 1 END)-pl.received_cost_minor;
   INSERT INTO retail.purchase_receipt(tenant_id,store_id,id,order_id,product_id,actor_id,quantity,cost_minor,batch,expires_on)
   VALUES(a.tenant_id,a.store_id,p_request,oid,pid,a.staff_id,qty,cost,p_input->>'batch',expiry);
   PERFORM retail.apply_stock_movement(a.tenant_id,a.store_id,pid,p_request,a.staff_id,'RECEIVE',qty,'purchase:'||oid);
   PERFORM 1 FROM retail.stock_valuation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request AND product_id=pid AND quantity_delta=qty AND cost_delta=cost;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
   UPDATE retail.purchase_line SET received=received+qty,received_cost_minor=received_cost_minor+cost
    WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid AND product_id=pid;
   result:=jsonb_build_object('id',p_request,'quantity',qty::text,'costMinor',cost::text,'remaining',(pl.ordered-pl.received-qty)::text);
 WHEN 'waste' THEN
   pid:=(p_input->>'productId')::uuid;qty:=(p_input->>'quantity')::bigint;
   PERFORM 1 FROM retail.stock_value WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLY_PRODUCT_UNAVAILABLE'; END IF;
   PERFORM retail.apply_stock_movement(a.tenant_id,a.store_id,pid,p_request,a.staff_id,'WASTE',qty,p_input->>'reason');
   SELECT jsonb_build_object('id',request_id,'costMinor',(-cost_delta)::text) INTO STRICT result FROM retail.stock_valuation
   WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 ELSE RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLY_COMMAND';
 END CASE;
 INSERT INTO retail.admin_command(tenant_id,store_id,request_id,actor_id,action,input,result)
 VALUES(a.tenant_id,a.store_id,p_request,a.staff_id,p_action,p_input,result);
 RETURN result;
END $$;
CREATE OR REPLACE FUNCTION retail.api_purchase_report(p_hash text,p_order uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SUPPLY_ADMIN_REQUIRED'; END IF;
 SELECT jsonb_build_object('id',o.id,'supplierId',o.supplier_id,
 'status',CASE WHEN bool_or(c.order_id IS NOT NULL) THEN 'CANCELLED_PENDING' WHEN bool_and(l.received=l.ordered) THEN 'RECEIVED' WHEN bool_or(l.received>0) THEN 'PARTIAL' ELSE 'OPEN' END,
 'receivedCostMinor',sum(l.received_cost_minor)::text,
 'lines',jsonb_agg(jsonb_build_object('productId',l.product_id,'ordered',l.ordered::text,'received',l.received::text,'remaining',(CASE WHEN c.order_id IS NOT NULL THEN 0 ELSE l.ordered-l.received END)::text,'cancelled',(CASE WHEN c.order_id IS NOT NULL THEN l.ordered-l.received ELSE 0 END)::text,'unitCostMinor',l.unit_cost_minor::text,'receivedCostMinor',l.received_cost_minor::text) ORDER BY l.product_id))
 INTO result FROM retail.purchase_order o JOIN retail.purchase_line l ON l.tenant_id=o.tenant_id AND l.store_id=o.store_id AND l.order_id=o.id
 LEFT JOIN retail.purchase_cancellation c ON c.tenant_id=o.tenant_id AND c.store_id=o.store_id AND c.order_id=o.id
 WHERE o.tenant_id=a.tenant_id AND o.store_id=a.store_id AND o.id=p_order GROUP BY o.id,o.supplier_id;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PURCHASE_UNAVAILABLE'; END IF;
 RETURN result;
END $$;
CREATE OR REPLACE FUNCTION retail.api_replenishment(p_hash text,p_from date,p_to date,p_after uuid,p_limit integer)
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
 LEFT JOIN LATERAL (SELECT sum(pl.ordered-pl.received) AS incoming FROM retail.purchase_line pl WHERE pl.tenant_id=a.tenant_id AND pl.store_id=a.store_id AND pl.product_id=p.id AND NOT EXISTS(SELECT 1 FROM retail.purchase_cancellation c WHERE c.tenant_id=pl.tenant_id AND c.store_id=pl.store_id AND c.order_id=pl.order_id)) o ON true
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
