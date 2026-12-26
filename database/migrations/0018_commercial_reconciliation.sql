BEGIN;
CREATE TABLE retail.supplier_credit_offset (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,return_id uuid NOT NULL,target_order_id uuid NOT NULL,actor_id uuid NOT NULL,
 amount_minor bigint NOT NULL CHECK(amount_minor>0),reference text NOT NULL CHECK(length(btrim(reference)) BETWEEN 1 AND 100),created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),UNIQUE(tenant_id,store_id,reference),
 FOREIGN KEY(tenant_id,store_id,return_id) REFERENCES retail.supplier_return(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,target_order_id) REFERENCES retail.purchase_order(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE INDEX supplier_offset_return ON retail.supplier_credit_offset(tenant_id,store_id,return_id);
CREATE INDEX supplier_offset_order ON retail.supplier_credit_offset(tenant_id,store_id,target_order_id);
CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.supplier_credit_offset FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.supplier_credit_offset FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE TABLE retail.operating_expense_reversal (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,expense_id uuid NOT NULL,actor_id uuid NOT NULL,
 reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),UNIQUE(tenant_id,store_id,expense_id),
 FOREIGN KEY(tenant_id,store_id,expense_id) REFERENCES retail.operating_expense(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.operating_expense_reversal FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.operating_expense_reversal FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation();
CREATE OR REPLACE FUNCTION retail.api_cart_command(p_hash text,p_request uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; old retail.cart_command; sh retail.cash_shift; c retail.suspended_cart; ln jsonb; pid uuid; qty bigint; ver bigint; current_ver bigint; req uuid; result jsonb; sale retail.sale; ttl integer; priced_lines jsonb; discounts jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_request IS NULL OR p_action IS NULL OR jsonb_typeof(p_input) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CART'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('cart:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 SELECT * INTO old FROM retail.cart_command WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 IF FOUND THEN
   IF ROW(old.actor_id,old.action,old.input) IS DISTINCT FROM ROW(a.staff_id,p_action,p_input) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
   RETURN old.result;
 END IF;
 IF p_action='checkout-mixed' OR (p_action='checkout' AND p_input ? 'discounts') THEN PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||p_request,0)); END IF;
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
   IF EXISTS(SELECT 1 FROM retail.offline_sale_lease l WHERE l.tenant_id=c.tenant_id AND l.store_id=c.store_id AND l.request_id=c.id) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_REQUIRED'; END IF;
   IF c.status<>'HELD' THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CART_NOT_HELD'; END IF;
   IF p_action='release' THEN
     PERFORM retail.release_cart_stock(a.tenant_id,a.store_id,c.id,a.staff_id);
     UPDATE retail.suspended_cart SET status=CASE WHEN expires_at<=clock_timestamp() THEN 'EXPIRED' ELSE 'RELEASED' END,finished_at=clock_timestamp()
      WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=c.id RETURNING * INTO c;
     result:=jsonb_build_object('id',c.id,'status',c.status);
   ELSIF p_action IN ('checkout','checkout-mixed') THEN
     IF c.expires_at<=clock_timestamp() OR EXISTS(SELECT 1 FROM retail.cart_lot cl JOIN retail.stock_lot l ON l.tenant_id=cl.tenant_id AND l.store_id=cl.store_id AND l.id=cl.lot_id WHERE cl.tenant_id=a.tenant_id AND cl.store_id=a.store_id AND cl.cart_id=c.id AND l.expires_on<(clock_timestamp() AT TIME ZONE 'America/Bogota')::date) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='CART_EXPIRED'; END IF;
     priced_lines:=c.request_lines;
     IF p_input ? 'discounts' THEN
       discounts:=p_input->'discounts';
       IF jsonb_typeof(discounts) IS DISTINCT FROM 'array' OR jsonb_array_length(discounts) NOT BETWEEN 1 AND 50 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CART_DISCOUNTS'; END IF;
       IF EXISTS(SELECT 1 FROM jsonb_array_elements(discounts) d WHERE jsonb_typeof(d)<>'object' OR NOT (d ?& ARRAY['product_id','discount_minor']) OR (d-ARRAY['product_id','discount_minor'])<>'{}'::jsonb OR jsonb_typeof(d->'product_id') IS DISTINCT FROM 'string' OR jsonb_typeof(d->'discount_minor') IS DISTINCT FROM 'string' OR (d->>'discount_minor') !~ '^[1-9][0-9]{0,18}$' OR NOT EXISTS(SELECT 1 FROM jsonb_array_elements(c.request_lines) x WHERE x->>'product_id'=d->>'product_id')) OR (SELECT count(DISTINCT d->>'product_id') FROM jsonb_array_elements(discounts) d)<>jsonb_array_length(discounts) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CART_DISCOUNTS'; END IF;
       SELECT jsonb_agg(x.line||CASE WHEN d.value IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('discount_minor',d.value->>'discount_minor') END ORDER BY x.ord) INTO priced_lines
       FROM jsonb_array_elements(c.request_lines) WITH ORDINALITY x(line,ord)
       LEFT JOIN jsonb_array_elements(discounts) d(value) ON d.value->>'product_id'=x.line->>'product_id';
       IF EXISTS(SELECT 1 FROM retail.sale WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
     END IF;
     -- Release and sale run inside the same transaction under balance locks.
     -- Recheck prices and allocate free FEFO lots through the existing checkout.
     PERFORM retail.release_cart_stock(a.tenant_id,a.store_id,c.id,a.staff_id);
     IF p_action='checkout-mixed' THEN
       IF jsonb_typeof(p_input->'paymentIds') IS DISTINCT FROM 'array' OR jsonb_array_length(p_input->'paymentIds') NOT BETWEEN 1 AND 10 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PAYMENT_SELECTION'; END IF;
       IF EXISTS(SELECT 1 FROM retail.sale WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
       sale:=retail.checkout_tenders(a.tenant_id,a.store_id,sh.id,a.staff_id,p_request,priced_lines,(p_input->>'receivedMinor')::bigint,p_input->'paymentIds');
     ELSIF p_input ? 'discounts' THEN
       sale:=retail.checkout_cash(a.tenant_id,a.store_id,sh.id,a.staff_id,p_request,priced_lines,(p_input->>'receivedMinor')::bigint);
     ELSE
       sale:=retail.checkout_cash(a.tenant_id,a.store_id,sh.id,a.staff_id,gen_random_uuid(),c.request_lines,(p_input->>'receivedMinor')::bigint);
     END IF;
     UPDATE retail.suspended_cart SET status='SOLD',finished_at=clock_timestamp(),sale_id=sale.id WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=c.id;
     result:=jsonb_build_object('id',c.id,'status','SOLD','saleId',sale.id,'totalMinor',sale.total_minor::text,'changeMinor',sale.change_minor::text);
     IF p_action='checkout-mixed' THEN result:=result||jsonb_build_object('cashMinor',(sale.total_minor-sale.noncash_minor)::text,'noncashMinor',sale.noncash_minor::text); END IF;
   ELSE RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CART'; END IF;
 END IF;
 INSERT INTO retail.cart_command VALUES(a.tenant_id,a.store_id,p_request,a.staff_id,p_action,p_input,result,clock_timestamp());
 RETURN result;
END $$;
CREATE OR REPLACE FUNCTION retail.api_sale_receipt(p_hash text,p_sale uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 SELECT r.snapshot INTO result FROM retail.sale_receipt r JOIN retail.sale s ON s.tenant_id=r.tenant_id AND s.store_id=r.store_id AND s.id=r.sale_id WHERE r.tenant_id=a.tenant_id AND r.store_id=a.store_id AND r.sale_id=p_sale AND (a.role='ADMIN' OR s.actor_id=a.staff_id);
 IF NOT FOUND THEN
   -- Only immutable sale facts, never current product/store/register names.
   SELECT jsonb_build_object('saleId',s.id,'createdAt',s.created_at,'currency',s.currency,'store',NULL,'register',NULL,'cashierId',s.actor_id,'totalMinor',s.total_minor::text,'cashMinor',(s.total_minor-s.noncash_minor)::text,'noncashMinor',s.noncash_minor::text,'receivedMinor',s.cash_received_minor::text,'changeMinor',s.change_minor::text,'kind','COMMERCIAL_NON_FISCAL','provenance','RECONSTRUCTED_IMMUTABLE_LEDGER','lines',(SELECT jsonb_agg(jsonb_build_object('productId',sl.product_id,'sku',NULL,'name',NULL,'unit',sl.base_unit,'quantity',sl.quantity::text,'priceVersion',sl.price_version::text,'priceMinor',sl.unit_price_minor::text,'grossMinor',retail.round_cost(sl.unit_price_minor::numeric*sl.quantity,CASE WHEN sl.base_unit='GRAM' THEN 1000 ELSE 1 END)::text,'discountMinor',(retail.round_cost(sl.unit_price_minor::numeric*sl.quantity,CASE WHEN sl.base_unit='GRAM' THEN 1000 ELSE 1 END)-sl.line_total_minor)::text,'totalMinor',sl.line_total_minor::text) ORDER BY sl.product_id) FROM retail.sale_line sl WHERE sl.tenant_id=s.tenant_id AND sl.store_id=s.store_id AND sl.sale_id=s.id))
   INTO result FROM retail.sale s WHERE s.tenant_id=a.tenant_id AND s.store_id=a.store_id AND s.id=p_sale AND (a.role='ADMIN' OR s.actor_id=a.staff_id);
   IF NOT FOUND OR result->'lines'='null'::jsonb THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='REPORT_UNAVAILABLE'; END IF;
 END IF;
 RETURN result;
END $$;
CREATE OR REPLACE FUNCTION retail.api_reconcile_command(p_hash text,p_request uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; old retail.admin_command; result jsonb; pid uuid; oid uuid; sid uuid; shiftid uuid; lotid uuid;
 sh retail.cash_shift; sl retail.sale_line; b retail.stock_balance; l retail.stock_lot;
 qty bigint; prior_qty bigint; prior_refund bigint; prior_cost bigint; original_cost bigint; amount bigint; cost bigint; change_qty bigint; counted bigint; added bigint; available numeric; reason text; receipt retail.purchase_receipt; valuation retail.stock_value; credit bigint; recoverable bigint; returned retail.supplier_return; expense retail.operating_expense; target_order uuid; remaining_credit numeric;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='RECONCILE_ADMIN_REQUIRED'; END IF;
 IF p_request IS NULL OR p_action IS NULL OR p_input IS NULL OR jsonb_typeof(p_input)<>'object' THEN
   RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_RECONCILE_COMMAND';
 END IF;
 -- Same namespace and durable command journal as existing supply commands.
 PERFORM pg_advisory_xact_lock(hashtextextended('supply:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 SELECT * INTO old FROM retail.admin_command WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 IF FOUND THEN
   IF ROW(old.actor_id,old.action,old.input) IS DISTINCT FROM ROW(a.staff_id,p_action,p_input) THEN
     RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT';
   END IF; RETURN old.result;
 END IF;
 CASE p_action
 WHEN 'refund' THEN
   sid:=(p_input->>'saleId')::uuid;pid:=(p_input->>'productId')::uuid;shiftid:=(p_input->>'shiftId')::uuid;
   qty:=(p_input->>'quantity')::bigint;reason:=p_input->>'reason';lotid:=(p_input->>'lotId')::uuid;
   IF qty IS NULL OR qty<=0 OR (p_input->>'resellable') IS DISTINCT FROM 'true' THEN
     RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_REFUND';
   END IF;
   SELECT * INTO sh FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=shiftid FOR UPDATE;
   IF NOT FOUND OR sh.closed_at IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_CLOSED'; END IF;
   SELECT * INTO sl FROM retail.sale_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND sale_id=sid AND product_id=pid FOR UPDATE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='REFUND_SALE_UNAVAILABLE'; END IF;
   IF EXISTS(SELECT 1 FROM retail.sale WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=sid AND noncash_minor>0) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='MIXED_REFUND_UNSUPPORTED'; END IF;
   SELECT -cost_delta INTO original_cost FROM retail.stock_valuation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=sl.stock_request_id;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='REFUND_UNKNOWN_COST'; END IF;
   SELECT coalesce(sum(quantity),0)::bigint,coalesce(sum(refund_minor),0)::bigint,coalesce(sum(cost_minor),0)::bigint
    INTO prior_qty,prior_refund,prior_cost FROM retail.sale_refund WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND sale_id=sid AND product_id=pid;
   IF qty>sl.quantity-prior_qty THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='REFUND_EXCEEDS_SALE'; END IF;
   SELECT la.quantity-coalesce((SELECT sum(r.quantity) FROM retail.sale_refund r WHERE r.tenant_id=a.tenant_id AND r.store_id=a.store_id AND r.sale_id=sid AND r.product_id=pid AND r.lot_id=lotid),0)
    INTO available FROM retail.lot_allocation la WHERE la.tenant_id=a.tenant_id AND la.store_id=a.store_id AND la.request_id=sl.stock_request_id AND la.lot_id=lotid;
   IF NOT FOUND OR qty>available THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='REFUND_EXCEEDS_LOT'; END IF;
   -- Physical resale attestation is explicit; expired original lots are never returned to saleable stock.
   PERFORM 1 FROM retail.stock_lot WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=lotid AND product_id=pid AND (expires_on IS NULL OR expires_on>=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date);
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='REFUND_LOT_EXPIRED'; END IF;
   amount:=retail.round_cost(sl.line_total_minor::numeric*(prior_qty+qty),sl.quantity)-prior_refund;
   cost:=retail.round_cost(original_cost::numeric*(prior_qty+qty),sl.quantity)-prior_cost;
   SELECT sh.opening_minor::numeric+coalesce(sum(CASE WHEN kind IN ('SALE','ENTRY') THEN amount_minor ELSE -amount_minor END),0)
    -(SELECT coalesce(sum(coalesce(cash_refund_minor,refund_minor)),0) FROM retail.sale_refund WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND shift_id=shiftid)
    INTO available FROM retail.cash_movement WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND shift_id=shiftid;
   IF amount>available THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='REFUND_CASH_INSUFFICIENT'; END IF;
   INSERT INTO retail.sale_refund(tenant_id,store_id,id,sale_id,product_id,lot_id,shift_id,actor_id,quantity,refund_minor,cost_minor,reason)
   VALUES(a.tenant_id,a.store_id,p_request,sid,pid,lotid,shiftid,a.staff_id,qty,amount,cost,reason);
   PERFORM retail.apply_stock_movement(a.tenant_id,a.store_id,pid,p_request,a.staff_id,'RETURN',qty,'refund:'||sid);
   PERFORM 1 FROM retail.stock_valuation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request AND product_id=pid AND quantity_delta=qty AND cost_delta=cost;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='VALUATION_DIVERGED'; END IF;
   result:=jsonb_build_object('id',p_request,'quantity',qty::text,'refundMinor',amount::text,'costMinor',cost::text,'remaining',(sl.quantity-prior_qty-qty)::text);
 WHEN 'count' THEN
   pid:=(p_input->>'productId')::uuid;lotid:=(p_input->>'lotId')::uuid;counted:=(p_input->>'countedQuantity')::bigint;added:=(p_input->>'addedCostMinor')::bigint;
   PERFORM 1 FROM retail.product WHERE tenant_id=a.tenant_id AND id=pid FOR SHARE;
   SELECT * INTO b FROM retail.stock_balance WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid FOR UPDATE;
   IF NOT FOUND OR b.version IS DISTINCT FROM (p_input->>'expectedVersion')::bigint THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='STALE_STOCK_COUNT'; END IF;
   SELECT * INTO l FROM retail.stock_lot WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=lotid AND product_id=pid FOR UPDATE;
   IF NOT FOUND OR counted IS NULL OR counted<0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STOCK_COUNT'; END IF;
   change_qty:=counted-l.remaining;
   IF (change_qty>0 AND (added IS NULL OR added<0)) OR (change_qty<=0 AND added IS NOT NULL) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STOCK_COUNT'; END IF;
   INSERT INTO retail.inventory_count(tenant_id,store_id,id,product_id,lot_id,actor_id,expected_version,prior_quantity,counted_quantity,quantity_delta,added_cost_minor,reason)
   VALUES(a.tenant_id,a.store_id,p_request,pid,lotid,a.staff_id,b.version,l.remaining,counted,change_qty,added,p_input->>'reason');
   cost:=0;
   IF change_qty<>0 THEN
     PERFORM retail.apply_stock_movement(a.tenant_id,a.store_id,pid,p_request,a.staff_id,'ADJUST',change_qty,'count:'||lotid);
     SELECT cost_delta INTO STRICT cost FROM retail.stock_valuation WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request AND product_id=pid AND quantity_delta=change_qty;
   END IF;
   result:=jsonb_build_object('id',p_request,'quantityDelta',change_qty::text,'costDeltaMinor',cost::text,'version',(b.version+CASE WHEN change_qty=0 THEN 0 ELSE 1 END)::text);
 WHEN 'supplier-return' THEN
   lotid:=(p_input->>'receiptId')::uuid;qty:=(p_input->>'quantity')::bigint;
   IF qty IS NULL OR qty<=0 OR p_input->>'creditReference' IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLIER_RETURN'; END IF;
   SELECT * INTO receipt FROM retail.purchase_receipt WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=lotid;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLIER_RETURN'; END IF;
   oid:=receipt.order_id;pid:=receipt.product_id;
   -- Same order lock as supplier payment, then canonical product/balance order.
   PERFORM 1 FROM retail.purchase_order WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=oid FOR UPDATE;
   PERFORM 1 FROM retail.product WHERE tenant_id=a.tenant_id AND id=pid FOR SHARE;
   SELECT * INTO STRICT b FROM retail.stock_balance WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid FOR UPDATE;
   SELECT * INTO STRICT valuation FROM retail.stock_value WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND product_id=pid FOR UPDATE;
   SELECT * INTO STRICT l FROM retail.stock_lot WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=lotid FOR UPDATE;
   SELECT coalesce(sum(quantity),0)::bigint,coalesce(sum(credit_minor),0)::bigint INTO prior_qty,prior_refund FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND receipt_id=lotid;
   IF qty>receipt.quantity-prior_qty OR qty>l.remaining-l.reserved OR qty>valuation.quantity THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='SUPPLIER_RETURN_EXCEEDS_AVAILABLE'; END IF;
   credit:=retail.round_cost(receipt.cost_minor::numeric*(prior_qty+qty),receipt.quantity)-prior_refund;
   cost:=retail.round_cost(valuation.value_minor::numeric*qty,valuation.quantity);
   SELECT coalesce(sum(received_cost_minor),0)-(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_payment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid)-(SELECT coalesce(sum(credit_minor-recoverable_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid)-(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_credit_offset WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND target_order_id=oid)
     INTO available FROM retail.purchase_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid;
   IF credit>available AND p_input->>'recognizeRecoverable' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='SUPPLIER_RETURN_EXCEEDS_LIABILITY'; END IF;
   recoverable:=greatest(credit-available,0)::bigint;
   INSERT INTO retail.supplier_return(tenant_id,store_id,id,order_id,receipt_id,product_id,actor_id,quantity,credit_minor,carrying_cost_minor,credit_reference,reason,recoverable_minor)
    VALUES(a.tenant_id,a.store_id,p_request,oid,lotid,pid,a.staff_id,qty,credit,cost,p_input->>'creditReference',p_input->>'reason',recoverable);
   PERFORM retail.apply_stock_movement(a.tenant_id,a.store_id,pid,p_request,a.staff_id,'ADJUST',-qty,'supplier-return:'||lotid);
   result:=jsonb_build_object('id',p_request,'quantity',qty::text,'creditMinor',credit::text,'costMinor',cost::text,'outstandingMinor',greatest(available-credit,0)::text);
   IF recoverable>0 THEN result:=result||jsonb_build_object('recoverableMinor',recoverable::text); END IF;
 WHEN 'operating-expense-reverse' THEN
   SELECT * INTO expense FROM retail.operating_expense WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=(p_input->>'expenseId')::uuid FOR UPDATE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OPERATING_EXPENSE'; END IF;
   IF EXISTS(SELECT 1 FROM retail.operating_expense_reversal WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND expense_id=expense.id) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='EXPENSE_ALREADY_REVERSED'; END IF;
   INSERT INTO retail.operating_expense_reversal(tenant_id,store_id,id,expense_id,actor_id,reason) VALUES(a.tenant_id,a.store_id,p_request,expense.id,a.staff_id,p_input->>'reason');
   result:=jsonb_build_object('id',p_request,'amountMinor',expense.amount_minor::text);
 WHEN 'operating-expense' THEN
   amount:=(p_input->>'amountMinor')::bigint;
   IF p_input->>'outsideCashLedger' IS DISTINCT FROM 'true' OR amount IS NULL OR amount<=0 OR (p_input->>'incurredOn')::date>(clock_timestamp() AT TIME ZONE 'America/Bogota')::date THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OPERATING_EXPENSE'; END IF;
   INSERT INTO retail.operating_expense(tenant_id,store_id,id,actor_id,incurred_on,amount_minor,category,reference,reason)
   VALUES(a.tenant_id,a.store_id,p_request,a.staff_id,(p_input->>'incurredOn')::date,amount,p_input->>'category',p_input->>'reference',p_input->>'reason');
   result:=jsonb_build_object('id',p_request,'amountMinor',amount::text);
 WHEN 'supplier-credit-offset' THEN
   SELECT * INTO returned FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=(p_input->>'returnId')::uuid;
   target_order:=(p_input->>'targetOrderId')::uuid;amount:=(p_input->>'amountMinor')::bigint;
   IF NOT FOUND OR target_order IS NULL OR target_order=returned.order_id OR amount IS NULL OR amount<=0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLIER_OFFSET'; END IF;
   -- Stable order locks serialize offsets against payments, other offsets and recoveries.
   PERFORM 1 FROM retail.purchase_order WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id IN(returned.order_id,target_order) ORDER BY id FOR UPDATE;
   IF NOT EXISTS(SELECT 1 FROM retail.purchase_order src JOIN retail.purchase_order dst ON dst.tenant_id=src.tenant_id AND dst.store_id=src.store_id AND dst.supplier_id=src.supplier_id WHERE src.tenant_id=a.tenant_id AND src.store_id=a.store_id AND src.id=returned.order_id AND dst.id=target_order) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLIER_OFFSET'; END IF;
   SELECT returned.recoverable_minor-(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_credit_recovery WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND return_id=returned.id)-(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_credit_offset WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND return_id=returned.id) INTO remaining_credit;
   SELECT coalesce(sum(received_cost_minor),0)-(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_payment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=target_order)-(SELECT coalesce(sum(credit_minor-recoverable_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=target_order)-(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_credit_offset WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND target_order_id=target_order)
   INTO available FROM retail.purchase_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=target_order;
   IF amount>remaining_credit THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='RECOVERY_EXCEEDS_CREDIT'; END IF;
   IF amount>available THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='PAYMENT_EXCEEDS_LIABILITY'; END IF;
   INSERT INTO retail.supplier_credit_offset VALUES(a.tenant_id,a.store_id,p_request,returned.id,target_order,a.staff_id,amount,p_input->>'reference',clock_timestamp());
   result:=jsonb_build_object('id',p_request,'amountMinor',amount::text,'recoverableMinor',(remaining_credit-amount)::text,'outstandingMinor',(available-amount)::text);
 WHEN 'supplier-credit-recovery' THEN
   SELECT * INTO returned FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=(p_input->>'returnId')::uuid;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLIER_RETURN'; END IF;
   PERFORM 1 FROM retail.purchase_order WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=returned.order_id FOR UPDATE;
   amount:=(p_input->>'amountMinor')::bigint;
   SELECT returned.recoverable_minor-(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_credit_recovery WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND return_id=returned.id)-(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_credit_offset WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND return_id=returned.id) INTO available;
   IF amount IS NULL OR amount<=0 OR amount>available THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='RECOVERY_EXCEEDS_CREDIT'; END IF;
   INSERT INTO retail.supplier_credit_recovery(tenant_id,store_id,id,return_id,actor_id,amount_minor,reference) VALUES(a.tenant_id,a.store_id,p_request,returned.id,a.staff_id,amount,p_input->>'reference');
   result:=jsonb_build_object('id',p_request,'amountMinor',amount::text,'recoverableMinor',(available-amount)::text);
 WHEN 'supplier-payment' THEN
   oid:=(p_input->>'orderId')::uuid;amount:=(p_input->>'amountMinor')::bigint;
   PERFORM 1 FROM retail.purchase_order WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=oid FOR UPDATE;
   IF NOT FOUND OR amount IS NULL OR amount<=0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLIER_PAYMENT'; END IF;
   SELECT coalesce(sum(received_cost_minor),0)-(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_payment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid)-(SELECT coalesce(sum(credit_minor-recoverable_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid)-(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_credit_offset WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND target_order_id=oid)
     INTO available FROM retail.purchase_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid;
   IF amount>available THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='PAYMENT_EXCEEDS_LIABILITY'; END IF;
   INSERT INTO retail.supplier_payment(tenant_id,store_id,id,order_id,actor_id,amount_minor,reference)
    VALUES(a.tenant_id,a.store_id,p_request,oid,a.staff_id,amount,p_input->>'reference');
   result:=jsonb_build_object('id',p_request,'amountMinor',amount::text,'outstandingMinor',(available-amount)::text);
 ELSE RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_RECONCILE_COMMAND';
 END CASE;
 INSERT INTO retail.admin_command(tenant_id,store_id,request_id,actor_id,action,input,result)
 VALUES(a.tenant_id,a.store_id,p_request,a.staff_id,p_action,p_input,result);
 RETURN result;
END $$;
CREATE OR REPLACE FUNCTION retail.api_liability(p_hash text,p_order uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; received numeric; paid numeric; credits numeric; recoverable numeric; recovered numeric; offset_in numeric; offset_out numeric; terms retail.purchase_credit_terms; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='RECONCILE_ADMIN_REQUIRED'; END IF;
 PERFORM 1 FROM retail.purchase_order WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_order;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PURCHASE_UNAVAILABLE'; END IF;
 SELECT coalesce(sum(received_cost_minor),0),(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_payment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order),(SELECT coalesce(sum(credit_minor-recoverable_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order)
 ,(SELECT coalesce(sum(recoverable_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order),(SELECT coalesce(sum(cr.amount_minor),0) FROM retail.supplier_credit_recovery cr JOIN retail.supplier_return sr ON sr.tenant_id=cr.tenant_id AND sr.store_id=cr.store_id AND sr.id=cr.return_id WHERE sr.tenant_id=a.tenant_id AND sr.store_id=a.store_id AND sr.order_id=p_order)
,(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_credit_offset WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND target_order_id=p_order),(SELECT coalesce(sum(o.amount_minor),0) FROM retail.supplier_credit_offset o JOIN retail.supplier_return sr ON sr.tenant_id=o.tenant_id AND sr.store_id=o.store_id AND sr.id=o.return_id WHERE sr.tenant_id=a.tenant_id AND sr.store_id=a.store_id AND sr.order_id=p_order)
 INTO received,paid,credits,recoverable,recovered,offset_in,offset_out FROM retail.purchase_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order;
 result:=jsonb_build_object('orderId',p_order,'receivedMinor',received::text,'paidMinor',paid::text,'outstandingMinor',(received-paid-credits-offset_in)::text);
 IF credits<>0 THEN result:=result||jsonb_build_object('supplierCreditMinor',credits::text); END IF;
 IF recoverable<>0 THEN result:=result||jsonb_build_object('recoverableMinor',(recoverable-recovered-offset_out)::text,'recoveredMinor',recovered::text); END IF;
 IF offset_in<>0 THEN result:=result||jsonb_build_object('offsetReceivedMinor',offset_in::text); END IF;
 IF offset_out<>0 THEN result:=result||jsonb_build_object('offsetAppliedMinor',offset_out::text); END IF;
 SELECT * INTO terms FROM retail.purchase_credit_terms WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order;
 IF FOUND THEN result:=result||jsonb_build_object('dueDate',terms.due_date,'creditReference',terms.reference); END IF;
 RETURN result;
END $$;
CREATE OR REPLACE FUNCTION retail.api_finance_period(p_hash text,p_from date,p_to date)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; start_at timestamptz; end_at timestamptz; rev numeric; cost numeric; unknowns bigint;
 refunds numeric; reversed_cost numeric; waste numeric; adjustment numeric; expenses numeric; receipts numeric; payments numeric; credits numeric; returned_value numeric; outside_expense numeric; recovered numeric; offsets numeric; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='RECONCILE_ADMIN_REQUIRED'; END IF;
 IF p_from IS NULL OR p_to IS NULL OR p_to<p_from OR p_to-p_from>365 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_FINANCE_PERIOD'; END IF;
 start_at:=p_from::timestamp AT TIME ZONE 'America/Bogota';end_at:=(p_to+1)::timestamp AT TIME ZONE 'America/Bogota';
 WITH sales AS (
 SELECT coalesce(sum(c.line_total_minor),0) AS revenue,coalesce(sum(c.cost_minor),0) AS cogs,count(*) FILTER(WHERE c.cost_minor IS NULL) AS unknown_count
 FROM retail.sale_cost c JOIN retail.sale s ON s.tenant_id=c.tenant_id AND s.store_id=c.store_id AND s.id=c.sale_id
 WHERE c.tenant_id=a.tenant_id AND c.store_id=a.store_id AND s.created_at>=start_at AND s.created_at<end_at
 ), returns AS (
 SELECT coalesce(sum(refund_minor),0) AS refund_total,coalesce(sum(cost_minor),0) AS reversed FROM retail.sale_refund
 WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at
 ), valuation AS (
 SELECT coalesce(sum(-v.cost_delta) FILTER(WHERE m.kind='WASTE'),0) AS waste_total,coalesce(sum(v.cost_delta) FILTER(WHERE m.kind='ADJUST' AND NOT EXISTS(SELECT 1 FROM retail.supplier_return sr WHERE sr.tenant_id=m.tenant_id AND sr.store_id=m.store_id AND sr.id=m.request_id)),0) AS adjustment_total
 FROM retail.stock_valuation v JOIN retail.stock_movement m USING(tenant_id,store_id,request_id)
 WHERE v.tenant_id=a.tenant_id AND v.store_id=a.store_id AND m.created_at>=start_at AND m.created_at<end_at
 )
 SELECT revenue,cogs,unknown_count,refund_total,reversed,waste_total,adjustment_total,
 (SELECT coalesce(sum(amount_minor),0) FROM retail.cash_movement WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND kind='EXPENSE' AND created_at>=start_at AND created_at<end_at),
 (SELECT coalesce(sum(cost_minor),0) FROM retail.purchase_receipt WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at),
 (SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_payment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at),
 (SELECT coalesce(sum(credit_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at),
 (SELECT coalesce(sum(carrying_cost_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at),
 (SELECT coalesce(sum(amount_minor),0) FROM retail.operating_expense e WHERE e.tenant_id=a.tenant_id AND e.store_id=a.store_id AND e.incurred_on BETWEEN p_from AND p_to AND NOT EXISTS(SELECT 1 FROM retail.operating_expense_reversal r WHERE r.tenant_id=e.tenant_id AND r.store_id=e.store_id AND r.expense_id=e.id)),
 (SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_credit_recovery WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at),
 (SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_credit_offset WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at)
 INTO rev,cost,unknowns,refunds,reversed_cost,waste,adjustment,expenses,receipts,payments,credits,returned_value,outside_expense,recovered,offsets
 FROM sales CROSS JOIN returns CROSS JOIN valuation;
 result:=jsonb_build_object('from',p_from,'to',p_to,'grossSalesMinor',rev::text,'refundMinor',refunds::text,'netSalesMinor',(rev-refunds)::text,
 'knownCostMinor',(cost-reversed_cost)::text,'unknownCostLines',unknowns::text,'grossMarginMinor',CASE WHEN unknowns=0 THEN (rev-refunds-cost+reversed_cost)::text ELSE NULL END,
 'wasteCostMinor',waste::text,'inventoryAdjustmentMinor',adjustment::text,'cashExpenseMinor',expenses::text,'receiptsMinor',receipts::text,'recordedSupplierPaymentsMinor',payments::text);
 IF credits<>0 OR returned_value<>0 THEN result:=result||jsonb_build_object('supplierCreditMinor',credits::text,'supplierReturnCostMinor',returned_value::text,'supplierReturnVarianceMinor',(credits-returned_value)::text); END IF;
 IF outside_expense<>0 THEN result:=result||jsonb_build_object('outsideCashExpenseMinor',outside_expense::text); END IF;
 IF recovered<>0 THEN result:=result||jsonb_build_object('supplierRecoveryMinor',recovered::text); END IF;
 IF offsets<>0 THEN result:=result||jsonb_build_object('supplierOffsetMinor',offsets::text); END IF;
 RETURN result;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
