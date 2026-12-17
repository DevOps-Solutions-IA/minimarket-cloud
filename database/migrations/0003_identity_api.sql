-- Additive identity and authenticated command boundary. No default accounts or passwords.
BEGIN;
CREATE TABLE retail.credential (
  tenant_id uuid NOT NULL, staff_id uuid NOT NULL,
  username text NOT NULL CHECK(username ~ '^[a-z0-9][a-z0-9._-]{2,63}$'),
  password_hash text NOT NULL CHECK(length(password_hash) BETWEEN 40 AND 512 AND password_hash LIKE '$argon2id$%'),
  mfa_ciphertext text CHECK(length(mfa_ciphertext) BETWEEN 50 AND 512),
  version bigint NOT NULL DEFAULT 1 CHECK(version>0),
  last_mfa_step bigint,
  PRIMARY KEY(tenant_id,staff_id), UNIQUE(tenant_id,username),
  FOREIGN KEY(tenant_id,staff_id) REFERENCES retail.staff(tenant_id,id)
);
CREATE TABLE retail.auth_session (
  token_hash text PRIMARY KEY CHECK(token_hash ~ '^[0-9a-f]{64}$'),
  tenant_id uuid NOT NULL, store_id uuid NOT NULL, staff_id uuid NOT NULL,
  credential_version bigint NOT NULL, role retail.staff_role NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(), expires_at timestamptz NOT NULL,
  revoked_at timestamptz,
  FOREIGN KEY(tenant_id,store_id,staff_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
  FOREIGN KEY(tenant_id,staff_id) REFERENCES retail.credential(tenant_id,staff_id),
  CHECK(expires_at>created_at)
);
CREATE INDEX auth_session_staff ON retail.auth_session(tenant_id,staff_id,expires_at);
-- Invalidate old sessions even if membership is later re-enabled.
CREATE FUNCTION retail.revoke_staff_sessions() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
BEGIN
  IF NEW.active IS DISTINCT FROM OLD.active OR NEW.role IS DISTINCT FROM OLD.role THEN
    UPDATE retail.auth_session SET revoked_at=clock_timestamp()
      WHERE tenant_id=OLD.tenant_id AND staff_id=OLD.id AND revoked_at IS NULL;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER revoke_staff_sessions AFTER UPDATE ON retail.staff FOR EACH ROW EXECUTE FUNCTION retail.revoke_staff_sessions();
CREATE FUNCTION retail.revoke_membership_sessions() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
BEGIN
  IF NEW.active IS DISTINCT FROM OLD.active THEN
    UPDATE retail.auth_session SET revoked_at=clock_timestamp()
      WHERE tenant_id=OLD.tenant_id AND store_id=OLD.store_id AND staff_id=OLD.staff_id AND revoked_at IS NULL;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER revoke_membership_sessions AFTER UPDATE ON retail.staff_store FOR EACH ROW EXECUTE FUNCTION retail.revoke_membership_sessions();
CREATE FUNCTION retail.guard_credential_version() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
BEGIN
  IF ROW(NEW.username,NEW.password_hash,NEW.mfa_ciphertext) IS DISTINCT FROM ROW(OLD.username,OLD.password_hash,OLD.mfa_ciphertext) THEN
    NEW.version:=OLD.version+1;
    NEW.last_mfa_step:=NULL;
  ELSIF NEW.version IS DISTINCT FROM OLD.version THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CREDENTIAL_VERSION';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER credential_version BEFORE UPDATE ON retail.credential FOR EACH ROW EXECUTE FUNCTION retail.guard_credential_version();

CREATE FUNCTION retail.auth_lookup(p_tenant uuid,p_store uuid,p_user text)
RETURNS TABLE(staff_id uuid, role retail.staff_role, password_hash text,mfa_ciphertext text,version bigint)
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
 SELECT c.staff_id,a.role,c.password_hash,c.mfa_ciphertext,c.version
 FROM retail.credential c JOIN retail.staff a ON a.tenant_id=c.tenant_id AND a.id=c.staff_id
 JOIN retail.staff_store m ON m.tenant_id=c.tenant_id AND m.staff_id=c.staff_id
 WHERE c.tenant_id=p_tenant AND m.store_id=p_store AND c.username=p_user AND a.active AND m.active;
$$;
-- The trusted authentication service verifies Argon2id and TOTP before invoking issuance.
CREATE FUNCTION retail.auth_issue(p_tenant uuid,p_store uuid,p_staff uuid,p_version bigint,p_role retail.staff_role,p_hash text,p_step bigint)
RETURNS timestamptz LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE c retail.credential; r retail.staff_role; until_at timestamptz;
BEGIN
  r:=retail.require_actor(p_tenant,p_store,p_staff);
  SELECT * INTO c FROM retail.credential WHERE tenant_id=p_tenant AND staff_id=p_staff FOR UPDATE;
  IF NOT FOUND OR c.version IS DISTINCT FROM p_version OR r IS DISTINCT FROM p_role THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='AUTH_DENIED';
  END IF;
  IF r='ADMIN' OR c.mfa_ciphertext IS NOT NULL THEN
    IF c.mfa_ciphertext IS NULL OR p_step IS NULL OR p_step<0 OR
       abs(p_step-floor(extract(epoch FROM clock_timestamp())/30)::bigint)>1 OR
       (c.last_mfa_step IS NOT NULL AND p_step<=c.last_mfa_step) THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='AUTH_DENIED';
    END IF;
    UPDATE retail.credential SET last_mfa_step=p_step WHERE tenant_id=p_tenant AND staff_id=p_staff;
  ELSIF p_step IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='AUTH_DENIED';
  END IF;
  until_at:=clock_timestamp()+CASE WHEN r='ADMIN' THEN interval '1 hour' ELSE interval '8 hours' END;
  INSERT INTO retail.auth_session(token_hash,tenant_id,store_id,staff_id,credential_version,role,expires_at)
  VALUES(p_hash,p_tenant,p_store,p_staff,p_version,r,until_at);
  RETURN until_at;
END $$;
CREATE FUNCTION retail.auth_identity(p_hash text)
RETURNS TABLE(tenant_id uuid,store_id uuid,staff_id uuid,role retail.staff_role)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
BEGIN
  RETURN QUERY SELECT s.tenant_id,s.store_id,s.staff_id,s.role
  FROM retail.auth_session s
  JOIN retail.credential c ON c.tenant_id=s.tenant_id AND c.staff_id=s.staff_id
  JOIN retail.staff a ON a.tenant_id=s.tenant_id AND a.id=s.staff_id
  JOIN retail.staff_store m ON m.tenant_id=s.tenant_id AND m.store_id=s.store_id AND m.staff_id=s.staff_id
  WHERE s.token_hash=p_hash AND s.revoked_at IS NULL AND s.expires_at>clock_timestamp()
    AND c.version=s.credential_version AND a.active AND m.active AND a.role=s.role
  FOR SHARE OF s,c,a,m;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SESSION_INVALID'; END IF;
END $$;
CREATE FUNCTION retail.auth_revoke(p_hash text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
BEGIN
  UPDATE retail.auth_session SET revoked_at=clock_timestamp() WHERE token_hash=p_hash AND revoked_at IS NULL;
  RETURN FOUND;
END $$;

-- All commercial functions derive actor, tenant and store from the session. They hold
-- session/credential/membership locks through the transaction, serializing revocation.
CREATE FUNCTION retail.api_catalog(p_hash text,p_after uuid,p_limit integer)
RETURNS TABLE(id uuid,sku text,name text,base_unit retail.base_unit,price_minor text,price_version text,available text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_LIMIT'; END IF;
 RETURN QUERY SELECT p.id,p.sku,p.name,p.base_unit,pr.price_minor::text,c.version::text,(COALESCE(b.on_hand,0)-COALESCE(b.reserved,0))::text
 FROM retail.product p JOIN retail.current_price c ON c.tenant_id=p.tenant_id AND c.product_id=p.id AND c.store_id=a.store_id
 JOIN retail.product_price pr ON pr.tenant_id=c.tenant_id AND pr.store_id=c.store_id AND pr.product_id=c.product_id AND pr.version=c.version
 LEFT JOIN retail.stock_balance b ON b.tenant_id=p.tenant_id AND b.store_id=a.store_id AND b.product_id=p.id
 WHERE p.tenant_id=a.tenant_id AND p.active AND (p_after IS NULL OR p.id>p_after)
 ORDER BY p.id LIMIT p_limit;
END $$;
CREATE FUNCTION retail.api_open(p_hash text,p_register uuid,p_request uuid,p_opening bigint)
RETURNS TABLE(id uuid,opened_at timestamptz,opening_minor text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; s retail.cash_shift;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 s:=retail.open_cash_shift(a.tenant_id,a.store_id,p_register,a.staff_id,p_request,p_opening);
 -- Replayed opening must not disclose a later close snapshot.
 RETURN QUERY SELECT s.id,s.opened_at,s.opening_minor::text;
END $$;
CREATE FUNCTION retail.api_checkout(p_hash text,p_shift uuid,p_request uuid,p_lines jsonb,p_received bigint)
RETURNS TABLE(id uuid,total_minor text,change_minor text,currency text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; s retail.sale;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 s:=retail.checkout_cash(a.tenant_id,a.store_id,p_shift,a.staff_id,p_request,p_lines,p_received);
 RETURN QUERY SELECT s.id,s.total_minor::text,s.change_minor::text,s.currency;
END $$;
CREATE FUNCTION retail.api_close(p_hash text,p_shift uuid,p_request uuid,p_counted bigint)
RETURNS TABLE(id uuid,expected_minor text,counted_minor text,difference_minor text,closed_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; s retail.cash_shift;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 s:=retail.close_cash_shift(a.tenant_id,a.store_id,p_shift,a.staff_id,p_request,p_counted);
 RETURN QUERY SELECT s.id,s.expected_minor::text,s.counted_minor::text,s.difference_minor::text,s.closed_at;
END $$;
CREATE FUNCTION retail.api_cash_movement(p_hash text,p_shift uuid,p_request uuid,p_kind retail.cash_kind,p_amount bigint,p_reason text)
RETURNS TABLE(request_id uuid,kind retail.cash_kind,amount_minor text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; m retail.cash_movement;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='CASH_ADMIN_REQUIRED'; END IF;
 m:=retail.record_cash_movement(a.tenant_id,a.store_id,p_shift,a.staff_id,p_request,p_kind,p_amount,p_reason);
 RETURN QUERY SELECT m.request_id,m.kind,m.amount_minor::text;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
