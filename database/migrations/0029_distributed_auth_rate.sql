-- B02/B20: bounded durable admission shared by login and recovery; no business data changed.
BEGIN;
CREATE TABLE retail.auth_rate_bucket (
  slot integer PRIMARY KEY CHECK(slot BETWEEN 0 AND 4096),
  kind text,
  digest text CHECK(digest ~ '^[0-9a-f]{64}$'),
  expires_at timestamptz,
  attempts integer NOT NULL DEFAULT 0,
  CHECK(
    (slot=0 AND kind IS NOT DISTINCT FROM 'GUARD' AND expires_at IS NULL AND attempts=0)
    OR (slot>0 AND (
      (kind IS NULL AND digest IS NULL AND expires_at IS NULL AND attempts=0)
      OR (kind IS NOT NULL AND digest IS NOT NULL AND expires_at IS NOT NULL AND
          ((kind='IP' AND attempts BETWEEN 1 AND 30) OR (kind='ACCOUNT' AND attempts BETWEEN 1 AND 8)))
    ))
  )
);
-- The permanent guard row serializes only the short database admission, not Argon2.
INSERT INTO retail.auth_rate_bucket(slot,kind) VALUES(0,'GUARD');
INSERT INTO retail.auth_rate_bucket(slot) SELECT generate_series(1,4096);
CREATE UNIQUE INDEX auth_rate_bucket_key ON retail.auth_rate_bucket(kind,digest) WHERE slot>0 AND digest IS NOT NULL;
CREATE INDEX auth_rate_bucket_expiry ON retail.auth_rate_bucket(expires_at NULLS FIRST,slot) WHERE slot>0;

-- Private helper; only called after the guard row is locked. No caller-supplied limits.
CREATE FUNCTION retail.auth_rate_take(p_kind text,p_digest text,p_now timestamptz)
RETURNS boolean LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE b retail.auth_rate_bucket%ROWTYPE; max_attempts integer;
BEGIN
  max_attempts:=CASE p_kind WHEN 'IP' THEN 30 WHEN 'ACCOUNT' THEN 8 ELSE NULL END;
  IF max_attempts IS NULL OR p_digest IS NULL OR p_digest !~ '^[0-9a-f]{64}$' OR p_now IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_AUTH_RATE_INPUT';
  END IF;
  SELECT * INTO b FROM retail.auth_rate_bucket
    WHERE slot>0 AND kind=p_kind AND digest=p_digest;
  IF FOUND THEN
    IF b.expires_at>p_now THEN
      IF b.attempts>=max_attempts THEN RETURN false; END IF;
      UPDATE retail.auth_rate_bucket SET attempts=attempts+1 WHERE slot=b.slot;
      RETURN true;
    END IF;
  ELSE
    SELECT * INTO b FROM retail.auth_rate_bucket
      WHERE slot>0 AND (expires_at IS NULL OR expires_at<=p_now)
      ORDER BY expires_at NULLS FIRST,slot LIMIT 1;
    IF NOT FOUND THEN RETURN false; END IF;
  END IF;
  -- Only expired/empty transient admission slots are reused; no DELETE or historical ledger mutation.
  UPDATE retail.auth_rate_bucket SET kind=p_kind,digest=p_digest,expires_at=p_now+interval '60 seconds',attempts=1 WHERE slot=b.slot;
  RETURN true;
END $$;

CREATE FUNCTION retail.auth_rate_admit(p_key_id text,p_ip text,p_account text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE key_id text; now_at timestamptz;
BEGIN
  IF p_key_id IS NULL OR p_key_id !~ '^[0-9a-f]{64}$' OR p_ip IS NULL OR p_ip !~ '^[0-9a-f]{64}$'
     OR p_account IS NULL OR p_account !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_AUTH_RATE_INPUT';
  END IF;
  SELECT digest INTO key_id FROM retail.auth_rate_bucket WHERE slot=0 AND kind='GUARD' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='AUTH_RATE_GUARD_MISSING'; END IF;
  -- Bind the deployment key; a divergent replica must fail closed, never split counters.
  IF key_id IS NULL THEN
    UPDATE retail.auth_rate_bucket SET digest=p_key_id WHERE slot=0;
  ELSIF key_id IS DISTINCT FROM p_key_id THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='AUTH_RATE_KEY_MISMATCH';
  END IF;
  now_at:=clock_timestamp();
  -- Every well-formed request that reaches the account gate consumes its IP budget,
  -- including requests against an already exhausted account. Neither denial extends expiry.
  IF NOT retail.auth_rate_take('IP',p_ip,now_at) THEN RETURN false; END IF;
  RETURN retail.auth_rate_take('ACCOUNT',p_account,now_at);
END $$;
REVOKE ALL ON retail.auth_rate_bucket FROM PUBLIC;
REVOKE ALL ON FUNCTION retail.auth_rate_take(text,text,timestamptz),retail.auth_rate_admit(text,text,text) FROM PUBLIC;
COMMIT;
