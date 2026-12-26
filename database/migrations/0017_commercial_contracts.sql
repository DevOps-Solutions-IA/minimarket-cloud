BEGIN;
CREATE TABLE retail.sale_discount_authorization (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,request_id uuid NOT NULL,shift_id uuid NOT NULL,cashier_id uuid NOT NULL,admin_id uuid NOT NULL,lines jsonb NOT NULL,reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),expires_at timestamptz NOT NULL,
 PRIMARY KEY(tenant_id,store_id,request_id),
 FOREIGN KEY(tenant_id,store_id,shift_id) REFERENCES retail.cash_shift(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,cashier_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id),
 FOREIGN KEY(tenant_id,store_id,admin_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE TABLE retail.sale_receipt (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,sale_id uuid NOT NULL,snapshot jsonb NOT NULL,
 PRIMARY KEY(tenant_id,store_id,sale_id),
 FOREIGN KEY(tenant_id,store_id,sale_id) REFERENCES retail.sale(tenant_id,store_id,id)
);
CREATE TABLE retail.purchase_conversion (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,supplier_id uuid NOT NULL,product_id uuid NOT NULL,source_unit text NOT NULL,version bigint NOT NULL CHECK(version>0),numerator bigint NOT NULL CHECK(numerator>0),denominator bigint NOT NULL CHECK(denominator>0),actor_id uuid NOT NULL,
 PRIMARY KEY(tenant_id,store_id,supplier_id,product_id,source_unit,version),
 FOREIGN KEY(tenant_id,supplier_id) REFERENCES retail.supplier(tenant_id,id),
 FOREIGN KEY(tenant_id,product_id) REFERENCES retail.product(tenant_id,id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE TABLE retail.weight_label_profile (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,prefix text NOT NULL CHECK(prefix ~ '^2[0-9]$'),actor_id uuid NOT NULL,
 PRIMARY KEY(tenant_id,store_id,prefix),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE TABLE retail.purchase_credit_terms (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,order_id uuid NOT NULL,actor_id uuid NOT NULL,due_date date NOT NULL,reference text NOT NULL CHECK(length(btrim(reference)) BETWEEN 1 AND 100),
 PRIMARY KEY(tenant_id,store_id,order_id),
 FOREIGN KEY(tenant_id,store_id,order_id) REFERENCES retail.purchase_order(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
ALTER TABLE retail.supplier_return ADD COLUMN recoverable_minor bigint NOT NULL DEFAULT 0 CHECK(recoverable_minor>=0 AND recoverable_minor<=credit_minor);
CREATE TABLE retail.operating_expense (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,actor_id uuid NOT NULL,
 incurred_on date NOT NULL,amount_minor bigint NOT NULL CHECK(amount_minor>0),
 category text NOT NULL CHECK(category IN ('RENT','UTILITIES','PAYROLL','SERVICES','OTHER')),
 reference text NOT NULL CHECK(length(btrim(reference)) BETWEEN 1 AND 100),reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 500),created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),UNIQUE(tenant_id,store_id,reference),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
CREATE INDEX operating_expense_period ON retail.operating_expense(tenant_id,store_id,incurred_on);
CREATE TABLE retail.supplier_credit_recovery (
 tenant_id uuid NOT NULL,store_id uuid NOT NULL,id uuid NOT NULL,return_id uuid NOT NULL,actor_id uuid NOT NULL,amount_minor bigint NOT NULL CHECK(amount_minor>0),reference text NOT NULL CHECK(length(btrim(reference)) BETWEEN 1 AND 100),created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,store_id,id),UNIQUE(tenant_id,store_id,reference),
 FOREIGN KEY(tenant_id,store_id,return_id) REFERENCES retail.supplier_return(tenant_id,store_id,id),
 FOREIGN KEY(tenant_id,store_id,actor_id) REFERENCES retail.staff_store(tenant_id,store_id,staff_id)
);
DO $$ DECLARE t text; BEGIN
 FOREACH t IN ARRAY ARRAY['sale_discount_authorization','sale_receipt','purchase_conversion','weight_label_profile','purchase_credit_terms','supplier_credit_recovery','operating_expense'] LOOP
 EXECUTE format('CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON retail.%I FOR EACH ROW EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 EXECUTE format('CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON retail.%I FOR EACH STATEMENT EXECUTE FUNCTION retail.reject_commercial_mutation()',t);
 END LOOP;
END $$;
CREATE FUNCTION retail.api_discount_authorize(p_hash text,p_request uuid,p_shift uuid,p_lines jsonb,p_reason text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; sh retail.cash_shift; prior retail.sale_discount_authorization;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FORBIDDEN'; END IF;
 IF p_request IS NULL OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 500 OR jsonb_typeof(p_lines) IS DISTINCT FROM 'array' OR jsonb_array_length(p_lines) NOT BETWEEN 1 AND 100 OR NOT EXISTS(SELECT 1 FROM jsonb_array_elements(p_lines) x WHERE x ? 'discount_minor') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||a.tenant_id||':'||a.store_id||':'||p_request,0));
 SELECT * INTO sh FROM retail.cash_shift WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_shift FOR UPDATE;
 IF NOT FOUND OR sh.closed_at IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_CLOSED'; END IF;
 SELECT * INTO prior FROM retail.sale_discount_authorization WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request;
 IF FOUND THEN
 IF ROW(prior.shift_id,prior.admin_id,prior.lines,prior.reason) IS DISTINCT FROM ROW(p_shift,a.staff_id,p_lines,p_reason) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 ELSE
 IF EXISTS(SELECT 1 FROM retail.sale WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request) OR EXISTS(SELECT 1 FROM retail.offline_sale_lease WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND request_id=p_request) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
 INSERT INTO retail.sale_discount_authorization VALUES(a.tenant_id,a.store_id,p_request,p_shift,sh.actor_id,a.staff_id,p_lines,p_reason,clock_timestamp()+interval '5 minutes') RETURNING * INTO prior;
 END IF;
 RETURN jsonb_build_object('requestId',p_request,'expiresAt',prior.expires_at);
END $$;
CREATE FUNCTION retail.api_sale_receipt(p_hash text,p_sale uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 SELECT r.snapshot INTO result FROM retail.sale_receipt r JOIN retail.sale s ON s.tenant_id=r.tenant_id AND s.store_id=r.store_id AND s.id=r.sale_id WHERE r.tenant_id=a.tenant_id AND r.store_id=a.store_id AND r.sale_id=p_sale AND (a.role='ADMIN' OR s.actor_id=a.staff_id);
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='REPORT_UNAVAILABLE'; END IF;
 RETURN result;
END $$;
CREATE OR REPLACE FUNCTION retail.checkout_tenders(p_tenant uuid,p_store uuid,p_shift uuid,p_actor uuid,p_request uuid,p_lines jsonb,p_received bigint,p_payments jsonb)
RETURNS retail.sale LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE
  v_sale retail.sale; v_shift retail.cash_shift; v_line jsonb; v_quotes jsonb:='[]'::jsonb;
  v_product uuid; v_qty bigint; v_expected bigint; v_price bigint; v_version bigint; v_unit retail.base_unit;
  v_line_total bigint; v_discount bigint; approval retail.sale_discount_authorization; v_total bigint:=0; v_stock_request uuid;
  v_non_cash bigint:=0; v_payment_id uuid; v_payment retail.payment_confirmation;
BEGIN
  PERFORM retail.require_actor(p_tenant,p_store,p_actor);
  IF p_request IS NULL OR p_shift IS NULL OR p_received IS NULL OR p_received<0 OR p_lines IS NULL OR jsonb_typeof(p_lines)<>'array' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT';
  END IF;
  IF jsonb_array_length(p_lines) NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT_LINES'; END IF;
  IF jsonb_typeof(p_payments) IS DISTINCT FROM 'array' OR jsonb_array_length(p_payments)>10 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PAYMENT_SELECTION'; END IF;
  IF (SELECT count(DISTINCT value) FROM jsonb_array_elements(p_payments))<>jsonb_array_length(p_payments) OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_payments) WHERE jsonb_typeof(value)<>'string') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PAYMENT_SELECTION'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('checkout:'||p_tenant::text||':'||p_store::text||':'||p_request::text,0));
  SELECT * INTO v_sale FROM retail.sale WHERE tenant_id=p_tenant AND store_id=p_store AND request_id=p_request;
  IF FOUND THEN
    IF ROW(v_sale.shift_id,v_sale.actor_id,v_sale.request_lines,v_sale.cash_received_minor,v_sale.request_payment_ids) IS DISTINCT FROM ROW(p_shift,p_actor,p_lines,p_received,p_payments) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN v_sale;
  END IF;
  SELECT * INTO v_shift FROM retail.cash_shift WHERE tenant_id=p_tenant AND store_id=p_store AND id=p_shift FOR UPDATE;
  IF NOT FOUND OR v_shift.actor_id<>p_actor THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SHIFT_FORBIDDEN'; END IF;
  IF v_shift.closed_at IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='SHIFT_CLOSED'; END IF;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(p_lines) x WHERE x ? 'discount_minor') THEN
    IF EXISTS(SELECT 1 FROM retail.offline_sale_lease WHERE tenant_id=p_tenant AND store_id=p_store AND request_id=p_request) THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='OFFLINE_LEASE_REQUIRED'; END IF;
    SELECT * INTO approval FROM retail.sale_discount_authorization WHERE tenant_id=p_tenant AND store_id=p_store AND request_id=p_request;
    IF NOT FOUND OR ROW(approval.shift_id,approval.cashier_id,approval.lines) IS DISTINCT FROM ROW(p_shift,p_actor,p_lines) OR approval.expires_at<=clock_timestamp() THEN
      RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='DISCOUNT_AUTHORIZATION_REQUIRED'; END IF;
  END IF;
  FOR v_line IN SELECT value FROM jsonb_array_elements(p_lines) LOOP
    IF jsonb_typeof(v_line)<>'object' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT_LINE'; END IF;
    IF NOT (v_line ?& ARRAY['product_id','quantity','price_version']) OR (v_line - ARRAY['product_id','quantity','price_version','discount_minor'])<>'{}'::jsonb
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
    v_line_total:=retail.round_cost(v_price::numeric*v_qty,CASE WHEN v_unit='GRAM' THEN 1000 ELSE 1 END);
    IF v_line ? 'discount_minor' AND (jsonb_typeof(v_line->'discount_minor') IS DISTINCT FROM 'string' OR (v_line->>'discount_minor') !~ '^[1-9][0-9]{0,18}$') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CHECKOUT_LINE'; END IF;
    v_discount:=coalesce((v_line->>'discount_minor')::bigint,0);
    IF v_discount>v_line_total THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='DISCOUNT_EXCEEDS_GROSS'; END IF;
    v_line_total:=v_line_total-v_discount;
    v_total:=v_total+v_line_total;
    v_quotes:=v_quotes||jsonb_build_array(jsonb_build_object('product',v_product,'quantity',v_qty,'price_version',v_version,'unit',v_unit,'price',v_price,'total',v_line_total));
  END LOOP;
  FOR v_payment_id IN SELECT value::uuid FROM jsonb_array_elements_text(p_payments) ORDER BY value LOOP
    SELECT * INTO v_payment FROM retail.payment_confirmation WHERE tenant_id=p_tenant AND store_id=p_store AND id=v_payment_id AND shift_id=p_shift AND checkout_request_id=p_request;
    IF NOT FOUND OR EXISTS(SELECT 1 FROM retail.sale_payment WHERE tenant_id=p_tenant AND store_id=p_store AND confirmation_id=v_payment_id) OR EXISTS(SELECT 1 FROM retail.payment_reversal WHERE tenant_id=p_tenant AND store_id=p_store AND confirmation_id=v_payment_id) THEN
      RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='PAYMENT_NOT_CONFIRMED';
    END IF;
    v_non_cash:=v_non_cash+v_payment.amount_minor;
  END LOOP;
  IF EXISTS(SELECT 1 FROM retail.payment_confirmation c WHERE c.tenant_id=p_tenant AND c.store_id=p_store AND c.checkout_request_id=p_request AND NOT (p_payments ? c.id::text) AND NOT EXISTS(SELECT 1 FROM retail.payment_reversal r WHERE r.tenant_id=c.tenant_id AND r.store_id=c.store_id AND r.confirmation_id=c.id)) THEN
    RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='PAYMENT_SELECTION_INCOMPLETE';
  END IF;
  IF v_non_cash>v_total THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='NONCASH_EXCEEDS_TOTAL'; END IF;
  IF p_received<v_total-v_non_cash THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INSUFFICIENT_CASH'; END IF;
  INSERT INTO retail.sale(tenant_id,store_id,request_id,shift_id,actor_id,request_lines,total_minor,cash_received_minor,change_minor,noncash_minor,request_payment_ids)
  VALUES(p_tenant,p_store,p_request,p_shift,p_actor,p_lines,v_total,p_received,p_received-(v_total-v_non_cash),v_non_cash,p_payments) RETURNING * INTO v_sale;
  FOR v_line IN SELECT value FROM jsonb_array_elements(v_quotes) LOOP
    v_stock_request:=gen_random_uuid();
    PERFORM retail.apply_stock_movement(p_tenant,p_store,(v_line->>'product')::uuid,v_stock_request,p_actor,'SELL',(v_line->>'quantity')::bigint,'sale:'||v_sale.id::text);
    INSERT INTO retail.sale_line(tenant_id,store_id,sale_id,product_id,price_version,base_unit,quantity,unit_price_minor,line_total_minor,stock_request_id)
    VALUES(p_tenant,p_store,v_sale.id,(v_line->>'product')::uuid,(v_line->>'price_version')::bigint,(v_line->>'unit')::retail.base_unit,(v_line->>'quantity')::bigint,(v_line->>'price')::bigint,(v_line->>'total')::bigint,v_stock_request);
  END LOOP;
  FOR v_payment_id IN SELECT value::uuid FROM jsonb_array_elements_text(p_payments) LOOP
    INSERT INTO retail.sale_payment VALUES(p_tenant,p_store,v_sale.id,v_payment_id);
  END LOOP;
  INSERT INTO retail.cash_movement(tenant_id,store_id,request_id,shift_id,actor_id,kind,amount_minor,reason,sale_id)
  VALUES(p_tenant,p_store,gen_random_uuid(),p_shift,p_actor,'SALE',v_total-v_non_cash,CASE WHEN v_non_cash=0 THEN 'cash sale' ELSE 'cash component of sale' END,v_sale.id);
  INSERT INTO retail.sale_receipt(tenant_id,store_id,sale_id,snapshot)
  SELECT p_tenant,p_store,v_sale.id,jsonb_build_object('saleId',v_sale.id,'createdAt',v_sale.created_at,'currency',v_sale.currency,'store',st.name,'register',rg.name,'cashierId',p_actor,'totalMinor',v_sale.total_minor::text,'cashMinor',(v_sale.total_minor-v_sale.noncash_minor)::text,'noncashMinor',v_sale.noncash_minor::text,'receivedMinor',p_received::text,'changeMinor',v_sale.change_minor::text,'kind','COMMERCIAL_NON_FISCAL','lines',(SELECT jsonb_agg(jsonb_build_object('productId',sl.product_id,'sku',p.sku,'name',p.name,'unit',sl.base_unit,'quantity',sl.quantity::text,'priceVersion',sl.price_version::text,'priceMinor',sl.unit_price_minor::text,'grossMinor',retail.round_cost(sl.unit_price_minor::numeric*sl.quantity,CASE WHEN sl.base_unit='GRAM' THEN 1000 ELSE 1 END)::text,'discountMinor',(retail.round_cost(sl.unit_price_minor::numeric*sl.quantity,CASE WHEN sl.base_unit='GRAM' THEN 1000 ELSE 1 END)-sl.line_total_minor)::text,'totalMinor',sl.line_total_minor::text) ORDER BY sl.product_id) FROM retail.sale_line sl JOIN retail.product p ON p.tenant_id=sl.tenant_id AND p.id=sl.product_id WHERE sl.tenant_id=p_tenant AND sl.store_id=p_store AND sl.sale_id=v_sale.id))
  FROM retail.store st JOIN retail.register rg ON rg.tenant_id=st.tenant_id AND rg.store_id=st.id WHERE st.tenant_id=p_tenant AND st.id=p_store AND rg.id=v_shift.register_id;
  RETURN v_sale;
END $$;
CREATE OR REPLACE FUNCTION retail.api_supply_command(p_hash text,p_request uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; old retail.admin_command; result jsonb; pid uuid; oid uuid; sid uuid; cid uuid;
 b retail.stock_balance; pl retail.purchase_line; unit retail.base_unit; ver bigint; qty bigint;
 price bigint; cost bigint; expiry date; line jsonb; active_product boolean; imported jsonb:='[]'::jsonb; code_row jsonb; scaled numeric; divisor bigint; factor retail.purchase_conversion; due date;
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
 WHEN 'weight-label-profile' THEN
   INSERT INTO retail.weight_label_profile VALUES(a.tenant_id,a.store_id,p_input->>'prefix',a.staff_id);
   result:=jsonb_build_object('id',p_request);
 WHEN 'conversion-version' THEN
   sid:=(p_input->>'supplierId')::uuid;pid:=(p_input->>'productId')::uuid;
   PERFORM 1 FROM retail.supplier WHERE tenant_id=a.tenant_id AND id=sid FOR UPDATE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SUPPLIER_UNAVAILABLE'; END IF;
   SELECT coalesce(max(version),0) INTO ver FROM retail.purchase_conversion WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND supplier_id=sid AND product_id=pid AND source_unit=p_input->>'sourceUnit';
   IF ver IS DISTINCT FROM (p_input->>'expectedVersion')::bigint THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='STALE_CONVERSION'; END IF;
   INSERT INTO retail.purchase_conversion VALUES(a.tenant_id,a.store_id,sid,pid,p_input->>'sourceUnit',ver+1,(p_input->>'numerator')::bigint,(p_input->>'denominator')::bigint,a.staff_id);
   result:=jsonb_build_object('id',pid,'version',(ver+1)::text);
 WHEN 'credit-terms' THEN
   oid:=(p_input->>'orderId')::uuid;due:=(p_input->>'dueDate')::date;
   PERFORM 1 FROM retail.purchase_order WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=oid AND due>=(created_at AT TIME ZONE 'America/Bogota')::date FOR UPDATE;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PURCHASE_UNAVAILABLE'; END IF;
   INSERT INTO retail.purchase_credit_terms VALUES(a.tenant_id,a.store_id,oid,a.staff_id,due,p_input->>'reference');
   result:=jsonb_build_object('id',oid);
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
 WHEN 'receive','receive-converted','receive-versioned' THEN
   oid:=(p_input->>'orderId')::uuid;pid:=(p_input->>'productId')::uuid;qty:=(p_input->>'quantity')::bigint;
   IF p_action='receive-versioned' THEN
    SELECT o.supplier_id INTO sid FROM retail.purchase_order o WHERE o.tenant_id=a.tenant_id AND o.store_id=a.store_id AND o.id=oid;
    PERFORM 1 FROM retail.supplier WHERE tenant_id=a.tenant_id AND id=sid FOR SHARE;
    SELECT * INTO factor FROM retail.purchase_conversion WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND supplier_id=sid AND product_id=pid AND source_unit=p_input->>'sourceUnit' ORDER BY version DESC LIMIT 1;
    IF NOT FOUND OR factor.version IS DISTINCT FROM (p_input->>'conversionVersion')::bigint THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='STALE_CONVERSION'; END IF;
    scaled:=qty::numeric*factor.numerator;
    IF mod(scaled,factor.denominator::numeric)<>0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INEXACT_CONVERSION'; END IF;
    qty:=div(scaled,factor.denominator::numeric)::bigint;
   END IF;
   IF p_action='receive-converted' THEN
    divisor:=(p_input->>'denominator')::bigint;
    IF qty IS NULL OR qty<=0 OR divisor IS NULL OR divisor<=0 OR coalesce((p_input->>'numerator')::bigint,0)<=0 OR nullif(btrim(p_input->>'sourceUnit'),'') IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_RECEIPT'; END IF;
    scaled:=qty::numeric*(p_input->>'numerator')::bigint;
    IF mod(scaled,divisor::numeric)<>0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INEXACT_CONVERSION'; END IF;
    qty:=div(scaled,divisor::numeric)::bigint;
   END IF;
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
CREATE OR REPLACE FUNCTION retail.api_reconcile_command(p_hash text,p_request uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; old retail.admin_command; result jsonb; pid uuid; oid uuid; sid uuid; shiftid uuid; lotid uuid;
 sh retail.cash_shift; sl retail.sale_line; b retail.stock_balance; l retail.stock_lot;
 qty bigint; prior_qty bigint; prior_refund bigint; prior_cost bigint; original_cost bigint; amount bigint; cost bigint; change_qty bigint; counted bigint; added bigint; available numeric; reason text; receipt retail.purchase_receipt; valuation retail.stock_value; credit bigint; recoverable bigint; returned retail.supplier_return;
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
   SELECT coalesce(sum(received_cost_minor),0)-(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_payment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid)-(SELECT coalesce(sum(credit_minor-recoverable_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid)
     INTO available FROM retail.purchase_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid;
   IF credit>available AND p_input->>'recognizeRecoverable' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='SUPPLIER_RETURN_EXCEEDS_LIABILITY'; END IF;
   recoverable:=greatest(credit-available,0)::bigint;
   INSERT INTO retail.supplier_return(tenant_id,store_id,id,order_id,receipt_id,product_id,actor_id,quantity,credit_minor,carrying_cost_minor,credit_reference,reason,recoverable_minor)
    VALUES(a.tenant_id,a.store_id,p_request,oid,lotid,pid,a.staff_id,qty,credit,cost,p_input->>'creditReference',p_input->>'reason',recoverable);
   PERFORM retail.apply_stock_movement(a.tenant_id,a.store_id,pid,p_request,a.staff_id,'ADJUST',-qty,'supplier-return:'||lotid);
   result:=jsonb_build_object('id',p_request,'quantity',qty::text,'creditMinor',credit::text,'costMinor',cost::text,'outstandingMinor',greatest(available-credit,0)::text);
   IF recoverable>0 THEN result:=result||jsonb_build_object('recoverableMinor',recoverable::text); END IF;
 WHEN 'operating-expense' THEN
   amount:=(p_input->>'amountMinor')::bigint;
   IF p_input->>'outsideCashLedger' IS DISTINCT FROM 'true' OR amount IS NULL OR amount<=0 OR (p_input->>'incurredOn')::date>(clock_timestamp() AT TIME ZONE 'America/Bogota')::date THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_OPERATING_EXPENSE'; END IF;
   INSERT INTO retail.operating_expense(tenant_id,store_id,id,actor_id,incurred_on,amount_minor,category,reference,reason)
   VALUES(a.tenant_id,a.store_id,p_request,a.staff_id,(p_input->>'incurredOn')::date,amount,p_input->>'category',p_input->>'reference',p_input->>'reason');
   result:=jsonb_build_object('id',p_request,'amountMinor',amount::text);
 WHEN 'supplier-credit-recovery' THEN
   SELECT * INTO returned FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=(p_input->>'returnId')::uuid;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLIER_RETURN'; END IF;
   PERFORM 1 FROM retail.purchase_order WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=returned.order_id FOR UPDATE;
   amount:=(p_input->>'amountMinor')::bigint;
   SELECT returned.recoverable_minor-coalesce(sum(amount_minor),0) INTO available FROM retail.supplier_credit_recovery WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND return_id=returned.id;
   IF amount IS NULL OR amount<=0 OR amount>available THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='RECOVERY_EXCEEDS_CREDIT'; END IF;
   INSERT INTO retail.supplier_credit_recovery(tenant_id,store_id,id,return_id,actor_id,amount_minor,reference) VALUES(a.tenant_id,a.store_id,p_request,returned.id,a.staff_id,amount,p_input->>'reference');
   result:=jsonb_build_object('id',p_request,'amountMinor',amount::text,'recoverableMinor',(available-amount)::text);
 WHEN 'supplier-payment' THEN
   oid:=(p_input->>'orderId')::uuid;amount:=(p_input->>'amountMinor')::bigint;
   PERFORM 1 FROM retail.purchase_order WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=oid FOR UPDATE;
   IF NOT FOUND OR amount IS NULL OR amount<=0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPLIER_PAYMENT'; END IF;
   SELECT coalesce(sum(received_cost_minor),0)-(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_payment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid)-(SELECT coalesce(sum(credit_minor-recoverable_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=oid)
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
DECLARE a record; received numeric; paid numeric; credits numeric; recoverable numeric; recovered numeric; terms retail.purchase_credit_terms; result jsonb;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF a.role<>'ADMIN' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='RECONCILE_ADMIN_REQUIRED'; END IF;
 PERFORM 1 FROM retail.purchase_order WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND id=p_order;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PURCHASE_UNAVAILABLE'; END IF;
 SELECT coalesce(sum(received_cost_minor),0),(SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_payment WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order),(SELECT coalesce(sum(credit_minor-recoverable_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order)
 ,(SELECT coalesce(sum(recoverable_minor),0) FROM retail.supplier_return WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order),(SELECT coalesce(sum(cr.amount_minor),0) FROM retail.supplier_credit_recovery cr JOIN retail.supplier_return sr ON sr.tenant_id=cr.tenant_id AND sr.store_id=cr.store_id AND sr.id=cr.return_id WHERE sr.tenant_id=a.tenant_id AND sr.store_id=a.store_id AND sr.order_id=p_order)
 INTO received,paid,credits,recoverable,recovered FROM retail.purchase_line WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order;
 result:=jsonb_build_object('orderId',p_order,'receivedMinor',received::text,'paidMinor',paid::text,'outstandingMinor',(received-paid-credits)::text);
 IF credits<>0 THEN result:=result||jsonb_build_object('supplierCreditMinor',credits::text); END IF;
 IF recoverable<>0 THEN result:=result||jsonb_build_object('recoverableMinor',(recoverable-recovered)::text,'recoveredMinor',recovered::text); END IF;
 SELECT * INTO terms FROM retail.purchase_credit_terms WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND order_id=p_order;
 IF FOUND THEN result:=result||jsonb_build_object('dueDate',terms.due_date,'creditReference',terms.reference); END IF;
 RETURN result;
END $$;
CREATE FUNCTION retail.api_weight_label(p_hash text,p_code text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; check_sum integer:=0; i integer; grams bigint; item record;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_code IS NULL OR p_code !~ '^[0-9]{13}$' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_WEIGHT_LABEL'; END IF;
 FOR i IN 1..12 LOOP check_sum:=check_sum+substring(p_code,i,1)::integer*CASE WHEN i%2=0 THEN 3 ELSE 1 END; END LOOP;
 grams:=substring(p_code,8,5)::bigint;
 IF (10-check_sum%10)%10<>substring(p_code,13,1)::integer OR grams<=0 OR NOT EXISTS(SELECT 1 FROM retail.weight_label_profile WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND prefix=left(p_code,2)) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_WEIGHT_LABEL'; END IF;
 SELECT p.id,c.version,pp.price_minor INTO item FROM retail.product_code pc JOIN retail.product p ON p.tenant_id=pc.tenant_id AND p.id=pc.product_id JOIN retail.current_price c ON c.tenant_id=p.tenant_id AND c.product_id=p.id JOIN retail.product_price pp ON pp.tenant_id=c.tenant_id AND pp.store_id=c.store_id AND pp.product_id=c.product_id AND pp.version=c.version WHERE pc.tenant_id=a.tenant_id AND pc.kind='PLU' AND pc.code=substring(p_code,3,5) AND p.active AND p.base_unit='GRAM' AND c.store_id=a.store_id;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_WEIGHT_LABEL'; END IF;
 RETURN jsonb_build_object('productId',item.id,'quantity',grams::text,'priceVersion',item.version::text,'priceMinor',item.price_minor::text,'totalMinor',retail.round_cost(item.price_minor::numeric*grams,1000)::text);
END $$;
CREATE OR REPLACE FUNCTION retail.api_finance_period(p_hash text,p_from date,p_to date)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record; start_at timestamptz; end_at timestamptz; rev numeric; cost numeric; unknowns bigint;
 refunds numeric; reversed_cost numeric; waste numeric; adjustment numeric; expenses numeric; receipts numeric; payments numeric; credits numeric; returned_value numeric; outside_expense numeric; recovered numeric; result jsonb;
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
 (SELECT coalesce(sum(amount_minor),0) FROM retail.operating_expense WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND incurred_on BETWEEN p_from AND p_to),
 (SELECT coalesce(sum(amount_minor),0) FROM retail.supplier_credit_recovery WHERE tenant_id=a.tenant_id AND store_id=a.store_id AND created_at>=start_at AND created_at<end_at)
 INTO rev,cost,unknowns,refunds,reversed_cost,waste,adjustment,expenses,receipts,payments,credits,returned_value,outside_expense,recovered
 FROM sales CROSS JOIN returns CROSS JOIN valuation;
 result:=jsonb_build_object('from',p_from,'to',p_to,'grossSalesMinor',rev::text,'refundMinor',refunds::text,'netSalesMinor',(rev-refunds)::text,
 'knownCostMinor',(cost-reversed_cost)::text,'unknownCostLines',unknowns::text,'grossMarginMinor',CASE WHEN unknowns=0 THEN (rev-refunds-cost+reversed_cost)::text ELSE NULL END,
 'wasteCostMinor',waste::text,'inventoryAdjustmentMinor',adjustment::text,'cashExpenseMinor',expenses::text,'receiptsMinor',receipts::text,'recordedSupplierPaymentsMinor',payments::text);
 IF credits<>0 OR returned_value<>0 THEN result:=result||jsonb_build_object('supplierCreditMinor',credits::text,'supplierReturnCostMinor',returned_value::text,'supplierReturnVarianceMinor',(credits-returned_value)::text); END IF;
 IF outside_expense<>0 THEN result:=result||jsonb_build_object('outsideCashExpenseMinor',outside_expense::text); END IF;
 IF recovered<>0 THEN result:=result||jsonb_build_object('supplierRecoveryMinor',recovered::text); END IF;
 RETURN result;
END $$;
CREATE FUNCTION retail.api_operating_result(p_hash text,p_from date,p_to date) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE x jsonb; result numeric;
BEGIN
 x:=retail.api_finance_period(p_hash,p_from,p_to);
 result:=(x->>'grossMarginMinor')::numeric-(x->>'wasteCostMinor')::numeric+(x->>'inventoryAdjustmentMinor')::numeric-(x->>'cashExpenseMinor')::numeric-coalesce((x->>'outsideCashExpenseMinor')::numeric,0)+coalesce((x->>'supplierReturnVarianceMinor')::numeric,0);
 RETURN x||jsonb_build_object('operatingResultMinor',result::text,'basis','RECORDED_OPERATIONS_ONLY','isCompleteAccounting',false);
END $$;
CREATE OR REPLACE FUNCTION retail.api_catalog(p_hash text,p_after uuid,p_limit integer)
RETURNS TABLE(id uuid,sku text,name text,base_unit retail.base_unit,price_minor text,price_version text,available text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,retail,pg_temp AS $$
DECLARE a record;
BEGIN
 SELECT * INTO STRICT a FROM retail.auth_identity(p_hash);
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_LIMIT'; END IF;
 RETURN QUERY
 WITH page AS MATERIALIZED (
  SELECT c.product_id,c.version FROM retail.current_price c
  JOIN retail.product p ON p.tenant_id=c.tenant_id AND p.id=c.product_id AND p.active
  WHERE c.tenant_id=a.tenant_id AND c.store_id=a.store_id
    AND c.product_id>=coalesce(p_after,'00000000-0000-0000-0000-000000000000'::uuid)
    AND (p_after IS NULL OR c.product_id<>p_after)
  ORDER BY c.product_id LIMIT p_limit
 )
 SELECT p.id,p.sku,p.name,p.base_unit,pr.price_minor::text,c.version::text,
 CASE WHEN v.product_id IS NULL THEN (COALESCE(b.on_hand,0)-COALESCE(b.reserved,0))::text ELSE
 (SELECT coalesce(sum(l.remaining-l.reserved),0)::text FROM retail.stock_lot l WHERE l.tenant_id=a.tenant_id AND l.store_id=a.store_id AND l.product_id=p.id AND (l.expires_on IS NULL OR l.expires_on>=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date)) END
 FROM page c JOIN retail.product p ON p.tenant_id=a.tenant_id AND p.id=c.product_id
 JOIN retail.product_price pr ON pr.tenant_id=a.tenant_id AND pr.store_id=a.store_id AND pr.product_id=c.product_id AND pr.version=c.version
 LEFT JOIN retail.stock_balance b ON b.tenant_id=a.tenant_id AND b.store_id=a.store_id AND b.product_id=p.id
 LEFT JOIN retail.stock_value v ON v.tenant_id=a.tenant_id AND v.store_id=a.store_id AND v.product_id=p.id
 ORDER BY p.id;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA retail FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA retail FROM PUBLIC;
COMMIT;
