BEGIN;
-- Capture immutable report facts in the same transaction as a new closure.
CREATE TABLE retail.closure_report (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,kind text NOT NULL CHECK(kind IN ('SHIFT','DAY')),
 closure_id uuid NOT NULL, captured_at timestamptz NOT NULL, snapshot jsonb NOT NULL,
 PRIMARY KEY(tenant_id,store_id,kind,closure_id),
 FOREIGN KEY(tenant_id,store_id) REFERENCES retail.store(tenant_id,id)
);
CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.closure_report FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.closure_report FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE FUNCTION retail.report_inventory(p_tenant uuid,p_store uuid,p_at timestamptz)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=pg_catalog,retail,pg_temp AS $$
 WITH facts AS (
 SELECT p.id,p.sku,p.name,p.base_unit::text AS unit,b.on_hand,b.reserved,v.value_minor,v.minimum,
 CASE WHEN v.product_id IS NULL THEN NULL ELSE coalesce(l.free,0) END AS available
 FROM retail.product p JOIN retail.stock_balance b ON b.tenant_id=p.tenant_id AND b.product_id=p.id AND b.store_id=p_store
 LEFT JOIN retail.stock_value v ON v.tenant_id=b.tenant_id AND v.store_id=b.store_id AND v.product_id=b.product_id
 LEFT JOIN LATERAL (SELECT sum(remaining-reserved) FILTER(WHERE expires_on IS NULL OR expires_on>=(p_at AT TIME ZONE 'America/Bogota')::date) AS free FROM retail.stock_lot WHERE tenant_id=b.tenant_id AND store_id=b.store_id AND product_id=b.product_id) l ON true
 WHERE p.tenant_id=p_tenant AND (p.active OR b.on_hand>0)
 ), classified AS (
 SELECT *,CASE WHEN available IS NULL THEN 'UNKNOWN' WHEN available=0 THEN 'OUT' WHEN available<=minimum THEN 'LOW' ELSE 'NORMAL' END AS state FROM facts
 )
 SELECT jsonb_build_object('knownValueMinor',coalesce(sum(value_minor),0)::text,'unknownValuationCount',count(*) FILTER(WHERE value_minor IS NULL)::text,
 'productCount',count(*)::text,'outCount',count(*) FILTER(WHERE state='OUT')::text,'lowCount',count(*) FILTER(WHERE state='LOW')::text,
 'exceptions',coalesce(jsonb_agg(jsonb_build_object('sku',sku,'name',name,'unit',unit,'onHand',on_hand::text,'reserved',reserved::text,'available',available::text,'minimum',minimum::text,'state',state) ORDER BY sku,id) FILTER(WHERE state<>'NORMAL'),'[]'::jsonb))
 FROM classified;
