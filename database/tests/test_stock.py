#!/usr/bin/env python3
"""Real PostgreSQL tests in an isolated, disposable, networkless Docker container."""
import concurrent.futures
import json
import subprocess
import time
import unittest
import uuid
from pathlib import Path
ROOT=Path(__file__).resolve().parents[2]
IMAGE="postgres@sha256:57c72fd2a128e416c7fcc499958864df5301e940bca0a56f58fddf30ffc07777"
def uid(): return str(uuid.uuid4())
class StockDatabaseTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.container="minimarket-f01-stock-"+uuid.uuid4().hex[:12]
        subprocess.run(["docker","run","--rm","--detach","--network","none","--memory","512m","--cpus","2","--pids-limit","128","--label","project=minimarket-cloud","--name",cls.container,"-e","POSTGRES_HOST_AUTH_METHOD=trust","-e","POSTGRES_DB=minimarket_test",IMAGE],check=True,capture_output=True,text=True,timeout=180)
        cls.addClassCleanup(lambda: subprocess.run(["docker","rm","-f",cls.container],capture_output=True,text=True,timeout=30))
        for _ in range(60):
            p=subprocess.run(["docker","exec",cls.container,"pg_isready","-h","127.0.0.1","-U","postgres","-d","minimarket_test"],capture_output=True,timeout=5)
            if p.returncode==0: break
            time.sleep(.5)
        else: raise RuntimeError("isolated PostgreSQL failed readiness")
        print("PostgreSQL:",cls.sql("SHOW server_version;"),flush=True)
        for migration in sorted((ROOT/"database/migrations").glob("*.sql")):
            cls.sql(migration.read_text())
        cls.tenant,cls.other,cls.store,cls.other_store,cls.admin,cls.cashier,cls.other_actor=[uid() for _ in range(7)]
        cls.sql(f"""
INSERT INTO retail.tenant VALUES ('{cls.tenant}','Fixture A'),('{cls.other}','Fixture B');
INSERT INTO retail.store VALUES ('{cls.tenant}','{cls.store}','Fixture A'),('{cls.other}','{cls.other_store}','Fixture B');
INSERT INTO retail.staff(tenant_id,id,role) VALUES ('{cls.tenant}','{cls.admin}','ADMIN'),('{cls.tenant}','{cls.cashier}','CASHIER'),('{cls.other}','{cls.other_actor}','ADMIN');
INSERT INTO retail.staff_store(tenant_id,store_id,staff_id) VALUES ('{cls.tenant}','{cls.store}','{cls.admin}'),('{cls.tenant}','{cls.store}','{cls.cashier}'),('{cls.other}','{cls.other_store}','{cls.other_actor}');
CREATE ROLE fixture_runtime NOLOGIN;
CREATE ROLE fixture_ungranted NOLOGIN;
CREATE ROLE fixture_cash_runtime NOLOGIN;
GRANT USAGE ON SCHEMA retail TO fixture_runtime,fixture_ungranted,fixture_cash_runtime;
GRANT EXECUTE ON FUNCTION retail.apply_stock_movement(uuid,uuid,uuid,uuid,uuid,retail.stock_kind,bigint,text) TO fixture_runtime;
GRANT EXECUTE ON FUNCTION retail.checkout_cash(uuid,uuid,uuid,uuid,uuid,jsonb,bigint) TO fixture_cash_runtime;
""")
    @classmethod
    def invoke(cls,sql):
        return subprocess.run(["docker","exec","-i",cls.container,"psql","-X","-qAt","-v","ON_ERROR_STOP=1","-U","postgres","-d","minimarket_test"],input=sql,capture_output=True,text=True,timeout=30)
    @classmethod
    def sql(cls,sql):
        r=cls.invoke(sql)
        if r.returncode: raise AssertionError(r.stderr)
        return r.stdout.strip()
    def denied(self,sql,marker):
        r=self.invoke(sql)
        self.assertNotEqual(r.returncode,0); self.assertIn(marker,r.stderr)
    def setUp(self):
        self.product=uid()
        self.sql(f"INSERT INTO retail.product(tenant_id,id,sku,name,base_unit) VALUES ('{self.tenant}','{self.product}','{self.product}','Fixture product','GRAM');")
    def command(self,kind,qty,request=None,actor=None,product=None,tenant=None,store=None,reason="fixture operation"):
        return f"SELECT physical_after,reserved_after,balance_version FROM retail.apply_stock_movement('{tenant or self.tenant}','{store or self.store}','{product or self.product}','{request or uid()}','{actor or self.admin}','{kind}',{qty},'{reason}');"
    def movement(self,kind,qty,**kw): return self.sql(self.command(kind,qty,**kw))
    def balance(self):
        return self.sql(f"SELECT on_hand,reserved,version FROM retail.stock_balance WHERE tenant_id='{self.tenant}' AND store_id='{self.store}' AND product_id='{self.product}';")
    def ledger_count(self):
        return int(self.sql(f"SELECT count(*) FROM retail.stock_movement WHERE tenant_id='{self.tenant}' AND store_id='{self.store}' AND product_id='{self.product}';"))
    def test_auth_rate_atomic_concurrent_limit_and_private_boundary(self):
        # Separate actual PostgreSQL sessions, one shared account and unique peers.
        import hashlib
        digest=lambda x: hashlib.sha256(x.encode()).hexdigest()
        key=digest("lab-deployment-key"); account=digest("concurrent-lab-account")
        commands=[f"SELECT retail.auth_rate_admit('{key}','{digest('peer-'+str(i))}','{account}');" for i in range(12)]
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            results=list(pool.map(self.invoke,commands))
        self.assertTrue(all(x.returncode==0 for x in results))
        self.assertEqual(sum(x.stdout.strip()=="t" for x in results),8)
        self.assertEqual(sum(x.stdout.strip()=="f" for x in results),4)
        self.assertEqual(self.sql(f"SELECT attempts FROM retail.auth_rate_bucket WHERE kind='ACCOUNT' AND digest='{account}';"),"8")
        self.denied(f"SELECT retail.auth_rate_admit('{digest('wrong-key')}','{digest('peer-x')}','{account}');","AUTH_RATE_KEY_MISMATCH")
        self.denied(f"SET ROLE fixture_ungranted; SELECT retail.auth_rate_admit('{key}','{digest('peer-x')}','{account}');","permission denied")
        self.denied("SET ROLE fixture_runtime; SELECT * FROM retail.auth_rate_bucket;","permission denied")
    def test_auth_rate_capacity_preserves_active_and_reuses_expired_slots(self):
        # Inject a saturated synthetic pool in a transaction; all test changes roll back.
        import hashlib
        key=hashlib.sha256(b"lab-deployment-key").hexdigest()
        q=f"""
BEGIN;
UPDATE retail.auth_rate_bucket SET digest='{key}' WHERE slot=0;
UPDATE retail.auth_rate_bucket SET kind=NULL,digest=NULL,expires_at=NULL,attempts=0 WHERE slot>0;
UPDATE retail.auth_rate_bucket SET kind='IP',digest=lpad(to_hex(slot),64,'0'),expires_at=clock_timestamp()+interval '10 minutes',attempts=1 WHERE slot>0;
SELECT retail.auth_rate_admit('{key}',repeat('a',64),repeat('b',64));
SELECT count(*) FROM retail.auth_rate_bucket;
SELECT count(*) FROM retail.auth_rate_bucket WHERE slot>0 AND attempts=1;
UPDATE retail.auth_rate_bucket SET expires_at=clock_timestamp()-interval '1 second' WHERE slot IN (1,2);
SELECT retail.auth_rate_admit('{key}',repeat('a',64),repeat('b',64));
SELECT count(*) FROM retail.auth_rate_bucket WHERE slot>0;
SELECT count(*) FROM retail.auth_rate_bucket WHERE slot IN (1,2) AND digest IN (repeat('a',64),repeat('b',64)) AND attempts=1;
ROLLBACK;
"""
        self.assertEqual(self.sql(q).splitlines(),["f","4097","4096","t","4096","2"])
    def test_receipt_and_weighted_sale(self):
        self.assertEqual(self.movement("RECEIVE",10000),"10000|0|1")
        self.assertEqual(self.movement("SELL",1250,actor=self.cashier),"8750|0|2")
        self.assertEqual(self.ledger_count(),2)
    def test_replay_100(self):
        key=uid(); cmd=self.command("RECEIVE",5000,request=key)
        self.assertEqual(len(self.sql(cmd*100).splitlines()),100)
        self.assertEqual(self.balance(),"5000|0|1")
        self.assertEqual(self.ledger_count(),1)
    def test_replay_original_snapshot(self):
        key=uid(); self.movement("RECEIVE",5000,request=key); self.movement("SELL",1000)
        self.assertEqual(self.movement("RECEIVE",5000,request=key),"5000|0|1")
        self.assertEqual(self.balance(),"4000|0|2")
    def test_conflicting_idempotency(self):
        key=uid(); self.movement("RECEIVE",100,request=key)
        self.denied(self.command("RECEIVE",101,request=key),"IDEMPOTENCY_CONFLICT")
        self.assertEqual(self.balance(),"100|0|1")
    def test_concurrent_replay(self):
        cmd=self.command("RECEIVE",500,request=uid())
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            results=list(pool.map(lambda _:self.invoke(cmd),range(12)))
        self.assertTrue(all(x.returncode==0 and x.stdout.strip()=="500|0|1" for x in results))
        self.assertEqual(self.ledger_count(),1)
    def test_concurrent_last_stock(self):
        self.movement("RECEIVE",1000)
        commands=[self.command("SELL",1000,actor=self.cashier) for _ in range(8)]
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            results=list(pool.map(self.invoke,commands))
        self.assertEqual(sum(x.returncode==0 for x in results),1)
        self.assertTrue(all(x.returncode==0 or "INSUFFICIENT_AVAILABLE_STOCK" in x.stderr for x in results))
        self.assertEqual(self.balance(),"0|0|2")
        self.assertEqual(self.ledger_count(),2)
    def test_no_negative(self):
        self.denied(self.command("SELL",1),"INSUFFICIENT_AVAILABLE_STOCK")
        self.assertEqual(self.balance(),"")
        self.assertEqual(self.ledger_count(),0)
    def test_reservation_and_release(self):
        self.movement("RECEIVE",1000); self.movement("RESERVE",600,actor=self.cashier)
        self.denied(self.command("SELL",401,actor=self.cashier),"INSUFFICIENT_AVAILABLE_STOCK")
        self.assertEqual(self.movement("RELEASE",200,actor=self.cashier),"1000|400|3")
        self.assertEqual(self.movement("CONSUME_RESERVED",400,actor=self.cashier),"600|0|4")
    def test_over_release(self):
        self.movement("RECEIVE",1000); self.movement("RESERVE",100)
        self.denied(self.command("RELEASE",101),"INSUFFICIENT_AVAILABLE_STOCK")
        self.assertEqual(self.balance(),"1000|100|2")
    def test_compensating_return_waste_adjust(self):
        self.movement("RECEIVE",100); self.movement("SELL",25); self.movement("RETURN",5)
        self.movement("WASTE",3); self.assertEqual(self.movement("ADJUST",-2),"75|0|5")
        self.assertEqual(self.ledger_count(),5)
    def test_cross_tenant_actor(self):
        self.denied(self.command("RECEIVE",10,actor=self.other_actor),"STOCK_ACTOR_FORBIDDEN")
    def test_cross_tenant_product(self):
        other_product=uid()
        self.sql(f"INSERT INTO retail.product(tenant_id,id,sku,name,base_unit) VALUES ('{self.other}','{other_product}','{other_product}','Fixture other','EACH');")
        self.denied(self.command("RECEIVE",10,product=other_product),"PRODUCT_NOT_FOUND")
    def test_cashier_cannot_adjust(self):
        self.denied(self.command("ADJUST",10,actor=self.cashier),"STOCK_ROLE_FORBIDDEN")
    def test_unauthorized_store(self):
        self.denied(self.command("RECEIVE",10,store=self.other_store),"STOCK_ACTOR_FORBIDDEN")
    def test_atomic_rollback(self):
        self.movement("RECEIVE",100)
        self.denied("BEGIN;"+self.command("SELL",20)+self.command("SELL",100)+"COMMIT;","INSUFFICIENT_AVAILABLE_STOCK")
        self.assertEqual(self.balance(),"100|0|1")
    def test_ledger_immutable(self):
        self.movement("RECEIVE",100)
        where=f" WHERE tenant_id='{self.tenant}' AND product_id='{self.product}'"
        self.denied("UPDATE retail.stock_movement SET reason='altered'"+where+";","IMMUTABLE_STOCK_LEDGER")
        self.denied("DELETE FROM retail.stock_movement"+where+";","IMMUTABLE_STOCK_LEDGER")
        self.denied("TRUNCATE retail.stock_movement;","foreign key constraint")
        self.denied("TRUNCATE retail.stock_movement,retail.sale_line;","foreign key constraint")
        self.denied("TRUNCATE retail.stock_movement,retail.sale_line,retail.purchase_receipt,retail.stock_lot,retail.stock_valuation,retail.lot_allocation;","foreign key constraint")
        self.denied("TRUNCATE retail.stock_movement,retail.sale_line,retail.purchase_receipt,retail.stock_lot,retail.stock_valuation,retail.lot_allocation,retail.sale_refund,retail.inventory_count;","foreign key constraint")
        self.denied("TRUNCATE retail.stock_movement,retail.sale_line,retail.purchase_receipt,retail.stock_lot,retail.stock_valuation,retail.lot_allocation,retail.sale_refund,retail.inventory_count,retail.cart_lot,retail.cart_stock_event;","foreign key constraint")
        self.denied("TRUNCATE retail.stock_movement,retail.sale_line,retail.purchase_receipt,retail.stock_lot,retail.stock_valuation,retail.lot_allocation,retail.sale_refund,retail.inventory_count,retail.cart_lot,retail.cart_stock_event,retail.supplier_return;","foreign key constraint")
        self.denied("TRUNCATE retail.stock_movement,retail.sale_line,retail.purchase_receipt,retail.stock_lot,retail.stock_valuation,retail.lot_allocation,retail.sale_refund,retail.inventory_count,retail.cart_lot,retail.cart_stock_event,retail.supplier_return,retail.supplier_credit_recovery;","foreign key constraint")
        self.denied("TRUNCATE retail.stock_movement,retail.sale_line,retail.purchase_receipt,retail.stock_lot,retail.stock_valuation,retail.lot_allocation,retail.sale_refund,retail.inventory_count,retail.cart_lot,retail.cart_stock_event,retail.supplier_return,retail.supplier_credit_recovery,retail.supplier_credit_offset;","foreign key constraint")
        self.denied("TRUNCATE retail.stock_movement,retail.sale_line,retail.purchase_receipt,retail.stock_lot,retail.stock_valuation,retail.lot_allocation,retail.sale_refund,retail.inventory_count,retail.cart_lot,retail.cart_stock_event,retail.supplier_return,retail.supplier_credit_recovery,retail.supplier_credit_offset,retail.stock_transfer,retail.stock_lot_origin;","foreign key constraint")
        # Include the new promotion application FK so this assertion reaches the original immutable stock trigger.
        self.denied("TRUNCATE retail.stock_movement,retail.sale_line,retail.purchase_receipt,retail.stock_lot,retail.stock_valuation,retail.lot_allocation,retail.sale_refund,retail.inventory_count,retail.cart_lot,retail.cart_stock_event,retail.supplier_return,retail.supplier_credit_recovery,retail.supplier_credit_offset,retail.stock_transfer,retail.stock_lot_origin,retail.online_promotion_application;","IMMUTABLE_STOCK_LEDGER")
        self.denied("TRUNCATE retail.online_promotion_application;","IMMUTABLE_COMMERCIAL_LEDGER")
    def test_reconciliation_view(self):
        self.movement("RECEIVE",1000); self.movement("RESERVE",200); self.movement("CONSUME_RESERVED",100)
        self.assertEqual(self.sql(f"SELECT ledger_physical,ledger_reserved,movement_count,reconciled FROM retail.stock_reconciliation WHERE tenant_id='{self.tenant}' AND product_id='{self.product}';"),"900|100|3|t")
    def test_no_public_execute(self):
        self.denied("SET ROLE fixture_ungranted;"+self.command("RECEIVE",1),"permission denied")
    def test_runtime_execute_without_direct_dml(self):
        self.assertEqual(self.sql("SET ROLE fixture_runtime;"+self.command("RECEIVE",100)),"100|0|1")
        self.denied(f"SET ROLE fixture_runtime; UPDATE retail.stock_balance SET on_hand=999 WHERE product_id='{self.product}';","permission denied")
    def test_code_unique_per_tenant(self):
        self.sql(f"INSERT INTO retail.product_code VALUES ('{self.tenant}','{self.product}','fixture-code-1','EAN');")
        self.denied(f"INSERT INTO retail.product_code VALUES ('{self.tenant}','{self.product}','fixture-code-1','PLU');","duplicate key")
    def test_unit_cannot_change(self):
        self.denied(f"UPDATE retail.product SET base_unit='EACH' WHERE tenant_id='{self.tenant}' AND id='{self.product}';","BASE_UNIT_IMMUTABLE")
    def test_zero_and_negative_command(self):
        self.denied(self.command("RECEIVE",0),"INVALID_STOCK_COMMAND")
        self.denied(self.command("SELL",-1),"INVALID_STOCK_COMMAND")
    def test_inactive_product(self):
        self.movement("RECEIVE",100)
        self.sql(f"UPDATE retail.product SET active=false WHERE tenant_id='{self.tenant}' AND id='{self.product}';")
        self.denied(self.command("SELL",1),"PRODUCT_INACTIVE")
    def test_bigint_overflow_rolls_back(self):
        self.movement("RECEIVE",9223372036854775807)
        self.denied(self.command("RECEIVE",1),"bigint out of range")
        self.assertEqual(self.balance(),"9223372036854775807|0|1")
    def cash_fixture(self,stock=10000,price=3333,opening=10000):
        self.sale_actor,self.register=uid(),uid()
        self.sql(f"""
INSERT INTO retail.staff(tenant_id,id,role) VALUES ('{self.tenant}','{self.sale_actor}','CASHIER');
INSERT INTO retail.staff_store(tenant_id,store_id,staff_id) VALUES ('{self.tenant}','{self.store}','{self.sale_actor}');
INSERT INTO retail.register(tenant_id,store_id,id,name) VALUES ('{self.tenant}','{self.store}','{self.register}','Fixture register');
""")
        self.price(self.product,price)
        if stock: self.movement("RECEIVE",stock)
        self.open_key=uid()
        self.shift=self.sql(self.open_command(opening,self.open_key))
    def price(self,product,amount,version=1):
        self.sql(f"""
INSERT INTO retail.product_price(tenant_id,store_id,product_id,version,price_minor) VALUES ('{self.tenant}','{self.store}','{product}',{version},{amount});
INSERT INTO retail.current_price VALUES ('{self.tenant}','{self.store}','{product}',{version})
ON CONFLICT(tenant_id,store_id,product_id) DO UPDATE SET version=EXCLUDED.version;
""")
    def open_command(self,opening,key):
        return f"SELECT id FROM retail.open_cash_shift('{self.tenant}','{self.store}','{self.register}','{self.sale_actor}','{key}',{opening});"
    def line(self,qty=1250,product=None,version=1):
        return {"product_id":product or self.product,"quantity":str(qty),"price_version":str(version)}
    def checkout(self,key=None,lines=None,received=5000,actor=None):
        body=json.dumps([self.line()] if lines is None else lines)
        return f"SELECT id,total_minor,change_minor FROM retail.checkout_cash('{self.tenant}','{self.store}','{self.shift}','{actor or self.sale_actor}','{key or uid()}',$fixture${body}$fixture$::jsonb,{received});"
    def cash_count(self,table):
        return int(self.sql(f"SELECT count(*) FROM retail.{table} WHERE tenant_id='{self.tenant}' AND store_id='{self.store}' AND shift_id='{self.shift}';"))
    def manual(self,kind,amount,key=None,actor=None):
        return f"SELECT amount_minor FROM retail.record_cash_movement('{self.tenant}','{self.store}','{self.shift}','{actor or self.admin}','{key or uid()}','{kind}',{amount},'fixture cash movement');"
    def close(self,counted,key=None,actor=None):
        return f"SELECT expected_minor,counted_minor,difference_minor FROM retail.close_cash_shift('{self.tenant}','{self.store}','{self.shift}','{actor or self.sale_actor}','{key or uid()}',{counted});"
    def test_cash_open_idempotent(self):
        self.cash_fixture()
        self.assertEqual(self.sql(self.open_command(10000,self.open_key)),self.shift)
        self.denied(self.open_command(10001,self.open_key),"IDEMPOTENCY_CONFLICT")
        self.denied(self.open_command(10000,uid()),"duplicate key")
    def test_checkout_cash_price_and_change(self):
        self.cash_fixture()
        sale=self.sql(self.checkout()).split("|")
        self.assertEqual(sale[1:],["4166","834"])
        self.assertEqual(self.balance(),"8750|0|2")
        self.assertEqual(self.cash_count("sale"),1)
        self.assertEqual(self.cash_count("cash_movement"),1)
        self.assertEqual(self.sql(f"SELECT quantity,unit_price_minor,line_total_minor FROM retail.sale_line WHERE sale_id='{sale[0]}';"),"1250|3333|4166")
    def test_checkout_replay_100(self):
        self.cash_fixture(); cmd=self.checkout(key=uid())
        rows=self.sql(cmd*100).splitlines()
        self.assertEqual(len(rows),100); self.assertEqual(len(set(rows)),1)
        self.assertEqual(self.cash_count("sale"),1); self.assertEqual(self.cash_count("cash_movement"),1)
        self.assertEqual(self.balance(),"8750|0|2")
    def test_checkout_concurrent_replay(self):
        self.cash_fixture(); cmd=self.checkout(key=uid())
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            results=list(pool.map(lambda _:self.invoke(cmd),range(8)))
        self.assertTrue(all(x.returncode==0 for x in results))
        self.assertEqual(len({x.stdout for x in results}),1)
        self.assertEqual(self.cash_count("sale"),1); self.assertEqual(self.balance(),"8750|0|2")
    def test_checkout_conflict(self):
        self.cash_fixture(); key=uid(); self.sql(self.checkout(key=key))
        self.denied(self.checkout(key=key,received=6000),"IDEMPOTENCY_CONFLICT")
        self.assertEqual(self.cash_count("sale"),1)
    def test_checkout_stale_price(self):
        self.cash_fixture(); self.price(self.product,4000,2)
        self.denied(self.checkout(),"STALE_PRICE")
        self.assertEqual(self.cash_count("sale"),0); self.assertEqual(self.balance(),"10000|0|1")
    def test_checkout_invalid_line(self):
        self.cash_fixture()
        for line in [dict(self.line(),total_minor="1"),dict(self.line(),quantity=1),dict(self.line(),quantity="0")]:
            self.denied(self.checkout(lines=[line]),"INVALID_CHECKOUT_LINE")
        self.denied(self.checkout(lines=[self.line(),self.line()]),"DUPLICATE_CHECKOUT_PRODUCT")
    def test_checkout_insufficient_cash(self):
        self.cash_fixture()
        self.denied(self.checkout(received=4000),"INSUFFICIENT_CASH")
        self.assertEqual(self.cash_count("sale"),0)
    def test_checkout_wrong_shift_owner(self):
        self.cash_fixture()
        self.denied(self.checkout(actor=self.cashier),"SHIFT_FORBIDDEN")
    def another_product(self,stock=0):
        p=uid()
        self.sql(f"INSERT INTO retail.product(tenant_id,id,sku,name,base_unit) VALUES ('{self.tenant}','{p}','{p}','Fixture each','EACH');")
        self.price(p,1000)
        if stock: self.movement("RECEIVE",stock,product=p)
        return p
    def test_checkout_multiline_success(self):
        self.cash_fixture(); p=self.another_product(stock=3)
        result=self.sql(self.checkout(lines=[self.line(),self.line(2,p)],received=7000))
        self.assertEqual(result.split("|")[1:],["6166","834"])
        self.assertEqual(self.sql(f"SELECT on_hand FROM retail.stock_balance WHERE product_id='{p}';"),"1")
    def test_checkout_multiline_rollback(self):
        self.cash_fixture(); p=self.another_product(stock=0)
        self.denied(self.checkout(lines=[self.line(),self.line(1,p)],received=7000),"INSUFFICIENT_AVAILABLE_STOCK")
        self.assertEqual(self.cash_count("sale"),0); self.assertEqual(self.cash_count("cash_movement"),0)
        self.assertEqual(self.balance(),"10000|0|1")
    def test_cash_close_and_outbox(self):
        self.cash_fixture(); self.sql(self.checkout())
        self.sql(self.manual("ENTRY",2000)); self.sql(self.manual("WITHDRAWAL",1000)); self.sql(self.manual("EXPENSE",500))
        key=uid(); cmd=self.close(14000,key)
        self.assertEqual(self.sql(cmd),"14666|14000|-666"); self.assertEqual(self.sql(cmd),"14666|14000|-666")
        self.assertEqual(self.sql(f"SELECT count(*),min(payload->>'expected_minor') FROM retail.outbox WHERE aggregate_id='{self.shift}';"),"1|14666")
        self.denied(self.close(14001,key),"SHIFT_ALREADY_CLOSED")
        self.denied(self.checkout(),"SHIFT_CLOSED")
    def test_cash_manual_idempotent_and_role(self):
        self.cash_fixture(); key=uid(); cmd=self.manual("ENTRY",500,key)
        self.assertEqual(self.sql(cmd),"500"); self.assertEqual(self.sql(cmd),"500")
        self.assertEqual(self.cash_count("cash_movement"),1)
        self.denied(self.manual("ENTRY",501,key),"IDEMPOTENCY_CONFLICT")
        self.denied(self.manual("EXPENSE",10,actor=self.sale_actor),"CASH_ADMIN_REQUIRED")
    def test_checkout_replay_after_close(self):
        self.cash_fixture(); cmd=self.checkout(key=uid()); original=self.sql(cmd)
        self.sql(self.close(14166)); self.assertEqual(self.sql(cmd),original)
        self.assertEqual(self.cash_count("sale"),1)
    def test_close_races_checkout(self):
        self.cash_fixture()
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            sale,close=list(pool.map(self.invoke,[self.checkout(),self.close(10000)]))
        self.assertEqual(close.returncode,0)
        self.assertTrue(sale.returncode==0 or "SHIFT_CLOSED" in sale.stderr)
        self.assertEqual(close.stdout.strip(),"14166|10000|-4166" if sale.returncode==0 else "10000|10000|0")
    def test_sale_and_cash_immutable(self):
        self.cash_fixture(); sale=self.sql(self.checkout()).split("|")[0]; self.sql(self.close(14166))
        self.denied(f"UPDATE retail.sale SET total_minor=1 WHERE id='{sale}';","IMMUTABLE_COMMERCIAL_LEDGER")
        self.denied(f"DELETE FROM retail.cash_movement WHERE shift_id='{self.shift}';","IMMUTABLE_COMMERCIAL_LEDGER")
        self.denied(f"UPDATE retail.cash_shift SET expected_minor=0 WHERE id='{self.shift}';","IMMUTABLE_CASH_SHIFT")
    def test_checkout_runtime_grant_does_not_allow_direct_stock(self):
        self.cash_fixture()
        self.assertEqual(self.sql("SET ROLE fixture_cash_runtime;"+self.checkout()).split("|")[1:],["4166","834"])
        self.denied("SET ROLE fixture_cash_runtime;"+self.command("SELL",1),"permission denied")
        self.denied("SET ROLE fixture_cash_runtime; UPDATE retail.sale SET total_minor=0;","permission denied")
    def test_checkout_not_public(self):
        self.cash_fixture()
        self.denied("SET ROLE fixture_ungranted;"+self.checkout(),"permission denied")
if __name__=="__main__": unittest.main(verbosity=2)
