-- Additive supply, lot and valuation slice. Legacy balances remain explicitly unvalued.
BEGIN;
CREATE TABLE retail.category (
 tenant_id uuid NOT NULL REFERENCES retail.tenant(id), id uuid NOT NULL,
 name text NOT NULL CHECK(length(btrim(name)) BETWEEN 1 AND 100),
 PRIMARY KEY(tenant_id,id), UNIQUE(tenant_id,name)
);
ALTER TABLE retail.product ADD COLUMN category_id uuid,
 ADD FOREIGN KEY(tenant_id,category_id) REFERENCES retail.category(tenant_id,id);
CREATE TABLE retail.supplier (
 tenant_id uuid NOT NULL REFERENCES retail.tenant(id), id uuid NOT NULL,
 name text NOT NULL CHECK(length(btrim(name)) BETWEEN 1 AND 200),
 active boolean NOT NULL DEFAULT true, PRIMARY KEY(tenant_id,id)
);
CREATE TABLE retail.stock_value (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,product_id uuid NOT NULL,
 quantity bigint NOT NULL DEFAULT 0 CHECK(quantity>=0),
 value_minor bigint NOT NULL DEFAULT 0 CHECK(value_minor>=0),
 minimum bigint NOT NULL CHECK(minimum>=0),maximum bigint NOT NULL CHECK(maximum>=minimum),
 PRIMARY KEY(tenant_id,store_id,product_id),
 FOREIGN KEY(tenant_id,store_id,product_id) REFERENCES retail.stock_balance(tenant_id,store_id,product_id),
 CHECK(quantity<>0 OR value_minor=0)
);
CREATE TABLE retail.purchase_order (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,
 supplier_id uuid NOT NULL,actor_id uuid NOT NULL,created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,supplier_id) REFERENCES retail.supplier(tenant_id,id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE TABLE retail.purchase_line (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,order_id uuid NOT NULL,product_id uuid NOT NULL,
 ordered bigint NOT NULL CHECK(ordered>0),received bigint NOT NULL DEFAULT 0 CHECK(received>=0 AND received<=ordered),
 unit_cost_minor bigint NOT NULL CHECK(unit_cost_minor>=0),received_cost_minor bigint NOT NULL DEFAULT 0 CHECK(received_cost_minor>=0),
 PRIMARY KEY(tenant_id,store_id,order_id,product_id),
 FOREIGN KEY(tenant_id,store_id,order_id) REFERENCES retail.purchase_order(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,product_id) REFERENCES retail.stock_value(tenant_id,store_id,product_id)
);
CREATE TABLE retail.purchase_receipt (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,order_id uuid NOT NULL,product_id uuid NOT NULL,
 actor_id uuid NOT NULL,quantity bigint NOT NULL CHECK(quantity>0),cost_minor bigint NOT NULL CHECK(cost_minor>=0),
 batch text NOT NULL CHECK(length(btrim(batch)) BETWEEN 1 AND 100),expires_on date,
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,order_id,product_id) REFERENCES retail.purchase_line(tenant_id,store_id,order_id,product_id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
 FOREIGN KEY(tenant_id,store_id,id) REFERENCES retail.stock_movement(tenant_id,store_id,request_id) DEFERRABLE INITIALLY DEFERRED
);
CREATE TABLE retail.stock_lot (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,product_id uuid NOT NULL,
 batch text NOT NULL,expires_on date,received_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 remaining bigint NOT NULL CHECK(remaining>=0),
 PRIMARY KEY(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,id) REFERENCES retail.purchase_receipt(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,product_id) REFERENCES retail.stock_value(tenant_id,store_id,product_id)
);
CREATE INDEX stock_lot_fefo ON retail.stock_lot(tenant_id,store_id,product_id,expires_on,received_at,id) WHERE remaining>0;
CREATE TABLE retail.stock_valuation (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,request_id uuid NOT NULL,
 product_id uuid NOT NULL,quantity_delta bigint NOT NULL,cost_delta bigint NOT NULL,value_after bigint NOT NULL CHECK(value_after>=0),
 PRIMARY KEY(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,request_id) REFERENCES retail.stock_movement(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,product_id) REFERENCES retail.stock_value(tenant_id,store_id,product_id)
);
CREATE TABLE retail.lot_allocation (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,request_id uuid NOT NULL,lot_id uuid NOT NULL,quantity bigint NOT NULL CHECK(quantity>0),
 PRIMARY KEY(tenant_id,store_id,request_id,lot_id),
 FOREIGN KEY(tenant_id,store_id,request_id) REFERENCES retail.stock_movement(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,lot_id) REFERENCES retail.stock_lot(tenant_id,store_id,id)
);
CREATE TABLE retail.admin_command (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,request_id uuid NOT NULL,actor_id uuid NOT NULL,
 action text NOT NULL,input jsonb NOT NULL,result jsonb NOT NULL,created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
DO $$ DECLARE t text; BEGIN
 FOREACH t IN ARRAY ARRAY['purchase_order','purchase_receipt','stock_valuation','lot_allocation','admin_command'] LOOP
 EXECUTE format('CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.%I FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 EXECUTE format('CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.%I FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 END LOOP;
END $$;
-- Nonnegative rational rounding via integer quotient and remainder; no decimal division.
CREATE FUNCTION retail.round_cost(p_n numeric,p_d bigint) RETURNS bigint
LANGUAGE sql IMMUTABLE STRICT SET search_path=pg_catalog,pg_temp AS $$
 SELECT (div(p_n,p_d::numeric)+CASE WHEN mod(p_n,p_d::numeric)*2>=p_d THEN 1 ELSE 0 END)::bigint;
$$;
-- Existing stock_balance row is locked by the canonical stock command before this trigger.
-- One transaction owns stock, lots, valuation and the existing checkout.
CREATE FUNCTION retail.value_stock_movement() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE v retail.stock_value; r retail.purchase_receipt; l retail.stock_lot;
 need bigint; take bigint; delta bigint; new_value bigint;
 today date:=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date;
BEGIN
 SELECT * INTO v FROM retail.stock_value WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND product_id=NEW.product_id FOR UPDATE;
 IF NOT FOUND THEN RETURN NEW; END IF;
 IF v.quantity::numeric+NEW.physical_delta<>NEW.physical_after THEN
   RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED';
 END IF;
 IF NEW.kind='RECEIVE' THEN
   SELECT * INTO r FROM retail.purchase_receipt WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=NEW.request_id;
   IF NOT FOUND OR r.product_id<>NEW.product_id OR r.quantity<>NEW.quantity OR r.actor_id<>NEW.actor_id THEN
     RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='RECEIPT_REQUIRED';
   END IF;
   delta:=r.cost_minor;
   INSERT INTO retail.stock_lot(tenant_id,store_id,id,product_id,batch,expires_on,remaining)
   VALUES(NEW.tenant_id,NEW.store_id,r.id,r.product_id,r.batch,r.expires_on,r.quantity);
 ELSIF NEW.kind IN ('SELL','WASTE') THEN
   need:=NEW.quantity;
   FOR l IN SELECT * FROM retail.stock_lot WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND product_id=NEW.product_id
     AND remaining>0 AND (NEW.kind='WASTE' OR expires_on IS NULL OR expires_on>=today)
     ORDER BY expires_on NULLS LAST,received_at,id FOR UPDATE
   LOOP
     take:=least(need,l.remaining);
     UPDATE retail.stock_lot SET remaining=remaining-take WHERE tenant_id=l.tenant_id AND store_id=l.store_id AND id=l.id;
     INSERT INTO retail.lot_allocation VALUES(NEW.tenant_id,NEW.store_id,NEW.request_id,l.id,take);
     need:=need-take; EXIT WHEN need=0;
   END LOOP;
   IF need<>0 THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='INSUFFICIENT_UNEXPIRED_STOCK'; END IF;
   -- Rounded proportional value; final depletion consumes the exact residual.
   delta:=-retail.round_cost(v.value_minor::numeric*NEW.quantity,v.quantity);
 ELSE
   RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='TRACKED_MOVEMENT_UNSUPPORTED';
 END IF;
 new_value:=v.value_minor+delta;
 UPDATE retail.stock_value SET quantity=NEW.physical_after,value_minor=new_value
 WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND product_id=NEW.product_id;
 INSERT INTO retail.stock_valuation VALUES(NEW.tenant_id,NEW.store_id,NEW.request_id,NEW.product_id,NEW.physical_delta,delta,new_value);
 RETURN NEW;
END $$;
CREATE TRIGGER value_stock AFTER INSERT ON retail.stock_movement FOR EACH ROW EXECUTE FUNCTION retail.value_stock_movement();

CREATE FUNCTION retail.api_supply_command(p_hash text,p_request uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; old retail.admin_command; result jsonb; pid uuid; oid uuid; sid uuid; cid uuid;
 b retail.stock_balance; pl retail.purchase_line; unit retail.base_unit; ver bigint; qty bigint;
 price bigint; cost bigint; expiry date; line jsonb; active_product boolean;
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
-- Sale line costs derive from immutable stock valuations; legacy lines have NULL.
CREATE VIEW retail.sale_cost AS
 SELECT sl.tenant_id,sl.store_id,sl.sale_id,sl.product_id,sl.line_total_minor,
   -v.cost_delta AS cost_minor,sl.line_total_minor::numeric+v.cost_delta AS gross_margin_minor
 FROM retail.sale_line sl LEFT JOIN retail.stock_valuation v
 ON v.tenant_id=sl.tenant_id AND v.store_id=sl.store_id AND v.request_id=sl.stock_request_id;
CREATE FUNCTION retail.api_supply_report(p_hash text,p_product uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SUPPLY_ADMIN_REQUIRED'; END IF;
 SELECT jsonb_build_object('id',p.id,'sku',p.sku,'quantity',coalesce(b.on_hand,0)::text,'valuationKnown',v.product_id IS NOT NULL,
   'valueMinor',v.value_minor::text,'minimum',v.minimum::text,'maximum',v.maximum::text,
   'sellable',CASE WHEN v.product_id IS NULL THEN NULL ELSE (SELECT coalesce(sum(l.remaining),0)::text FROM retail.stock_lot l WHERE l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND l.product_id=p.id AND (l.expires_on IS NULL OR l.expires_on>=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date)) END,
   'alert',CASE WHEN v.product_id IS NULL THEN 'UNKNOWN' WHEN COALESCE(q.sellable,0)=0 THEN 'OUT' WHEN q.sellable<v.minimum THEN 'LOW' WHEN q.sellable>v.maximum THEN 'EXCESS' ELSE 'NORMAL' END,
   'lotCount',(SELECT count(*)::text FROM retail.stock_lot l WHERE l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND l.product_id=p.id AND l.remaining>0),
   'lots',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',l.id,'batch',l.batch,'expiresOn',l.expires_on,'remaining',l.remaining::text) ORDER BY l.expires_on NULLS LAST,l.received_at,l.id),'[]'::jsonb) FROM (SELECT * FROM retail.stock_lot lot WHERE lot.tenant_id=a.tenant_id AND lot.store_id=a.store_id AND lot.product_id=p.id AND lot.remaining>0 ORDER BY lot.expires_on NULLS LAST,lot.received_at,lot.id LIMIT 100) l),
   'sales',(SELECT jsonb_build_object('revenueMinor',coalesce(sum(c.line_total_minor),0)::text,'knownCostMinor',coalesce(sum(c.cost_minor),0)::text,'unknownCostLines',(count(*) FILTER(WHERE c.cost_minor IS NULL))::text,'grossMarginMinor',CASE WHEN count(*) FILTER(WHERE c.cost_minor IS NULL)=0 THEN coalesce(sum(c.gross_margin_minor),0)::text ELSE NULL END) FROM retail.sale_cost c WHERE c.tenant_id=a.tenant_id AND c.store_id=a.store_id AND c.product_id=p.id),
   'wasteCostMinor',(SELECT coalesce(sum(-sv.cost_delta),0)::text FROM retail.stock_valuation sv JOIN retail.stock_movement sm USING(tenant_id,store_id,request_id) WHERE sv.tenant_id=a.tenant_id AND sv.store_id=a.store_id AND sv.product_id=p.id AND sm.kind='WASTE'))
 INTO result FROM retail.product p LEFT JOIN retail.stock_balance b ON b.tenant_id=p.tenant_id AND b.product_id=p.id AND b.store_id=a.store_id
 LEFT JOIN retail.stock_value v ON v.tenant_id=p.tenant_id AND v.product_id=p.id AND v.store_id=a.store_id
 LEFT JOIN LATERAL (SELECT coalesce(sum(l.remaining),0) AS sellable FROM retail.stock_lot l WHERE l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND l.product_id=p.id AND (l.expires_on IS NULL OR l.expires_on>=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date)) q ON true
 WHERE p.tenant_id=a.tenant_id AND p.id=p_product;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLY_PRODUCT_UNAVAILABLE'; END IF;
 RETURN result;
END $$;
CREATE FUNCTION retail.api_purchase_report(p_hash text,p_order uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SUPPLY_ADMIN_REQUIRED'; END IF;
 SELECT jsonb_build_object('id',o.id,'supplierId',o.supplier_id,
 'status',CASE WHEN bool_and(l.received=l.ordered) THEN 'RECEIVED' WHEN bool_or(l.received>0) THEN 'PARTIAL' ELSE 'OPEN' END,
 'receivedCostMinor',sum(l.received_cost_minor)::text,
 'lines',jsonb_agg(jsonb_build_object('productId',l.product_id,'ordered',l.ordered::text,'received',l.received::text,'remaining',(l.ordered-l.received)::text,'unitCostMinor',l.unit_cost_minor::text,'receivedCostMinor',l.received_cost_minor::text) ORDER BY l.product_id))
 INTO result FROM retail.purchase_order o JOIN retail.purchase_line l ON l.tenant_id=o.tenant_id AND l.store_id=o.store_id AND l.order_id=o.id
 WHERE o.tenant_id=a.tenant_id AND o.store_id=a.store_id AND o.id=p_order GROUP BY o.id,o.supplier_id;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PURCHASE_UNAVAILABLE'; END IF;
 RETURN result;
END $$;
-- Existing API signature remains compatible; exclude expired tracked lots from POS availability.
CREATE OR REPLACE FUNCTION retail.api_catalog(p_hash text,p_after uuid,p_limit integer)
RETURNS TABLE(id uuid,sku text,name text,base_unit retail.base_unit,price_minor text,price_version text,available text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_LIMIT'; END IF;
 RETURN QUERY SELECT p.id,p.sku,p.name,p.base_unit,pr.price_minor::text,c.version::text,
 CASE WHEN v.product_id IS NULL THEN (COALESCE(b.on_hand,0)-COALESCE(b.reserved,0))::text ELSE
 (SELECT coalesce(sum(l.remaining),0)::text FROM retail.stock_lot l WHERE l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND l.product_id=p.id AND (l.expires_on IS NULL OR l.expires_on>=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date)) END
 FROM retail.product p JOIN retail.current_price c ON c.tenant_id=p.tenant_id AND c.product_id=p.id AND c.store_id=a.store_id
 JOIN retail.product_price pr ON pr.tenant_id=c.tenant_id AND pr.store_id=c.store_id AND pr.product_id=c.product_id AND pr.version=c.version
 LEFT JOIN retail.stock_balance b ON b.tenant_id=p.tenant_id AND b.store_id=a.store_id AND b.product_id=p.id
 LEFT JOIN retail.stock_value v ON v.tenant_id=p.tenant_id AND v.store_id=a.store_id AND v.product_id=p.id
 WHERE p.tenant_id=a.tenant_id AND p.active AND (p_after IS NULL OR p.id>p_after)
 ORDER BY p.id LIMIT p_limit;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
