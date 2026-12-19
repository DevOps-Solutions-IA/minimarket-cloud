-- Cash-only transaction kernel. Not a fiscal document or external payment integration.
BEGIN;
CREATE TABLE retail.product_price (
  tenant_id uuid NOT NULL, store_id uuid NOT NULL, product_id uuid NOT NULL,
  version bigint NOT NULL CHECK(version>0), price_minor bigint NOT NULL CHECK(price_minor>=0),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY(tenant_id,store_id,product_id,version),
  FOREIGN KEY(tenant_id,store_id) REFERENCES retail.store(tenant_id,id),
  FOREIGN KEY(tenant_id,product_id) REFERENCES retail.product(tenant_id,id)
);
CREATE TABLE retail.current_price (
  tenant_id uuid NOT NULL, store_id uuid NOT NULL, product_id uuid NOT NULL, version bigint NOT NULL,
  PRIMARY KEY(tenant_id,store_id,product_id),
  FOREIGN KEY(tenant_id,store_id,product_id,version) REFERENCES retail.product_price(tenant_id,store_id,product_id,version)
);
CREATE TABLE retail.register (
  tenant_id uuid NOT NULL, store_id uuid NOT NULL, id uuid NOT NULL,
  name text NOT NULL CHECK(length(btrim(name)) BETWEEN 1 AND 100), active boolean NOT NULL DEFAULT true,
  PRIMARY KEY(tenant_id,store_id,id),
  FOREIGN KEY(tenant_id,store_id) REFERENCES retail.store(tenant_id,id)
);
CREATE TABLE retail.cash_shift (
  tenant_id uuid NOT NULL, store_id uuid NOT NULL, id uuid NOT NULL DEFAULT gen_random_uuid(),
  register_id uuid NOT NULL, actor_id uuid NOT NULL, open_request_id uuid NOT NULL,
  opening_minor bigint NOT NULL CHECK(opening_minor>=0),
  opened_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  close_request_id uuid, closed_at timestamptz, close_actor_id uuid,
  expected_minor bigint, counted_minor bigint, difference_minor bigint,
  PRIMARY KEY(tenant_id,store_id,id),
  UNIQUE(tenant_id,store_id,open_request_id), UNIQUE(tenant_id,store_id,close_request_id),
  FOREIGN KEY(tenant_id,store_id,register_id) REFERENCES retail.register(tenant_id,store_id,id),
  FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
  FOREIGN KEY(tenant_id,store_id,close_actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
  CHECK ((closed_at IS NULL AND close_request_id IS NULL AND close_actor_id IS NULL AND expected_minor IS NULL AND counted_minor IS NULL AND difference_minor IS NULL)
    OR (closed_at IS NOT NULL AND close_request_id IS NOT NULL AND close_actor_id IS NOT NULL AND expected_minor IS NOT NULL
      AND counted_minor IS NOT NULL AND counted_minor>=0 AND difference_minor IS NOT NULL AND difference_minor=counted_minor-expected_minor))
);
CREATE UNIQUE INDEX one_open_shift_register ON retail.cash_shift(tenant_id,store_id,register_id) WHERE closed_at IS NULL;
CREATE UNIQUE INDEX one_open_shift_actor ON retail.cash_shift(tenant_id,store_id,actor_id) WHERE closed_at IS NULL;
CREATE TABLE retail.sale (
  tenant_id uuid NOT NULL, store_id uuid NOT NULL, id uuid NOT NULL DEFAULT gen_random_uuid(),
  request_id uuid NOT NULL, shift_id uuid NOT NULL, actor_id uuid NOT NULL,
  request_lines jsonb NOT NULL CHECK(jsonb_typeof(request_lines)='array'),
  currency text NOT NULL DEFAULT 'COP' CHECK(currency='COP'),
  total_minor bigint NOT NULL CHECK(total_minor>=0),
  cash_received_minor bigint NOT NULL CHECK(cash_received_minor>=total_minor),
  change_minor bigint NOT NULL CHECK(change_minor=cash_received_minor-total_minor),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY(tenant_id,store_id,id), UNIQUE(tenant_id,store_id,request_id),
  FOREIGN KEY(tenant_id,store_id,shift_id) REFERENCES retail.cash_shift(tenant_id,store_id,id),
  FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE TABLE retail.sale_line (
  tenant_id uuid NOT NULL, store_id uuid NOT NULL, sale_id uuid NOT NULL, product_id uuid NOT NULL,
  price_version bigint NOT NULL, base_unit retail.base_unit NOT NULL,
  quantity bigint NOT NULL CHECK(quantity>0), unit_price_minor bigint NOT NULL CHECK(unit_price_minor>=0),
  line_total_minor bigint NOT NULL CHECK(line_total_minor>=0), stock_request_id uuid NOT NULL,
  PRIMARY KEY(tenant_id,store_id,sale_id,product_id),
  UNIQUE(tenant_id,store_id,stock_request_id),
  FOREIGN KEY(tenant_id,store_id,sale_id) REFERENCES retail.sale(tenant_id,store_id,id),
  FOREIGN KEY(tenant_id,store_id,product_id,price_version) REFERENCES retail.product_price(tenant_id,store_id,product_id,version),
  FOREIGN KEY(tenant_id,store_id,stock_request_id) REFERENCES retail.stock_movement(tenant_id,store_id,request_id)
);
CREATE TYPE retail.cash_kind AS ENUM ('SALE','ENTRY','WITHDRAWAL','EXPENSE');
CREATE TABLE retail.cash_movement (
  tenant_id uuid NOT NULL, store_id uuid NOT NULL, request_id uuid NOT NULL,
  shift_id uuid NOT NULL, actor_id uuid NOT NULL, kind retail.cash_kind NOT NULL,
  amount_minor bigint NOT NULL CHECK(amount_minor>=0), reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),
  sale_id uuid, created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY(tenant_id,store_id,request_id), UNIQUE(tenant_id,store_id,sale_id),
  FOREIGN KEY(tenant_id,store_id,shift_id) REFERENCES retail.cash_shift(tenant_id,store_id,id),
  FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
  FOREIGN KEY(tenant_id,store_id,sale_id) REFERENCES retail.sale(tenant_id,store_id,id),
  CHECK ((kind='SALE' AND sale_id IS NOT NULL) OR (kind<>'SALE' AND sale_id IS NULL AND amount_minor>0))
);
CREATE INDEX cash_shift_movements ON retail.cash_movement(tenant_id,store_id,shift_id);
CREATE TABLE retail.outbox (
  tenant_id uuid NOT NULL, store_id uuid NOT NULL, id uuid NOT NULL DEFAULT gen_random_uuid(),
  event_type text NOT NULL, aggregate_id uuid NOT NULL, payload jsonb NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(), delivered_at timestamptz,
  PRIMARY KEY(tenant_id,store_id,id), UNIQUE(tenant_id,store_id,event_type,aggregate_id),
  FOREIGN KEY(tenant_id,store_id) REFERENCES retail.store(tenant_id,id)
);
CREATE FUNCTION retail.reject_commercial_mutation() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='IMMUTABLE_COMMERCIAL_LEDGER'; END;
$$;
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['product_price','sale','sale_line','cash_movement'] LOOP
    EXECUTE format('CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.%I FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
    EXECUTE format('CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.%I FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
  END LOOP;
END $$;
CREATE FUNCTION retail.guard_shift_transition() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
BEGIN
  IF TG_OP='DELETE' THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='IMMUTABLE_CASH_SHIFT'; END IF;
  IF OLD.closed_at IS NOT NULL OR NEW.closed_at IS NULL OR
    ROW(NEW.tenant_id,NEW.store_id,NEW.id,NEW.register_id,NEW.actor_id,NEW.open_request_id,NEW.opening_minor,NEW.opened_at)
    IS DISTINCT FROM ROW(OLD.tenant_id,OLD.store_id,OLD.id,OLD.register_id,OLD.actor_id,OLD.open_request_id,OLD.opening_minor,OLD.opened_at) THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='IMMUTABLE_CASH_SHIFT';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER shift_transition BEFORE UPDATE OR DELETE ON retail.cash_shift FOR EACH ROW EXECUTE FUNCTION retail.guard_shift_transition();
CREATE TRIGGER shift_no_truncate BEFORE TRUNCATE ON retail.cash_shift FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE FUNCTION retail.require_actor(p_tenant uuid,p_store uuid,p_actor uuid) RETURNS retail.staff_role
LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE r retail.staff_role;
BEGIN
 SELECT a.role INTO r FROM retail.staff a JOIN retail.staff_store m ON a.tenant_id=m.tenant_id AND a.id=m.staff_id
 WHERE a.tenant_id=p_tenant AND a.id=p_actor AND m.store_id=p_store AND a.active AND m.active FOR SHARE OF a,m;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='CASH_ACTOR_FORBIDDEN'; END IF;
 RETURN r;
END $$;
CREATE FUNCTION retail.open_cash_shift(p_tenant uuid,p_store uuid,p_register uuid,p_actor uuid,p_request uuid,p_opening bigint)
RETURNS retail.cash_shift LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE v retail.cash_shift;
BEGIN
  PERFORM retail.require_actor(p_tenant,p_store,p_actor);
  IF p_request IS NULL OR p_register IS NULL OR p_opening IS NULL OR p_opening<0 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SHIFT_OPEN';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('open:'||p_tenant::text||':'||p_store::text||':'||p_request::text,0));
  SELECT * INTO v FROM retail.cash_shift WHERE tenant_id=p_tenant AND store_id=p_store AND open_request_id=p_request;
  IF FOUND THEN
    IF ROW(v.register_id,v.actor_id,v.opening_minor) IS DISTINCT FROM ROW(p_register,p_actor,p_opening) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN v;
  END IF;
  PERFORM 1 FROM retail.register WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_register AND active FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='REGISTER_UNAVAILABLE'; END IF;
  INSERT INTO retail.cash_shift(tenant_id,store_id,register_id,actor_id,open_request_id,opening_minor)
  VALUES(p_tenant,p_store,p_register,p_actor,p_request,p_opening) RETURNING * INTO v;
  RETURN v;
END $$;
CREATE FUNCTION retail.checkout_cash(p_tenant uuid,p_store uuid,p_shift uuid,p_actor uuid,p_request uuid,p_lines jsonb,p_received bigint)
RETURNS retail.sale LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE
  v_sale retail.sale; v_shift retail.cash_shift; v_line jsonb; v_quotes jsonb:='[]'::jsonb;
  v_product uuid; v_qty bigint; v_expected bigint; v_price bigint; v_version bigint; v_unit retail.base_unit;
  v_line_total bigint; v_total bigint:=0; v_stock_request uuid;
BEGIN
  PERFORM retail.require_actor(p_tenant,p_store,p_actor);
  IF p_request IS NULL OR p_shift IS NULL OR p_received IS NULL OR p_received<0 OR p_lines IS NULL OR jsonb_typeof(p_lines)<>'array' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT';
  END IF;
  IF jsonb_array_length(p_lines) NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT_LINES'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||p_tenant::text||':'||p_store::text||':'||p_request::text,0));
  SELECT * INTO v_sale FROM retail.sale WHERE tenant_id=p_tenant AND store_id=p_store AND request_id=p_request;
  IF FOUND THEN
    IF ROW(v_sale.shift_id,v_sale.actor_id,v_sale.request_lines,v_sale.cash_received_minor) IS DISTINCT FROM ROW(p_shift,p_actor,p_lines,p_received) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN v_sale;
  END IF;
  SELECT * INTO v_shift FROM retail.cash_shift WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_shift FOR UPDATE;
  IF NOT FOUND OR v_shift.actor_id<>p_actor THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SHIFT_FORBIDDEN'; END IF;
  IF v_shift.closed_at IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_CLOSED'; END IF;
  FOR v_line IN SELECT value FROM jsonb_array_elements(p_lines) LOOP
    IF jsonb_typeof(v_line)<>'object' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT_LINE'; END IF;
    IF NOT (v_line ?& ARRAY['product_id','quantity','price_version']) OR (v_line - ARRAY['product_id','quantity','price_version'])<>'{}'::jsonb
       OR jsonb_typeof(v_line->'product_id')<>'string' OR jsonb_typeof(v_line->'quantity')<>'string' OR jsonb_typeof(v_line->'price_version')<>'string'
       OR (v_line->>'product_id') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
       OR (v_line->>'quantity') !~ '^[1-9][0-9]{0,18}$' OR (v_line->>'price_version') !~ '^[1-9][0-9]{0,18}$' THEN
       RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT_LINE';
    END IF;
  END LOOP;
  IF (SELECT count(DISTINCT value->>'product_id') FROM jsonb_array_elements(p_lines))<>jsonb_array_length(p_lines) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='DUPLICATE_CHECKOUT_PRODUCT';
  END IF;
  -- Stable ordering for product locks across registers.
  FOR v_line IN SELECT value FROM jsonb_array_elements(p_lines) ORDER BY value->>'product_id' LOOP
    v_product:=(v_line->>'product_id')::uuid; v_qty:=(v_line->>'quantity')::bigint; v_expected:=(v_line->>'price_version')::bigint;
    SELECT p.price_minor,c.version,x.base_unit INTO v_price,v_version,v_unit
    FROM retail.current_price c JOIN retail.product_price p USING(tenant_id,store_id,product_id,version)
    JOIN retail.product x ON x.tenant_id=c.tenant_id AND x.id=c.product_id
    WHERE c.tenant_id=p_tenant AND c.store_id=p_store AND c.product_id=v_product AND x.active FOR SHARE OF c,x;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PRICE_UNAVAILABLE'; END IF;
    IF v_version<>v_expected THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='STALE_PRICE'; END IF;
    v_line_total:=round(v_price::numeric*v_qty / CASE WHEN v_unit='GRAM' THEN 1000 ELSE 1 END)::bigint;
    v_total:=v_total+v_line_total;
    v_quotes:=v_quotes||jsonb_build_array(jsonb_build_object('product',v_product,'quantity',v_qty,'price_version',v_version,'unit',v_unit,'price',v_price,'total',v_line_total));
  END LOOP;
  IF p_received<v_total THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INSUFFICIENT_CASH'; END IF;
  INSERT INTO retail.sale(tenant_id,store_id,request_id,shift_id,actor_id,request_lines,total_minor,cash_received_minor,change_minor)
  VALUES(p_tenant,p_store,p_request,p_shift,p_actor,p_lines,v_total,p_received,p_received-v_total) RETURNING * INTO v_sale;
  FOR v_line IN SELECT value FROM jsonb_array_elements(v_quotes) LOOP
    v_stock_request:=gen_random_uuid();
    PERFORM retail.apply_stock_movement(p_tenant,p_store,(v_line->>'product')::uuid,v_stock_request,p_actor,'SELL',(v_line->>'quantity')::bigint,'sale:'||v_sale.id::text);
    INSERT INTO retail.sale_line(tenant_id,store_id,sale_id,product_id,price_version,base_unit,quantity,unit_price_minor,line_total_minor,stock_request_id)
    VALUES(p_tenant,p_store,v_sale.id,(v_line->>'product')::uuid,(v_line->>'price_version')::bigint,(v_line->>'unit')::retail.base_unit,(v_line->>'quantity')::bigint,(v_line->>'price')::bigint,(v_line->>'total')::bigint,v_stock_request);
  END LOOP;
  INSERT INTO retail.cash_movement(tenant_id,store_id,request_id,shift_id,actor_id,kind,amount_minor,reason,sale_id)
  VALUES(p_tenant,p_store,gen_random_uuid(),p_shift,p_actor,'SALE',v_total,'cash sale',v_sale.id);
  RETURN v_sale;
END $$;
CREATE FUNCTION retail.record_cash_movement(p_tenant uuid,p_store uuid,p_shift uuid,p_actor uuid,p_request uuid,p_kind retail.cash_kind,p_amount bigint,p_reason text)
RETURNS retail.cash_movement LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE v retail.cash_movement; sh retail.cash_shift;
BEGIN
  IF retail.require_actor(p_tenant,p_store,p_actor)<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='CASH_ADMIN_REQUIRED'; END IF;
  IF p_shift IS NULL OR p_request IS NULL OR p_kind IS NULL OR p_kind='SALE' OR p_amount IS NULL OR p_amount<=0 OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CASH_MOVEMENT';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('cash:'||p_tenant::text||':'||p_store::text||':'||p_request::text,0));
  SELECT * INTO v FROM retail.cash_movement WHERE tenant_id=p_tenant AND store_id=p_store AND request_id=p_request;
  IF FOUND THEN
    IF ROW(v.shift_id,v.actor_id,v.kind,v.amount_minor,v.reason) IS DISTINCT FROM ROW(p_shift,p_actor,p_kind,p_amount,p_reason) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN v;
  END IF;
  SELECT * INTO sh FROM retail.cash_shift WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_shift FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SHIFT_FORBIDDEN'; END IF;
  IF sh.closed_at IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_CLOSED'; END IF;
  INSERT INTO retail.cash_movement(tenant_id,store_id,request_id,shift_id,actor_id,kind,amount_minor,reason)
  VALUES(p_tenant,p_store,p_request,p_shift,p_actor,p_kind,p_amount,p_reason) RETURNING * INTO v;
  RETURN v;
END $$;
CREATE FUNCTION retail.close_cash_shift(p_tenant uuid,p_store uuid,p_shift uuid,p_actor uuid,p_request uuid,p_counted bigint)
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
  SELECT (v.opening_minor+COALESCE(sum(CASE WHEN kind IN ('SALE','ENTRY') THEN amount_minor ELSE -amount_minor END),0))::bigint
  INTO expected FROM retail.cash_movement WHERE tenant_id=p_tenant AND store_id=p_store AND shift_id=p_shift;
  UPDATE retail.cash_shift SET close_request_id=p_request,closed_at=clock_timestamp(),close_actor_id=p_actor,expected_minor=expected,counted_minor=p_counted,difference_minor=p_counted-expected
  WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_shift RETURNING * INTO v;
  INSERT INTO retail.outbox(tenant_id,store_id,event_type,aggregate_id,payload)
  VALUES(p_tenant,p_store,'cash.shift.closed.v1',p_shift,jsonb_build_object('shift_id',p_shift,'expected_minor',v.expected_minor::text,'counted_minor',v.counted_minor::text,'difference_minor',v.difference_minor::text,'closed_at',v.closed_at));
  RETURN v;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
