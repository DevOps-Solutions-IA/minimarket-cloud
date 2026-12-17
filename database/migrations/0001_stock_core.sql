-- Canonical initial SQL migration. Adopt this history into Prisma; never run a second baseline.
BEGIN;
CREATE SCHEMA retail;
REVOKE ALL ON SCHEMA retail FROM PUBLIC;
CREATE TYPE retail.staff_role AS ENUM ('ADMIN','CASHIER');
CREATE TYPE retail.base_unit AS ENUM ('EACH','GRAM');
CREATE TYPE retail.stock_kind AS ENUM ('RECEIVE','SELL','RETURN','WASTE','ADJUST','RESERVE','RELEASE','CONSUME_RESERVED');

CREATE TABLE retail.tenant (
  id uuid PRIMARY KEY, name text NOT NULL CHECK (length(btrim(name)) BETWEEN 1 AND 200)
);
CREATE TABLE retail.store (
  tenant_id uuid NOT NULL REFERENCES retail.tenant(id), id uuid NOT NULL,
  name text NOT NULL CHECK (length(btrim(name)) BETWEEN 1 AND 200),
  PRIMARY KEY (tenant_id,id)
);
CREATE TABLE retail.staff (
  tenant_id uuid NOT NULL REFERENCES retail.tenant(id), id uuid NOT NULL,
  role retail.staff_role NOT NULL, active boolean NOT NULL DEFAULT true,
  PRIMARY KEY (tenant_id,id)
);
CREATE TABLE retail.staff_store (
  tenant_id uuid NOT NULL, store_id uuid NOT NULL, staff_id uuid NOT NULL,
  active boolean NOT NULL DEFAULT true,
  PRIMARY KEY (tenant_id,store_id,staff_id),
  FOREIGN KEY (tenant_id,store_id) REFERENCES retail.store(tenant_id,id),
  FOREIGN KEY (tenant_id,staff_id) REFERENCES retail.staff(tenant_id,id)
);
CREATE TABLE retail.product (
  tenant_id uuid NOT NULL REFERENCES retail.tenant(id), id uuid NOT NULL,
  sku text NOT NULL CHECK (length(btrim(sku)) BETWEEN 1 AND 100 AND sku=btrim(sku)),
  name text NOT NULL CHECK (length(btrim(name)) BETWEEN 1 AND 200),
  base_unit retail.base_unit NOT NULL, active boolean NOT NULL DEFAULT true,
  PRIMARY KEY (tenant_id,id), UNIQUE (tenant_id,sku)
);
CREATE TABLE retail.product_code (
  tenant_id uuid NOT NULL, product_id uuid NOT NULL,
  code text NOT NULL CHECK (length(btrim(code)) BETWEEN 1 AND 100 AND code=btrim(code)),
  kind text NOT NULL CHECK (kind IN ('EAN','PLU','ALTERNATE')),
  PRIMARY KEY (tenant_id,code),
  FOREIGN KEY (tenant_id,product_id) REFERENCES retail.product(tenant_id,id)
);
CREATE TABLE retail.stock_balance (
  tenant_id uuid NOT NULL, store_id uuid NOT NULL, product_id uuid NOT NULL,
  on_hand bigint NOT NULL DEFAULT 0, reserved bigint NOT NULL DEFAULT 0,
  version bigint NOT NULL DEFAULT 0 CHECK (version>=0),
  PRIMARY KEY (tenant_id,store_id,product_id),
  FOREIGN KEY (tenant_id,store_id) REFERENCES retail.store(tenant_id,id),
  FOREIGN KEY (tenant_id,product_id) REFERENCES retail.product(tenant_id,id),
  CHECK (on_hand>=0 AND reserved>=0 AND reserved<=on_hand)
);
CREATE TABLE retail.stock_movement (
  tenant_id uuid NOT NULL, store_id uuid NOT NULL, product_id uuid NOT NULL,
  request_id uuid NOT NULL, actor_id uuid NOT NULL, kind retail.stock_kind NOT NULL,
  quantity bigint NOT NULL CHECK (quantity<>0), reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 1 AND 500),
  physical_delta bigint NOT NULL, reserved_delta bigint NOT NULL,
  physical_after bigint NOT NULL, reserved_after bigint NOT NULL,
  balance_version bigint NOT NULL CHECK (balance_version>0),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (tenant_id,store_id,request_id),
  UNIQUE (tenant_id,store_id,product_id,balance_version),
  FOREIGN KEY (tenant_id,store_id,product_id) REFERENCES retail.stock_balance(tenant_id,store_id,product_id),
  FOREIGN KEY (tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
  CHECK (physical_after>=0 AND reserved_after>=0 AND reserved_after<=physical_after),
  CHECK (physical_delta<>0 OR reserved_delta<>0)
);
CREATE INDEX stock_movement_product_history ON retail.stock_movement(tenant_id,store_id,product_id,balance_version DESC);
CREATE FUNCTION retail.reject_ledger_mutation() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='IMMUTABLE_STOCK_LEDGER';
END;
$$;
CREATE TRIGGER stock_movement_immutable BEFORE UPDATE OR DELETE ON retail.stock_movement
FOR EACH ROW EXECUTE FUNCTION retail.reject_ledger_mutation();
CREATE TRIGGER stock_movement_no_truncate BEFORE TRUNCATE ON retail.stock_movement
FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_ledger_mutation();
CREATE FUNCTION retail.reject_unit_change() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
BEGIN
  IF NEW.base_unit IS DISTINCT FROM OLD.base_unit THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='BASE_UNIT_IMMUTABLE';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER product_unit_immutable BEFORE UPDATE OF base_unit ON retail.product