$$;
CREATE FUNCTION retail.capture_shift_report() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE facts jsonb; cash jsonb; sales jsonb; refunds jsonb; identity jsonb; at_time timestamptz:=clock_timestamp();
BEGIN
 IF NEW.closed_at IS NULL OR (TG_OP='UPDATE' AND OLD.closed_at IS NOT NULL) THEN RETURN NEW; END IF;
 SELECT jsonb_build_object('store',st.name,'register',r.name,'cashier',coalesce(c.username,NEW.actor_id::text),'closedBy',coalesce(cc.username,NEW.close_actor_id::text)) INTO STRICT identity
 FROM retail.store st JOIN retail.register r ON r.tenant_id=st.tenant_id AND r.store_id=st.id AND r.id=NEW.register_id
 LEFT JOIN retail.credential c ON c.tenant_id=st.tenant_id AND c.staff_id=NEW.actor_id
 LEFT JOIN retail.credential cc ON cc.tenant_id=st.tenant_id AND cc.staff_id=NEW.close_actor_id
 WHERE st.tenant_id=NEW.tenant_id AND st.id=NEW.store_id;
 SELECT jsonb_build_object('openingMinor',NEW.opening_minor::text,'salesMinor',coalesce(sum(amount_minor) FILTER(WHERE kind='SALE'),0)::text,'entriesMinor',coalesce(sum(amount_minor) FILTER(WHERE kind='ENTRY'),0)::text,'withdrawalsMinor',coalesce(sum(amount_minor) FILTER(WHERE kind='WITHDRAWAL'),0)::text,'expensesMinor',coalesce(sum(amount_minor) FILTER(WHERE kind='EXPENSE'),0)::text,'expectedMinor',NEW.expected_minor::text,'countedMinor',NEW.counted_minor::text,'differenceMinor',NEW.difference_minor::text)
 INTO cash FROM retail.cash_movement WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND shift_id=NEW.id;
 SELECT jsonb_build_object('grossSalesMinor',coalesce(sum(s.total_minor),0)::text,'cashSalesMinor',coalesce(sum(s.total_minor-s.noncash_minor),0)::text,'noncashSalesMinor',coalesce(sum(s.noncash_minor),0)::text,
 'cardMinor',(SELECT coalesce(sum(pc.amount_minor),0)::text FROM retail.sale_payment sp JOIN retail.payment_confirmation pc ON pc.tenant_id=sp.tenant_id AND pc.store_id=sp.store_id AND pc.id=sp.confirmation_id JOIN retail.sale sa ON sa.tenant_id=sp.tenant_id AND sa.store_id=sp.store_id AND sa.id=sp.sale_id WHERE sa.tenant_id=NEW.tenant_id AND sa.store_id=NEW.store_id AND sa.shift_id=NEW.id AND pc.method='CARD'),
 'transferMinor',(SELECT coalesce(sum(pc.amount_minor),0)::text FROM retail.sale_payment sp JOIN retail.payment_confirmation pc ON pc.tenant_id=sp.tenant_id AND pc.store_id=sp.store_id AND pc.id=sp.confirmation_id JOIN retail.sale sa ON sa.tenant_id=sp.tenant_id AND sa.store_id=sp.store_id AND sa.id=sp.sale_id WHERE sa.tenant_id=NEW.tenant_id AND sa.store_id=NEW.store_id AND sa.shift_id=NEW.id AND pc.method='TRANSFER'),
 'knownCostMinor',(SELECT coalesce(sum(sc.cost_minor),0)::text FROM retail.sale_cost sc JOIN retail.sale sa ON sa.tenant_id=sc.tenant_id AND sa.store_id=sc.store_id AND sa.id=sc.sale_id WHERE sa.tenant_id=NEW.tenant_id AND sa.store_id=NEW.store_id AND sa.shift_id=NEW.id),
 'unknownCostLines',(SELECT count(*)::text FROM retail.sale_cost sc JOIN retail.sale sa ON sa.tenant_id=sc.tenant_id AND sa.store_id=sc.store_id AND sa.id=sc.sale_id WHERE sa.tenant_id=NEW.tenant_id AND sa.store_id=NEW.store_id AND sa.shift_id=NEW.id AND sc.cost_minor IS NULL))
 INTO sales FROM retail.sale s WHERE s.tenant_id=NEW.tenant_id AND s.store_id=NEW.store_id AND s.shift_id=NEW.id;
 SELECT jsonb_build_object('refundMinor',coalesce(sum(refund_minor),0)::text,'cashRefundMinor',coalesce(sum(coalesce(cash_refund_minor,refund_minor)),0)::text,'returnedCostMinor',coalesce(sum(cost_minor),0)::text)
 INTO refunds FROM retail.sale_refund WHERE tenant_id=NEW.tenant_id AND store_id=NEW.store_id AND shift_id=NEW.id;
 facts:=jsonb_build_object('version',1,'kind','SHIFT','id',NEW.id,'capturedAt',at_time,'openedAt',NEW.opened_at,'closedAt',NEW.closed_at,'identity',identity,'cash',cash,'sales',sales,'refunds',refunds,'inventory',retail.report_inventory(NEW.tenant_id,NEW.store_id,at_time));
 INSERT INTO retail.closure_report VALUES(NEW.tenant_id,NEW.store_id,'SHIFT',NEW.id,at_time,facts);
 RETURN NEW;
END $$;
CREATE TRIGGER closure_report_capture AFTER INSERT OR UPDATE ON retail.cash_shift FOR EACH ROW EXECUTE FUNCTION retail.capture_shift_report();
CREATE FUNCTION retail.capture_day_report() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE identity jsonb; facts jsonb; at_time timestamptz:=clock_timestamp();
BEGIN
 SELECT jsonb_build_object('store',st.name,'closedBy',coalesce(c.username,NEW.actor_id::text)) INTO STRICT identity FROM retail.store st LEFT JOIN retail.credential c ON c.tenant_id=st.tenant_id AND c.staff_id=NEW.actor_id WHERE st.tenant_id=NEW.tenant_id AND st.id=NEW.store_id;
 facts:=jsonb_build_object('version',1,'kind','DAY','id',NEW.id,'capturedAt',at_time,'day',NEW.day,'identity',identity,'daily',NEW.snapshot,'inventory',retail.report_inventory(NEW.tenant_id,NEW.store_id,at_time));
 INSERT INTO retail.closure_report VALUES(NEW.tenant_id,NEW.store_id,'DAY',NEW.id,at_time,facts);
 INSERT INTO retail.outbox(tenant_id,store_id,event_type,aggregate_id,payload) VALUES(NEW.tenant_id,NEW.store_id,'cash.day.report.captured.v1',NEW.id,jsonb_build_object('reportKind','DAY','closureId',NEW.id,'day',NEW.day));
 RETURN NEW;
END $$;
CREATE TRIGGER closure_report_capture AFTER INSERT ON retail.daily_closure FOR EACH ROW EXECUTE FUNCTION retail.capture_day_report();
CREATE FUNCTION retail.api_closure_report(p_hash text,p_kind text,p_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 SELECT snapshot INTO result FROM retail.closure_report WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND kind=p_kind AND closure_id=p_id;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='REPORT_UNAVAILABLE'; END IF;
 RETURN result;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
