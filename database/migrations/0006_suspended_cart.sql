-- Terminal-owned suspended carts with lot-aware stock reservations.
BEGIN;
ALTER TABLE retail.stock_lot ADD COLUMN reserved bigint NOT NULL DEFAULT 0 CHECK(reserved>=0 AND reserved<=remaining);
CREATE TABLE retail.suspended_cart (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,shift_id uuid NOT NULL,actor_id uuid NOT NULL,
 request_lines jsonb NOT NULL CHECK(jsonb_typeof(request_lines)='array'),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),expires_at timestamptz NOT NULL,
 status text NOT NULL DEFAULT 'HELD' CHECK(status IN ('HELD','RELEASED','EXPIRED','SOLD')),
 finished_at timestamptz,sale_id uuid,
 PRIMARY KEY(tenant_id,store_id,id),
 UNIQUE(tenant_id,store_id,sale_id),
 FOREIGN KEY(tenant_id,store_id,shift_id) REFERENCES retail.cash_shift(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
 FOREIGN KEY(tenant_id,store_id,sale_id) REFERENCES retail.sale(tenant_id,store_id,id),
 CHECK(expires_at>created_at),
 CHECK((status='HELD' AND finished_at IS NULL AND sale_id IS NULL) OR
 (status IN ('RELEASED','EXPIRED') AND finished_at IS NOT NULL AND sale_id IS NULL) OR
 (status='SOLD' AND finished_at IS NOT NULL AND sale_id IS NOT NULL))
);
CREATE INDEX suspended_cart_expiry ON retail.suspended_cart(tenant_id,store_id,shift_id,expires_at) WHERE status='HELD';
CREATE TABLE retail.cart_line (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,cart_id uuid NOT NULL,product_id uuid NOT NULL,
 quantity bigint NOT NULL CHECK(quantity>0),price_version bigint NOT NULL,
 PRIMARY KEY(tenant_id,store_id,cart_id,product_id),
 FOREIGN KEY(tenant_id,store_id,cart_id) REFERENCES retail.suspended_cart(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,product_id,price_version) REFERENCES retail.product_price(tenant_id,store_id,product_id,version)
);
CREATE TABLE retail.cart_lot (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,cart_id uuid NOT NULL,product_id uuid NOT NULL,lot_id uuid NOT NULL,quantity bigint NOT NULL CHECK(quantity>0),
 PRIMARY KEY(tenant_id,store_id,cart_id,product_id,lot_id),
 FOREIGN KEY(tenant_id,store_id,cart_id,product_id) REFERENCES retail.cart_line(tenant_id,store_id,cart_id,product_id),
 FOREIGN KEY(tenant_id,store_id,lot_id) REFERENCES retail.stock_lot(tenant_id,store_id,id)
);
CREATE TABLE retail.cart_stock_event (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,request_id uuid NOT NULL,cart_id uuid NOT NULL,product_id uuid NOT NULL,
 actor_id uuid NOT NULL,kind retail.stock_kind NOT NULL CHECK(kind IN ('RESERVE','RELEASE')),quantity bigint NOT NULL CHECK(quantity>0),
 PRIMARY KEY(tenant_id,store_id,request_id),UNIQUE(tenant_id,store_id,cart_id,product_id,kind),
 FOREIGN KEY(tenant_id,store_id,cart_id,product_id) REFERENCES retail.cart_line(tenant_id,store_id,cart_id,product_id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
 FOREIGN KEY(tenant_id,store_id,request_id) REFERENCES retail.stock_movement(tenant_id,store_id,request_id) DEFERRABLE INITIALLY DEFERRED
);
CREATE TABLE retail.cart_command (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,request_id uuid NOT NULL,actor_id uuid NOT NULL,
 action text NOT NULL,input jsonb NOT NULL,result jsonb NOT NULL,created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
DO $$ DECLARE t text; BEGIN
 FOREACH t IN ARRAY ARRAY['cart_line','cart_lot','cart_stock_event','cart_command'] LOOP
 EXECUTE format('CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.%I FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 EXECUTE format('CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.%I FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 END LOOP;
END $$;
-- An owned reservation is a stock ledger event, not a second stock authority.
CREATE FUNCTION retail.apply_cart_stock_event(p_tenant uuid,p_store uuid,p_product uuid,p_request uuid,p_actor uuid,p_kind retail.stock_kind,p_qty bigint)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE e retail.cart_stock_event; l record; needed bigint:=p_qty; take bigint;
BEGIN
 SELECT * INTO e FROM retail.cart_stock_event WHERE tenant_id=p_tenant AND store_id=p_store AND request_id=p_request;
 IF NOT FOUND OR ROW(e.product_id,e.actor_id,e.kind,e.quantity) IS DISTINCT FROM ROW(p_product,p_actor,p_kind,p_qty) THEN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CART_EVENT_REQUIRED';
 END IF;
 IF p_kind='RESERVE' THEN
   FOR l IN SELECT * FROM retail.stock_lot WHERE tenant_id=p_tenant AND store_id=p_store AND product_id=p_product AND remaining>reserved
   AND (expires_on IS NULL OR expires_on>=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date)
   ORDER BY expires_on NULLS LAST,received_at,id FOR UPDATE LOOP
     take:=least(needed,l.remaining-l.reserved);
     UPDATE retail.stock_lot SET reserved=reserved+take WHERE tenant_id=p_tenant AND store_id=p_store AND id=l.id;
     INSERT INTO retail.cart_lot VALUES(p_tenant,p_store,e.cart_id,p_product,l.id,take);
     needed:=needed-take;EXIT WHEN needed=0;
   END LOOP;
 ELSE
   FOR l IN SELECT lot_id,quantity FROM retail.cart_lot WHERE tenant_id=p_tenant AND store_id=p_store AND cart_id=e.cart_id AND product_id=p_product ORDER BY lot_id LOOP
     UPDATE retail.stock_lot SET reserved=reserved-l.quantity WHERE tenant_id=p_tenant AND store_id=p_store AND id=l.lot_id AND product_id=p_product AND reserved>=l.quantity;
     IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
     needed:=needed-l.quantity;
   END LOOP;
 END IF;
 IF needed<>0 THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='INSUFFICIENT_UNEXPIRED_STOCK'; END IF;
END $$;
CREATE OR REPLACE FUNCTION retail.value_stock_movement() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE v retail.stock_value; r retail.purchase_receipt; l retail.stock_lot;
 need bigint; take bigint; delta bigint; new_value bigint;
 refund retail.sale_refund; counted retail.inventory_count; original_request uuid; allocation record; previously bigint;
 today date:=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date;
BEGIN
 SELECT * INTO v FROM retail.stock_value WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND product_id=NEW.product_id FOR UPDATE;
 IF NOT FOUND THEN RETURN NEW; END IF;
 IF v.quantity::numeric+NEW.physical_delta<>NEW.physical_after THEN
   RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED';
 END IF;
 IF NEW.kind IN ('RESERVE','RELEASE') THEN
   PERFORM retail.apply_cart_stock_event(NEW.tenant_id,NEW.store_id,NEW.product_id,NEW.request_id,NEW.actor_id,NEW.kind,NEW.quantity);
   RETURN NEW;
 ELSIF NEW.kind='RECEIVE' THEN
   SELECT * INTO r FROM retail.purchase_receipt WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=NEW.request_id;
   IF NOT FOUND OR r.product_id<>NEW.product_id OR r.quantity<>NEW.quantity OR r.actor_id<>NEW.actor_id THEN
     RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='RECEIPT_REQUIRED';
   END IF;
   delta:=r.cost_minor;
   INSERT INTO retail.stock_lot(tenant_id,store_id,id,product_id,batch,expires_on,remaining)
   VALUES(NEW.tenant_id,NEW.store_id,r.id,r.product_id,r.batch,r.expires_on,r.quantity);
 ELSIF NEW.kind='RETURN' THEN
   SELECT * INTO refund FROM retail.sale_refund WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=NEW.request_id;
   IF NOT FOUND OR refund.product_id<>NEW.product_id OR refund.quantity<>NEW.quantity OR refund.actor_id<>NEW.actor_id THEN
     RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='REFUND_REQUIRED';
   END IF;
   SELECT stock_request_id INTO STRICT original_request FROM retail.sale_line WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND sale_id=refund.sale_id AND product_id=NEW.product_id;
   need:=NEW.quantity;
   FOR allocation IN SELECT la.lot_id,la.quantity FROM retail.lot_allocation la JOIN retail.stock_lot sl ON sl.tenant_id=la.tenant_id AND sl.store_id=la.store_id AND sl.id=la.lot_id
     WHERE la.tenant_id=NEW.tenant_id AND la.store_id=NEW.store_id AND la.request_id=original_request AND la.lot_id=refund.lot_id
     ORDER BY sl.expires_on NULLS LAST,sl.received_at,sl.id
   LOOP
     SELECT coalesce(sum(la.quantity),0)::bigint INTO previously FROM retail.lot_allocation la JOIN retail.sale_refund sr ON sr.tenant_id=la.tenant_id AND sr.store_id=la.store_id AND sr.id=la.request_id
       WHERE sr.tenant_id=NEW.tenant_id AND sr.store_id=NEW.store_id AND sr.sale_id=refund.sale_id AND sr.product_id=NEW.product_id AND la.lot_id=allocation.lot_id;
     take:=least(need,allocation.quantity-previously);
     IF take<0 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
     IF take>0 THEN
       UPDATE retail.stock_lot SET remaining=remaining+take WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=allocation.lot_id AND product_id=NEW.product_id;
       IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
       INSERT INTO retail.lot_allocation VALUES(NEW.tenant_id,NEW.store_id,NEW.request_id,allocation.lot_id,take);
       need:=need-take; EXIT WHEN need=0;
     END IF;
   END LOOP;
   IF need<>0 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
   delta:=refund.cost_minor;
 ELSIF NEW.kind='ADJUST' THEN
   SELECT * INTO counted FROM retail.inventory_count WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=NEW.request_id;
   IF NOT FOUND OR counted.product_id<>NEW.product_id OR counted.actor_id<>NEW.actor_id OR counted.quantity_delta<>NEW.physical_delta THEN
     RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='TRACKED_MOVEMENT_UNSUPPORTED';
   END IF;
   IF EXISTS(SELECT 1 FROM retail.stock_lot WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=counted.lot_id AND reserved>counted.counted_quantity) THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='LOT_RESERVED'; END IF;
   UPDATE retail.stock_lot SET remaining=counted.counted_quantity WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND id=counted.lot_id AND product_id=NEW.product_id AND remaining=counted.prior_quantity;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
   delta:=CASE WHEN NEW.physical_delta>0 THEN counted.added_cost_minor ELSE -retail.round_cost(v.value_minor::numeric*(-NEW.physical_delta),v.quantity) END;
   INSERT INTO retail.lot_allocation VALUES(NEW.tenant_id,NEW.store_id,NEW.request_id,counted.lot_id,abs(NEW.physical_delta));
 ELSIF NEW.kind IN ('SELL','WASTE') THEN
   need:=NEW.quantity;
   FOR l IN SELECT * FROM retail.stock_lot WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND product_id=NEW.product_id
     AND remaining>reserved AND (NEW.kind='WASTE' OR expires_on IS NULL OR expires_on>=today)
     ORDER BY expires_on NULLS LAST,received_at,id FOR UPDATE
   LOOP
     take:=least(need,l.remaining-l.reserved);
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
CREATE OR REPLACE FUNCTION retail.close_cash_shift(p_tenant uuid,p_store uuid,p_shift uuid,p_actor uuid,p_request uuid,p_counted bigint)
RETURNS retail.cash_shift LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE v retail.cash_shift; r retail.staff_role; expected bigint;
BEGIN
  r:=retail.require_actor(p_tenant,p_store,p_actor);
  IF p_request IS NULL OR p_counted IS NULL OR p_counted<0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SHIFT_CLOSE'; END IF;
  SELECT * INTO v FROM retail.cash_shift WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_shift FOR UPDATE;
  IF NOT FOUND OR (v.actor_id<>p_actor AND r<>'ADMIN') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SHIFT_FORBIDDEN'; END IF;
  IF v.closed_at IS NOT NULL THEN
    IF ROW(v.close_request_id,v.close_actor_id,v.counted_minor) IS DISTINCT FROM ROW(p_request,p_actor,p_counted) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SHIFT_ALREADY_CLOSED';
    END IF;
    RETURN v;
  END IF;
  IF EXISTS(SELECT 1 FROM retail.suspended_cart WHERE tenant_id=p_tenant AND store_id=p_store AND shift_id=p_shift AND status='HELD') THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_HAS_HELD_CARTS'; END IF;
  SELECT (v.opening_minor::numeric+COALESCE(sum(CASE WHEN kind IN ('SALE','ENTRY') THEN amount_minor ELSE -amount_minor END),0)
    -(SELECT coalesce(sum(refund_minor),0) FROM retail.sale_refund WHERE tenant_id=p_tenant AND store_id=p_store AND shift_id=p_shift))::bigint
  INTO expected FROM retail.cash_movement WHERE tenant_id=p_tenant AND store_id=p_store AND shift_id=p_shift;
  UPDATE retail.cash_shift SET close_request_id=p_request,closed_at=clock_timestamp(),close_actor_id=p_actor,expected_minor=expected,counted_minor=p_counted,difference_minor=p_counted-expected
  WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_shift RETURNING * INTO v;
  INSERT INTO retail.outbox(tenant_id,store_id,event_type,aggregate_id,payload)
  VALUES(p_tenant,p_store,'cash.shift.closed.v1',p_shift,jsonb_build_object('shift_id',p_shift,'expected_minor',v.expected_minor::text,'counted_minor',v.counted_minor::text,'difference_minor',v.difference_minor::text,'closed_at',v.closed_at));
  RETURN v;
END $$;
CREATE OR REPLACE FUNCTION retail.api_catalog(p_hash text,p_after uuid,p_limit integer)
RETURNS TABLE(id uuid,sku text,name text,base_unit retail.base_unit,price_minor text,price_version text,available text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_LIMIT'; END IF;
 RETURN QUERY SELECT p.id,p.sku,p.name,p.base_unit,pr.price_minor::text,c.version::text,
 CASE WHEN v.product_id IS NULL THEN (COALESCE(b.on_hand,0)-COALESCE(b.reserved,0))::text ELSE
 (SELECT coalesce(sum(l.remaining-l.reserved),0)::text FROM retail.stock_lot l WHERE l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND l.product_id=p.id AND (l.expires_on IS NULL OR l.expires_on>=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date)) END
 FROM retail.product p JOIN retail.current_price c ON c.tenant_id=p.tenant_id AND c.product_id=p.id AND c.store_id=a.store_id
 JOIN retail.product_price pr ON pr.tenant_id=c.tenant_id AND pr.store_id=c.store_id AND pr.product_id=c.product_id AND pr.version=c.version
 LEFT JOIN retail.stock_balance b ON b.tenant_id=p.tenant_id AND b.store_id=a.store_id AND b.product_id=p.id
 LEFT JOIN retail.stock_value v ON v.tenant_id=p.tenant_id AND v.store_id=a.store_id AND v.product_id=p.id
 WHERE p.tenant_id=a.tenant_id AND p.active AND (p_after IS NULL OR p.id>p_after)
 ORDER BY p.id LIMIT p_limit;
END $$;
CREATE OR REPLACE FUNCTION retail.api_supply_report(p_hash text,p_product uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SUPPLY_ADMIN_REQUIRED'; END IF;
 SELECT jsonb_build_object('id',p.id,'sku',p.sku,'quantity',coalesce(b.on_hand,0)::text,'valuationKnown',v.product_id IS NOT NULL,'stockVersion',coalesce(b.version,0)::text,
   'valueMinor',v.value_minor::text,'minimum',v.minimum::text,'maximum',v.maximum::text,
   'sellable',CASE WHEN v.product_id IS NULL THEN NULL ELSE (SELECT coalesce(sum(l.remaining-l.reserved),0)::text FROM retail.stock_lot l WHERE l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND l.product_id=p.id AND (l.expires_on IS NULL OR l.expires_on>=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date)) END,
   'alert',CASE WHEN v.product_id IS NULL THEN 'UNKNOWN' WHEN COALESCE(q.sellable,0)=0 THEN 'OUT' WHEN q.sellable<v.minimum THEN 'LOW' WHEN q.sellable>v.maximum THEN 'EXCESS' ELSE 'NORMAL' END,
   'lotCount',(SELECT count(*)::text FROM retail.stock_lot l WHERE l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND l.product_id=p.id AND l.remaining>0),
   'lots',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',l.id,'batch',l.batch,'expiresOn',l.expires_on,'remaining',l.remaining::text,'reserved',l.reserved::text) ORDER BY l.expires_on NULLS LAST,l.received_at,l.id),'[]'::jsonb) FROM (SELECT * FROM retail.stock_lot lot WHERE lot.tenant_id=a.tenant_id AND lot.store_id=a.store_id AND lot.product_id=p.id AND lot.remaining>0 ORDER BY lot.expires_on NULLS LAST,lot.received_at,lot.id LIMIT 100) l),
   'sales',(SELECT jsonb_build_object('revenueMinor',coalesce(sum(c.line_total_minor),0)::text,'knownCostMinor',coalesce(sum(c.cost_minor),0)::text,'unknownCostLines',(count(*) FILTER(WHERE c.cost_minor IS NULL))::text,'grossMarginMinor',CASE WHEN count(*) FILTER(WHERE c.cost_minor IS NULL)=0 THEN coalesce(sum(c.gross_margin_minor),0)::text ELSE NULL END) FROM retail.sale_cost c WHERE c.tenant_id=a.tenant_id AND c.store_id=a.store_id AND c.product_id=p.id),
   'refundMinor',(SELECT coalesce(sum(refund_minor),0)::text FROM retail.sale_refund WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=p.id),
   'returnedCostMinor',(SELECT coalesce(sum(cost_minor),0)::text FROM retail.sale_refund WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=p.id),
   'wasteCostMinor',(SELECT coalesce(sum(-sv.cost_delta),0)::text FROM retail.stock_valuation sv JOIN retail.stock_movement sm USING(tenant_id,store_id,request_id) WHERE sv.tenant_id=a.tenant_id AND sv.store_id=a.store_id AND sv.product_id=p.id AND sm.kind='WASTE'))
 INTO result FROM retail.product p LEFT JOIN retail.stock_balance b ON b.tenant_id=p.tenant_id AND b.product_id=p.id AND b.store_id=a.store_id
 LEFT JOIN retail.stock_value v ON v.tenant_id=p.tenant_id AND v.product_id=p.id AND v.store_id=a.store_id
 LEFT JOIN LATERAL (SELECT coalesce(sum(l.remaining-l.reserved),0) AS sellable FROM retail.stock_lot l WHERE l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND l.product_id=p.id AND (l.expires_on IS NULL OR l.expires_on>=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date)) q ON true
 WHERE p.tenant_id=a.tenant_id AND p.id=p_product;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLY_PRODUCT_UNAVAILABLE'; END IF;
 RETURN result;
END $$;
-- Lock order: shift, cart, product/balance in stable product order.
CREATE FUNCTION retail.release_cart_stock(p_tenant uuid,p_store uuid,p_cart uuid,p_actor uuid)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE l retail.cart_line; req uuid;
BEGIN
 FOR l IN SELECT * FROM retail.cart_line WHERE tenant_id=p_tenant AND store_id=p_store AND cart_id=p_cart ORDER BY product_id LOOP
   req:=gen_random_uuid();
   INSERT INTO retail.cart_stock_event VALUES(p_tenant,p_store,req,p_cart,l.product_id,p_actor,'RELEASE',l.quantity);
   PERFORM retail.apply_stock_movement(p_tenant,p_store,l.product_id,req,p_actor,'RELEASE',l.quantity,'cart:'||p_cart);
 END LOOP;
END $$;
CREATE FUNCTION retail.api_cart_command(p_hash text,p_request uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; old retail.cart_command; sh retail.cash_shift; c retail.suspended_cart; ln jsonb; pid uuid; qty bigint; ver bigint; current_ver bigint; req uuid; result jsonb; sale retail.sale; ttl integer;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_request IS NULL OR p_action IS NULL OR jsonb_typeof(p_input) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CART'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('cart:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 SELECT * INTO old FROM retail.cart_command WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 IF FOUND THEN
   IF ROW(old.actor_id,old.action,old.input) IS DISTINCT FROM ROW(a.staff_id,p_action,p_input) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
   RETURN old.result;
 END IF;
 SELECT * INTO sh FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=(p_input->>'shiftId')::uuid FOR UPDATE;
 IF NOT FOUND OR sh.actor_id<>a.staff_id THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SHIFT_FORBIDDEN'; END IF;
 IF sh.closed_at IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_CLOSED'; END IF;
 IF p_action='hold' THEN
   ttl:=(p_input->>'ttlSeconds')::integer;
   IF ttl IS NULL OR ttl NOT BETWEEN 30 AND 1800 OR jsonb_typeof(p_input->'lines') IS DISTINCT FROM 'array' OR jsonb_array_length(p_input->'lines') NOT BETWEEN 1 AND 50 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CART'; END IF;
   IF (SELECT count(DISTINCT value->>'product_id') FROM jsonb_array_elements(p_input->'lines'))<>jsonb_array_length(p_input->'lines') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='DUPLICATE_CHECKOUT_PRODUCT'; END IF;
   IF (SELECT count(*) FROM retail.suspended_cart WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND shift_id=sh.id AND status='HELD')>=20 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CART_LIMIT'; END IF;
   INSERT INTO retail.suspended_cart(tenant_id,store_id,id,shift_id,actor_id,request_lines,expires_at)
    VALUES(a.tenant_id,a.store_id,p_request,sh.id,a.staff_id,p_input->'lines',clock_timestamp()+make_interval(secs=>ttl)) RETURNING * INTO c;
   FOR ln IN SELECT value FROM jsonb_array_elements(c.request_lines) ORDER BY value->>'product_id' LOOP
     IF jsonb_typeof(ln)<>'object' OR NOT (ln ?& ARRAY['product_id','quantity','price_version']) OR (ln-ARRAY['product_id','quantity','price_version'])<>'{}'::jsonb THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CART'; END IF;
     pid:=(ln->>'product_id')::uuid;qty:=(ln->>'quantity')::bigint;ver:=(ln->>'price_version')::bigint;
     IF qty IS NULL OR qty<=0 OR ver IS NULL OR ver<=0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CART'; END IF;
     SELECT cp.version INTO current_ver FROM retail.current_price cp JOIN retail.product p ON p.tenant_id=cp.tenant_id AND p.id=cp.product_id
      WHERE cp.tenant_id=a.tenant_id AND cp.store_id=a.store_id AND cp.product_id=pid AND p.active FOR SHARE OF cp,p;
     IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PRICE_UNAVAILABLE'; END IF;
     IF current_ver<>ver THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='STALE_PRICE'; END IF;
     IF NOT EXISTS(SELECT 1 FROM retail.stock_value WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CART_TRACKED_STOCK_REQUIRED'; END IF;
     INSERT INTO retail.cart_line VALUES(a.tenant_id,a.store_id,c.id,pid,qty,ver);
     req:=gen_random_uuid();
     INSERT INTO retail.cart_stock_event VALUES(a.tenant_id,a.store_id,req,c.id,pid,a.staff_id,'RESERVE',qty);
     PERFORM retail.apply_stock_movement(a.tenant_id,a.store_id,pid,req,a.staff_id,'RESERVE',qty,'cart:'||c.id);
   END LOOP;
   result:=jsonb_build_object('id',c.id,'status','HELD','expiresAt',c.expires_at);
 ELSE
   SELECT * INTO c FROM retail.suspended_cart WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=(p_input->>'cartId')::uuid AND shift_id=sh.id AND actor_id=a.staff_id FOR UPDATE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='CART_FORBIDDEN'; END IF;
   IF c.status<>'HELD' THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CART_NOT_HELD'; END IF;
   IF p_action='release' THEN
     PERFORM retail.release_cart_stock(a.tenant_id,a.store_id,c.id,a.staff_id);
     UPDATE retail.suspended_cart SET status=CASE WHEN expires_at<=clock_timestamp() THEN 'EXPIRED' ELSE 'RELEASED' END,finished_at=clock_timestamp()
      WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=c.id RETURNING * INTO c;
     result:=jsonb_build_object('id',c.id,'status',c.status);
   ELSIF p_action='checkout' THEN
     IF c.expires_at<=clock_timestamp() OR EXISTS(SELECT 1 FROM retail.cart_lot cl JOIN retail.stock_lot l ON l.tenant_id=cl.tenant_id AND l.store_id=cl.store_id AND l.id=cl.lot_id WHERE cl.tenant_id=a.tenant_id AND cl.store_id=a.store_id AND cl.cart_id=c.id AND l.expires_on<(clock_timestamp() AT TIME ZONE 'America/Bogota')::date) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CART_EXPIRED'; END IF;
     -- Release and sale run inside the same transaction under balance locks.
     -- Recheck prices and allocate free FEFO lots through the existing checkout.
     PERFORM retail.release_cart_stock(a.tenant_id,a.store_id,c.id,a.staff_id);
     sale:=retail.checkout_cash(a.tenant_id,a.store_id,sh.id,a.staff_id,gen_random_uuid(),c.request_lines,(p_input->>'receivedMinor')::bigint);
     UPDATE retail.suspended_cart SET status='SOLD',finished_at=clock_timestamp(),sale_id=sale.id WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=c.id;
     result:=jsonb_build_object('id',c.id,'status','SOLD','saleId',sale.id,'totalMinor',sale.total_minor::text,'changeMinor',sale.change_minor::text);
   ELSE RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CART'; END IF;
 END IF;
 INSERT INTO retail.cart_command VALUES(a.tenant_id,a.store_id,p_request,a.staff_id,p_action,p_input,result,clock_timestamp());
 RETURN result;
END $$;
CREATE FUNCTION retail.api_cart_list(p_hash text,p_shift uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF NOT EXISTS(SELECT 1 FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_shift AND actor_id=a.staff_id) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SHIFT_FORBIDDEN'; END IF;
 RETURN (SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'status',status,'expiresAt',expires_at,'lines',request_lines) ORDER BY created_at,id),'[]'::jsonb) FROM retail.suspended_cart WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND shift_id=p_shift AND status='HELD');
END $$;
-- Trusted runtime may only expire due carts; no caller-supplied tenant, actor or quantity.
-- One cart per transaction, with an active original actor or active store admin.
CREATE FUNCTION retail.expire_one_cart() RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE sh retail.cash_shift; c retail.suspended_cart; actor uuid;
BEGIN
 SELECT s.* INTO sh FROM retail.cash_shift s WHERE s.closed_at IS NULL AND EXISTS(
   SELECT 1 FROM retail.suspended_cart h WHERE h.tenant_id=s.tenant_id AND h.store_id=s.store_id AND h.shift_id=s.id AND h.status='HELD' AND h.expires_at<=clock_timestamp()
 AND EXISTS(SELECT 1 FROM retail.staff st JOIN retail.staff_store m ON m.tenant_id=st.tenant_id AND m.staff_id=st.id WHERE st.tenant_id=h.tenant_id AND m.store_id=h.store_id AND st.active AND m.active AND (st.id=h.actor_id OR st.role='ADMIN'))
 ) ORDER BY s.tenant_id,s.store_id,s.id FOR UPDATE OF s SKIP LOCKED LIMIT 1;
 IF NOT FOUND THEN RETURN false; END IF;
 SELECT h.* INTO c FROM retail.suspended_cart h WHERE h.tenant_id=sh.tenant_id AND h.store_id=sh.store_id AND h.shift_id=sh.id AND h.status='HELD' AND h.expires_at<=clock_timestamp() AND EXISTS(SELECT 1 FROM retail.staff st JOIN retail.staff_store m ON m.tenant_id=st.tenant_id AND m.staff_id=st.id WHERE st.tenant_id=h.tenant_id AND m.store_id=h.store_id AND st.active AND m.active AND (st.id=h.actor_id OR st.role='ADMIN')) ORDER BY h.expires_at,h.id FOR UPDATE OF h LIMIT 1;
 IF NOT FOUND THEN RETURN false; END IF;
 SELECT st.id INTO actor FROM retail.staff st JOIN retail.staff_store m ON m.tenant_id=st.tenant_id AND m.staff_id=st.id WHERE st.tenant_id=c.tenant_id AND m.store_id=c.store_id AND st.active AND m.active AND (st.id=c.actor_id OR st.role='ADMIN') ORDER BY (st.id=c.actor_id) DESC,st.id LIMIT 1 FOR SHARE OF st,m;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CART_EXPIRY_ACTOR_REQUIRED'; END IF;
 PERFORM retail.release_cart_stock(c.tenant_id,c.store_id,c.id,actor);
 UPDATE retail.suspended_cart SET status='EXPIRED',finished_at=clock_timestamp() WHERE tenant_id=c.tenant_id AND store_id=c.store_id AND id=c.id;
 RETURN true;
END $$;
CREATE FUNCTION retail.api_cash_daily(p_hash text,p_day date)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; start_at timestamptz; end_at timestamptz; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='CASH_ADMIN_REQUIRED'; END IF;
 IF p_day IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_FINANCE_PERIOD'; END IF;
 start_at:=p_day::timestamp AT TIME ZONE 'America/Bogota'; end_at:=(p_day+1)::timestamp AT TIME ZONE 'America/Bogota';
 WITH shifts AS (
 SELECT id,opening_minor,expected_minor,counted_minor,difference_minor FROM retail.cash_shift
 WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND closed_at>=start_at AND closed_at<end_at
 ), totals AS (
 SELECT count(*) AS n,coalesce(sum(opening_minor),0) AS opening,coalesce(sum(expected_minor),0) AS expected,coalesce(sum(counted_minor),0) AS counted,coalesce(sum(difference_minor),0) AS difference FROM shifts
 ), movements AS (
 SELECT coalesce(sum(m.amount_minor) FILTER(WHERE m.kind='SALE'),0) AS sales,coalesce(sum(m.amount_minor) FILTER(WHERE m.kind='ENTRY'),0) AS entries,coalesce(sum(m.amount_minor) FILTER(WHERE m.kind='WITHDRAWAL'),0) AS withdrawals,coalesce(sum(m.amount_minor) FILTER(WHERE m.kind='EXPENSE'),0) AS expenses
 FROM retail.cash_movement m JOIN shifts s ON s.id=m.shift_id WHERE m.tenant_id=a.tenant_id AND m.store_id=a.store_id
 ), refunds AS (
 SELECT coalesce(sum(r.refund_minor),0) AS amount FROM retail.sale_refund r JOIN shifts s ON s.id=r.shift_id WHERE r.tenant_id=a.tenant_id AND r.store_id=a.store_id
 )
 SELECT jsonb_build_object('day',p_day,'basis','SHIFT_CLOSE_DATE','closedShifts',n::text,'openingMinor',opening::text,'salesMinor',sales::text,'refundMinor',amount::text,'entriesMinor',entries::text,'withdrawalsMinor',withdrawals::text,'expensesMinor',expenses::text,'expectedMinor',expected::text,'countedMinor',counted::text,'differenceMinor',difference::text,'ledgerDifferenceMinor',(expected-opening-sales+amount-entries+withdrawals+expenses)::text)
 INTO result FROM totals CROSS JOIN movements CROSS JOIN refunds;
 RETURN result;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
