#!/usr/bin/env python3
"""Isolated API integration: ephemeral loopback PostgreSQL, random credentials, real HTTP.
No production database or services are used. No secrets printed or committed.
"""
import argparse, json, os, secrets, subprocess, sys, time, uuid
from pathlib import Path
from recovery_lab import verify_recovery
from container_lab import verify_container
ROOT=Path(__file__).resolve().parents[3]
IMAGE="postgres@sha256:57c72fd2a128e416c7fcc499958864df5301e940bca0a56f58fddf30ffc07777"
def uid(): return str(uuid.uuid4())
def run(args,**kw): return subprocess.run(args,cwd=ROOT,check=True,text=True,timeout=kw.pop("timeout",180),**kw)
def main():
    p=argparse.ArgumentParser();p.add_argument("--introspect",action="store_true");p.add_argument("--recovery",action="store_true");p.add_argument("--container-image");p.add_argument("--benchmark-output");p.add_argument("--benchmark-stable",type=int,default=15);p.add_argument("--benchmark-burst",type=int,default=5);a=p.parse_args()
    if a.benchmark_output and (not 1<=a.benchmark_stable<=1800 or not 1<=a.benchmark_burst<=60 or a.recovery or a.introspect or a.container_image):p.error("benchmark requires isolated bounded profile and no other mode")
    container="minimarket-api-"+uuid.uuid4().hex[:12]
    password=secrets.token_hex(24); runtime_password=secrets.token_hex(24); verifier_password=secrets.token_hex(24); delivery_password=secrets.token_hex(24)
    env=dict(os.environ);env["MFA_ENCRYPTION_KEY"]=secrets.token_hex(32)
    ids={k:uid() for k in ("tenant","store","admin","cashier","register","product","other_tenant","other_store","other_product","other_admin")}
    env["FIXTURE_IDS"]=json.dumps(ids);env["FIXTURE_PASSWORD"]=secrets.token_urlsafe(24);env["FIXTURE_MFA_SECRET"]=secrets.token_hex(20)
    t,s,ad,ca,re,pr,ot,ost,op,oa=(ids[k] for k in ("tenant","store","admin","cashier","register","product","other_tenant","other_store","other_product","other_admin"))
    # Ephemeral host port bound to loopback only. Network access is limited by local Docker policy.
    run(["docker","run","--rm","-d","--name",container,"--label","project=minimarket-cloud","--memory","768m","--cpus","2","--pids-limit","128","-p","127.0.0.1::5432","-e","POSTGRES_PASSWORD="+password,"-e","POSTGRES_DB=minimarket_api",IMAGE],capture_output=True)
    def sql(text,ok=True):
        r=subprocess.run(["docker","exec","-i",container,"psql","-X","-qAt","-v","ON_ERROR_STOP=1","-U","postgres","-d","minimarket_api"],input=text,text=True,capture_output=True,timeout=40)
        if ok and r.returncode: raise RuntimeError("laboratory SQL failed: "+r.stderr[:1000])
        if not ok: return r
        return r.stdout.strip()
    def migrate(through=None):
        cmd=[sys.executable,"database/migrate.py","--emit"]
        if through:cmd+=["--through",through]
        return sql("SET ROLE retail_schema_owner;\n"+run(cmd,capture_output=True).stdout)
    try:
        for _ in range(60):
            r=subprocess.run(["docker","exec",container,"pg_isready","-h","127.0.0.1","-U","postgres","-d","minimarket_api"],capture_output=True,timeout=5)
            if r.returncode==0: break
            time.sleep(.5)
        else:raise RuntimeError("PostgreSQL not ready")
        port=run(["docker","port",container,"5432/tcp"],capture_output=True).stdout.strip().rsplit(":",1)[1]
        env["FIXTURE_OWNER_URL"]=f"postgresql://postgres:{password}@127.0.0.1:{port}/minimarket_api?schema=retail"
        env["DATABASE_URL"]=f"postgresql://retail_api_login:{runtime_password}@127.0.0.1:{port}/minimarket_api?schema=retail&connection_limit=5"
        env["FIXTURE_VERIFIER_URL"]=f"postgresql://retail_verifier_login:{verifier_password}@127.0.0.1:{port}/minimarket_api?schema=retail"
        env["FIXTURE_DELIVERY_URL"]=f"postgresql://retail_document_login:{delivery_password}@127.0.0.1:{port}/minimarket_api?schema=retail"
        print("PostgreSQL",sql("SHOW server_version;"),flush=True)
        sql("CREATE ROLE retail_schema_owner NOLOGIN NOSUPERUSER NOCREATEROLE NOBYPASSRLS; ALTER DATABASE minimarket_api OWNER TO retail_schema_owner; CREATE ROLE retail_api_runtime NOLOGIN NOSUPERUSER NOCREATEROLE NOBYPASSRLS; CREATE ROLE retail_api_login LOGIN NOSUPERUSER NOCREATEROLE NOBYPASSRLS PASSWORD '"+runtime_password+"'; GRANT retail_api_runtime TO retail_api_login;")
        sql("CREATE ROLE retail_payment_verifier NOLOGIN NOSUPERUSER NOCREATEROLE NOBYPASSRLS; CREATE ROLE retail_verifier_login LOGIN NOSUPERUSER NOCREATEROLE NOBYPASSRLS PASSWORD '"+verifier_password+"'; GRANT retail_payment_verifier TO retail_verifier_login;")
        sql("CREATE ROLE retail_document_worker NOLOGIN NOSUPERUSER NOCREATEROLE NOBYPASSRLS; CREATE ROLE retail_document_login LOGIN NOSUPERUSER NOCREATEROLE NOBYPASSRLS PASSWORD '"+delivery_password+"'; GRANT retail_document_worker TO retail_document_login;")
        migrate("0002_cash_checkout.sql")
        sql(f"""
INSERT INTO retail.tenant VALUES ('{t}','Synthetic tenant'),('{ot}','Other tenant');
INSERT INTO retail.store VALUES ('{t}','{s}','Fixture store'),('{ot}','{ost}','Other store');
INSERT INTO retail.staff(tenant_id,id,role) VALUES ('{t}','{ad}','ADMIN'),('{t}','{ca}','CASHIER'),('{ot}','{oa}','ADMIN');
INSERT INTO retail.staff_store(tenant_id,store_id,staff_id) VALUES ('{t}','{s}','{ad}'),('{t}','{s}','{ca}'),('{ot}','{ost}','{oa}');
INSERT INTO retail.register(tenant_id,store_id,id,name) VALUES ('{t}','{s}','{re}','Fixture register');
INSERT INTO retail.product(tenant_id,id,sku,name,base_unit) VALUES ('{t}','{pr}','SKU-A','Synthetic weighted product','GRAM'),('{ot}','{op}','SKU-B','Other private product','EACH');
INSERT INTO retail.product_price(tenant_id,store_id,product_id,version,price_minor) VALUES ('{t}','{s}','{pr}',1,3333),('{ot}','{ost}','{op}',1,999);
INSERT INTO retail.current_price VALUES ('{t}','{s}','{pr}',1),('{ot}','{ost}','{op}',1);
SELECT retail.apply_stock_movement('{t}','{s}','{pr}','{uid()}','{ad}','RECEIVE',10000,'fixture stock');
""")
        shift=sql(f"SELECT id FROM retail.open_cash_shift('{t}','{s}','{re}','{ca}','{uid()}',10000);")
        lines=json.dumps([{"product_id":pr,"quantity":"1000","price_version":"1"}])
        sale=sql(f"SELECT id FROM retail.checkout_cash('{t}','{s}','{shift}','{ca}','{uid()}','{lines}'::jsonb,3333);")
        sql(f"SELECT retail.close_cash_shift('{t}','{s}','{shift}','{ca}','{uid()}',13333);")
        old=sql(f"SELECT s.id,s.total_minor,b.on_hand,c.difference_minor FROM retail.sale s JOIN retail.stock_balance b USING(tenant_id,store_id) JOIN retail.cash_shift c ON c.tenant_id=s.tenant_id AND c.store_id=s.store_id AND c.id=s.shift_id WHERE s.id='{sale}';")
        assert old==sale+"|3333|9000|0",old
        migrate();migrate()
        assert sql("SELECT count(*) FROM retail_migration.applied;")=="31"
        assert sql(f"SELECT s.id,s.total_minor,b.on_hand,c.difference_minor FROM retail.sale s JOIN retail.stock_balance b USING(tenant_id,store_id) JOIN retail.cash_shift c ON c.tenant_id=s.tenant_id AND c.store_id=s.store_id AND c.id=s.shift_id WHERE s.id='{sale}';")==old
        # Reject checksum drift without modifying the actual migration history.
        original=sql("SELECT sha256 FROM retail_migration.applied WHERE name='0001_stock_core.sql';")
        sql("UPDATE retail_migration.applied SET sha256=repeat('0',64) WHERE name='0001_stock_core.sql';")
        emitted=run([sys.executable,"database/migrate.py","--emit"],capture_output=True).stdout
        bad=sql("SET ROLE retail_schema_owner;\n"+emitted,ok=False)
        assert bad.returncode!=0 and "MIGRATION_CHECKSUM_MISMATCH" in bad.stderr
        sql("UPDATE retail_migration.applied SET sha256='"+original+"' WHERE name='0001_stock_core.sql';")
        sql("INSERT INTO retail_migration.applied(name,sha256) VALUES ('9999_unknown.sql',repeat('0',64));")
        bad=sql("SET ROLE retail_schema_owner;\n"+emitted,ok=False)
        assert bad.returncode!=0 and "MIGRATION_HISTORY_DIVERGED" in bad.stderr
        sql("DELETE FROM retail_migration.applied WHERE name='9999_unknown.sql';")
        migrate()
        print("PASS migration drift and unknown history rejected",flush=True)
        sql("SET ROLE retail_schema_owner;\n"+(ROOT/"database/api_grants.sql").read_text())
        sql("SET ROLE retail_schema_owner;\n"+(ROOT/"database/payment_verifier_grants.sql").read_text())
        sql("SET ROLE retail_schema_owner;\n"+(ROOT/"database/document_worker_grants.sql").read_text())
        sql(f"INSERT INTO retail.document_worker_scope VALUES ('retail_document_login','{t}','{s}');")
        assert sql("SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace JOIN pg_roles r ON r.oid=p.proowner WHERE n.nspname='retail' AND p.prosecdef AND (r.rolsuper OR r.rolcanlogin);")=="0"
        print("PASS additive upgrade preserves historical sale, stock, close; migration replay; non-login function owner",flush=True)
        if a.introspect:
            e=dict(env);e["DATABASE_URL"]=env["FIXTURE_OWNER_URL"]
            run(["pnpm","exec","prisma","db","pull","--force","--schema","prisma/schema.prisma"],env=e)
            # Prisma 6.19.3 introspects current_price as optional 1:1 because its
            # three-column PK implies uniqueness of the four-column FK. But its
            # client generator rejects 1:1 without an exact four-column unique
            # declaration (P1012). Preserve prior valid conservative client
            # cardinality; PostgreSQL PK/FK guarantees remain authoritative.
            schema=ROOT/"prisma/schema.prisma"
            text=schema.read_text()
            optional="  current_price current_price?\n"
            many="  current_price current_price[]\n"
            assert text.count(optional)+text.count(many)==1,"Unexpected current_price introspection shape"
            if optional in text:text=text.replace(optional,many)
            header="// SQL migrations are authoritative; never use db push or Prisma migrate.\n"
            if not text.startswith(header):text=header+text
            schema.write_text(text)
            run(["pnpm","exec","prisma","validate","--schema","prisma/schema.prisma"],env=e)
            print("PASS Prisma schema introspected and client-compatible from actual PostgreSQL; run normal lab next",flush=True);return
        run(["pnpm","prisma:generate"],env=env)
        run(["pnpm","build:api"],env=env)
        fixture_code="""
import {hashPassword,encryptMfa,readMfaKey} from './dist/api/credentials.js';
const ids=JSON.parse(process.env.FIXTURE_IDS);
const password=await hashPassword(process.env.FIXTURE_PASSWORD);
const cipher=encryptMfa(Buffer.from(process.env.FIXTURE_MFA_SECRET,'hex'),readMfaKey(process.env.MFA_ENCRYPTION_KEY),ids.tenant+':'+ids.admin);
console.log(JSON.stringify({password,cipher}));
"""
        cred=json.loads(run(["node","--input-type=module","-e",fixture_code],env=env,capture_output=True).stdout)
        ph=cred["password"];ci=cred["cipher"]
        assert "'" not in ph and "'" not in ci
        sql(f"INSERT INTO retail.credential(tenant_id,staff_id,username,password_hash,mfa_ciphertext) VALUES ('{t}','{ca}','fixture-cashier','{ph}',NULL),('{t}','{ad}','fixture-admin','{ph}','{ci}'),('{ot}','{oa}','fixture-other','{ph}',NULL);")
        if a.benchmark_output:
            output=Path(a.benchmark_output).expanduser().resolve()
            if output.exists():raise RuntimeError("benchmark output already exists")
            env.update(BENCHMARK_OUTPUT=str(output),BENCHMARK_STABLE=str(a.benchmark_stable),BENCHMARK_BURST=str(a.benchmark_burst))
            run(["node","tools/performance/run-benchmark.mjs"],env=env,timeout=a.benchmark_stable+a.benchmark_burst+240)
            return
        if a.container_image:verify_container(container,a.container_image,env)
        run(["node","--test","apps/api/tests/http.test.mjs"],env=env,timeout=180)
        if a.recovery:verify_recovery(container,IMAGE)
    finally:
        subprocess.run(["docker","rm","-f",container],capture_output=True,timeout=30)
if __name__=="__main__": main()