FOR EACH ROW EXECUTE FUNCTION retail.reject_unit_change();

-- Call only from an authenticated application service. Actor identity must come from
-- the verified session, never a client-supplied actor. A non-login owner and least
-- privilege runtime grant are part of B02; no grants to PUBLIC.
CREATE FUNCTION retail.apply_stock_movement(
  p_tenant uuid, p_store uuid, p_product uuid, p_request uuid,
  p_actor uuid, p_kind retail.stock_kind, p_quantity bigint, p_reason text
) RETURNS retail.stock_movement
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE
  v_role retail.staff_role;
  v_active boolean;
  v_prior retail.stock_movement;
  v_balance retail.stock_balance;
  v_result retail.stock_movement;
  v_physical bigint:=0;
  v_reserved bigint:=0;
BEGIN
  IF p_tenant IS NULL OR p_store IS NULL OR p_product IS NULL OR p_request IS NULL
     OR p_actor IS NULL OR p_kind IS NULL OR p_quantity IS NULL OR p_quantity=0
     OR (p_kind<>'ADJUST' AND p_quantity<0)
     OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STOCK_COMMAND';
  END IF;
  SELECT a.role INTO v_role FROM retail.staff AS a
  JOIN retail.staff_store AS m ON m.tenant_id=a.tenant_id AND m.staff_id=a.id
  WHERE a.tenant_id=p_tenant AND a.id=p_actor AND m.store_id=p_store AND a.active AND m.active
  FOR SHARE OF a,m;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='STOCK_ACTOR_FORBIDDEN'; END IF;
  IF v_role='CASHIER' AND p_kind NOT IN ('SELL','RESERVE','RELEASE','CONSUME_RESERVED') THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='STOCK_ROLE_FORBIDDEN';
  END IF;

  -- Serialize the scoped request key before acquiring a balance row. Hash collision
  -- can only add contention, not alias request records: full UUIDs are compared below.
  PERFORM pg_advisory_xact_lock(hashtextextended(p_tenant::text||':'||p_store::text||':'||p_request::text,0));
  SELECT * INTO v_prior FROM retail.stock_movement
  WHERE tenant_id=p_tenant AND store_id=p_store AND request_id=p_request;
  IF FOUND THEN
    IF ROW(v_prior.product_id,v_prior.actor_id,v_prior.kind,v_prior.quantity,v_prior.reason)
       IS DISTINCT FROM ROW(p_product,p_actor,p_kind,p_quantity,p_reason) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN v_prior;
  END IF;
  SELECT active INTO v_active FROM retail.product WHERE tenant_id=p_tenant AND id=p_product FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PRODUCT_NOT_FOUND'; END IF;
  IF NOT v_active AND p_kind IN ('RECEIVE','SELL','RESERVE') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PRODUCT_INACTIVE';
  END IF;

  CASE p_kind
    WHEN 'RECEIVE' THEN v_physical:=p_quantity;
    WHEN 'RETURN' THEN v_physical:=p_quantity;
    WHEN 'SELL' THEN v_physical:=-p_quantity;
    WHEN 'WASTE' THEN v_physical:=-p_quantity;
    WHEN 'ADJUST' THEN v_physical:=p_quantity;
    WHEN 'RESERVE' THEN v_reserved:=p_quantity;
    WHEN 'RELEASE' THEN v_reserved:=-p_quantity;
    WHEN 'CONSUME_RESERVED' THEN v_physical:=-p_quantity; v_reserved:=-p_quantity;
  END CASE;

  INSERT INTO retail.stock_balance(tenant_id,store_id,product_id)
  VALUES(p_tenant,p_store,p_product) ON CONFLICT DO NOTHING;
  SELECT * INTO STRICT v_balance FROM retail.stock_balance
  WHERE tenant_id=p_tenant AND store_id=p_store AND product_id=p_product FOR UPDATE;
  IF v_balance.on_hand+v_physical<0 OR v_balance.reserved+v_reserved<0
     OR v_balance.reserved+v_reserved>v_balance.on_hand+v_physical THEN
    RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='INSUFFICIENT_AVAILABLE_STOCK';
  END IF;
  UPDATE retail.stock_balance SET on_hand=on_hand+v_physical,reserved=reserved+v_reserved,version=version+1
  WHERE tenant_id=p_tenant AND store_id=p_store AND product_id=p_product RETURNING * INTO v_balance;
  INSERT INTO retail.stock_movement(tenant_id,store_id,product_id,request_id,actor_id,kind,quantity,reason,
    physical_delta,reserved_delta,physical_after,reserved_after,balance_version)
  VALUES(p_tenant,p_store,p_product,p_request,p_actor,p_kind,p_quantity,p_reason,
    v_physical,v_reserved,v_balance.on_hand,v_balance.reserved,v_balance.version)
  RETURNING * INTO v_result;
  RETURN v_result;
END;
$$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
CREATE VIEW retail.stock_reconciliation AS
SELECT b.tenant_id,b.store_id,b.product_id,b.on_hand,b.reserved,b.version,
       COALESCE(sum(m.physical_delta),0) AS ledger_physical,
       COALESCE(sum(m.reserved_delta),0) AS ledger_reserved,
       count(m.request_id) AS movement_count,
       b.on_hand=COALESCE(sum(m.physical_delta),0) AND
       b.reserved=COALESCE(sum(m.reserved_delta),0) AND b.version=count(m.request_id) AS reconciled
FROM retail.stock_balance AS b LEFT JOIN retail.stock_movement AS m
USING (tenant_id,store_id,product_id)
GROUP BY b.tenant_id,b.store_id,b.product_id,b.on_hand,b.reserved,b.version;
COMMIT;
