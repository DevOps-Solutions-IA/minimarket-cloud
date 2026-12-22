"""Disposable PostgreSQL restore and TLS acceptance; no production endpoints or credentials."""
import hashlib, io, os, re, secrets, subprocess, sys, tempfile, time, uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "tools" / "recovery"))
from backup_bundle import seal, recover
from lab_keys import setup, close

SCHEMAS="'retail','retail_migration'"

def call(args, **kw):
    return subprocess.run(args, check=True, capture_output=True, timeout=kw.pop("timeout",120), **kw)

def sql(container, query):
    return call(["docker","exec","-i",container,"psql","-X","-qAt","-v","ON_ERROR_STOP=1","-U","postgres","-d","minimarket_api"],input=query.encode()).stdout

def fingerprint(container):
    tables=sql(container,f"SELECT schemaname||'.'||tablename FROM pg_tables WHERE schemaname IN ({SCHEMAS}) ORDER BY 1;").decode().splitlines()
    out={}
    for table in tables:
        assert re.fullmatch(r"[a-z_]+[.][a-z_]+",table)
        data=sql(container,f"SET timezone='UTC'; SELECT to_jsonb(t)::text FROM {table} t ORDER BY to_jsonb(t)::text COLLATE \"C\";")
        out[table]={"rows":len(data.splitlines()),"sha256":hashlib.sha256(data).hexdigest()}
    # Compare routine and relation ownership/ACLs as well as sequence values.
    for name,query in {
        "routines": "SELECT n.nspname||'.'||p.proname||'('||pg_get_function_identity_arguments(p.oid)||')|'||r.rolname||'|'||p.prosecdef::text||'|'||md5(pg_get_functiondef(p.oid))||'|'||coalesce((SELECT string_agg(x::text,',' ORDER BY x::text) FROM unnest(coalesce(p.proacl,acldefault('f',p.proowner))) x),'') FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace JOIN pg_roles r ON r.oid=p.proowner WHERE n.nspname='retail' ORDER BY 1;",
        "relations": "SELECT n.nspname||'.'||c.relname||'|'||c.relkind::text||'|'||r.rolname||'|'||coalesce((SELECT string_agg(x::text,',' ORDER BY x::text) FROM unnest(coalesce(c.relacl,acldefault(CASE WHEN c.relkind='S' THEN 's'::\"char\" ELSE 'r'::\"char\" END,c.relowner))) x),'') FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace JOIN pg_roles r ON r.oid=c.relowner WHERE n.nspname IN ('retail','retail_migration') AND c.relkind IN ('r','v','S') ORDER BY 1;",
        "constraints": "SELECT n.nspname||'.'||c.relname||'|'||x.conname||'|'||pg_get_constraintdef(x.oid) FROM pg_constraint x JOIN pg_class c ON c.oid=x.conrelid JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname IN ('retail','retail_migration') ORDER BY 1;",
        "indexes": "SELECT n.nspname||'.'||c.relname||'|'||pg_get_indexdef(i.indexrelid) FROM pg_index i JOIN pg_class c ON c.oid=i.indrelid JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname IN ('retail','retail_migration') ORDER BY 1;",
        "triggers": "SELECT n.nspname||'.'||c.relname||'|'||t.tgname||'|'||pg_get_triggerdef(t.oid) FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='retail' AND NOT t.tgisinternal ORDER BY 1;",
        "sequences": "SELECT schemaname||'.'||sequencename||'|'||coalesce(last_value::text,'NULL') FROM pg_sequences WHERE schemaname='retail' ORDER BY 1;",
    }.items():
        try:
            data=sql(container,query)
            if name=="constraints":
                # pg_dump flattens these three nested AND expressions on restore.
                # Normalize only the exact known equivalent expression; other DDL remains exact.
                for key,expr in (
                    ("retail.credential|credential_password_hash_check", "length(password_hash)"),
                    ("retail.product_code|product_code_code_check", "length(btrim(code))"),
                    ("retail.product|product_sku_check", "length(btrim(sku))"),
                ):
                    for line in data.decode().splitlines():
                        if not line.startswith(key+"|"):continue
                        tails={
                            "length(password_hash)": ("40","512","(password_hash ~~ '$argon2id$%'::text)"),
                            "length(btrim(code))": ("1","100","(code = btrim(code))"),
                            "length(btrim(sku))": ("1","100","(sku = btrim(sku))"),
                        }
                        lo,hi,last=tails[expr]
                        nested=key+f"|CHECK (((({expr} >= {lo}) AND ({expr} <= {hi})) AND {last}))"
                        flat=key+f"|CHECK ((({expr} >= {lo}) AND ({expr} <= {hi}) AND {last}))"
                        if line==nested:data=data.replace((nested+"\n").encode(),(flat+"\n").encode())
            out[name]={"sha256":hashlib.sha256(data).hexdigest()}
        except subprocess.CalledProcessError as e:
            raise RuntimeError("Fingerprint "+name+" failed: "+e.stderr.decode(errors="replace")[:400]) from None
    return out

def verify_recovery(source,image):
    started=time.monotonic()
    before=fingerprint(source)
    backup=call(["docker","exec",source,"pg_dump","--format=custom","--no-password","-U","postgres","-d","minimarket_api"]).stdout
    assert backup.startswith(b"PGDMP") and len(backup)>1000
    print("PASS logical backup SHA256",hashlib.sha256(backup).hexdigest(),flush=True)
    # Separate disposable signing and recovery keyrings; no operational key is generated.
    with tempfile.TemporaryDirectory(prefix="mm-b19-restore-") as folder:
        p = Path(folder)
        sender, receiver, signer, recipient = setup(p)
        try:
            sealed_started = time.monotonic()
            bundle = seal(io.BytesIO(backup), p, sender, signer, recipient, "minimarket-lab")
            cipher_sha = hashlib.sha256((bundle / "dump.gpg").read_bytes()).hexdigest()
            manifest_sha = hashlib.sha256((bundle / "manifest.json").read_bytes()).hexdigest()
            sig_sha = hashlib.sha256((bundle / "manifest.sig").read_bytes()).hexdigest()
            del backup
            recovered_path = p / "recovered.dump"
            manifest = recover(bundle, recovered_path, receiver, signer, recipient, "minimarket-lab")
            backup = recovered_path.read_bytes()
            assert hashlib.sha256(backup).hexdigest() == manifest["plaintext"]["sha256"]
            print("PASS B19 authenticated encrypted dump recovered with separate lab keys",
                  "ciphertext_sha256="+cipher_sha, "manifest_sha256="+manifest_sha,
                  "signature_sha256="+sig_sha, "bytes="+str(len(backup)),
                  "elapsed_seconds="+str(round(time.monotonic()-sealed_started,2)), flush=True)
        finally:
            close(sender, receiver)
    # The actual restore below uses only authenticated, successfully decrypted dump bytes.
    dest="minimarket-restore-"+uuid.uuid4().hex[:12]
    admin_pass=secrets.token_hex(24); runtime_pass=secrets.token_hex(24); verifier_pass=secrets.token_hex(24)
    call(["docker","run","--rm","-d","--name",dest,"--label","project=minimarket-cloud","--network","none","--memory","768m","--cpus","2","--pids-limit","128","-e","POSTGRES_PASSWORD="+admin_pass,"-e","POSTGRES_DB=minimarket_api",image])
    try:
        for _ in range(60):
            ready=subprocess.run(["docker","exec",dest,"pg_isready","-h","127.0.0.1","-U","postgres","-d","minimarket_api"],capture_output=True,timeout=5)
            if ready.returncode==0:break
            time.sleep(.5)
        else:raise RuntimeError("restored PostgreSQL not ready")
        sql(dest,"CREATE ROLE retail_schema_owner NOLOGIN NOSUPERUSER NOCREATEROLE NOBYPASSRLS; ALTER DATABASE minimarket_api OWNER TO retail_schema_owner; CREATE ROLE retail_api_runtime NOLOGIN NOSUPERUSER NOCREATEROLE NOBYPASSRLS; CREATE ROLE retail_payment_verifier NOLOGIN NOSUPERUSER NOCREATEROLE NOBYPASSRLS; CREATE ROLE retail_document_worker NOLOGIN NOSUPERUSER NOCREATEROLE NOBYPASSRLS; CREATE ROLE retail_document_login NOLOGIN NOSUPERUSER NOCREATEROLE NOBYPASSRLS; GRANT retail_document_worker TO retail_document_login; CREATE ROLE retail_api_login LOGIN NOSUPERUSER NOCREATEROLE NOBYPASSRLS PASSWORD '"+runtime_pass+"'; GRANT retail_api_runtime TO retail_api_login; CREATE ROLE retail_verifier_login LOGIN NOSUPERUSER NOCREATEROLE NOBYPASSRLS PASSWORD '"+verifier_pass+"'; GRANT retail_payment_verifier TO retail_verifier_login;")
        call(["docker","exec","-i",dest,"pg_restore","--exit-on-error","--single-transaction","-U","postgres","-d","minimarket_api"],input=backup)
        restored=fingerprint(dest)
        if before!=restored:
            differences=[name for name in sorted(set(before)|set(restored)) if before.get(name)!=restored.get(name)]
            if "constraints" in differences:
                q="SELECT n.nspname||'.'||c.relname||'|'||x.conname||'|'||pg_get_constraintdef(x.oid) FROM pg_constraint x JOIN pg_class c ON c.oid=x.conrelid JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname IN ('retail','retail_migration') ORDER BY 1;"
                left=set(sql(source,q).decode().splitlines());right=set(sql(dest,q).decode().splitlines())
                print("CONSTRAINT_SOURCE_ONLY",sorted(left-right),flush=True)
                print("CONSTRAINT_RESTORE_ONLY",sorted(right-left),flush=True)
            raise AssertionError("Restored fingerprints differ: "+",".join(differences))
        print("PASS restore into independent network-none instance:",len([k for k in before if "." in k]),"table fingerprints plus ACL/sequence fingerprints",flush=True)
        print("PASS restore manifest SHA256",hashlib.sha256(__import__("json").dumps(restored,sort_keys=True).encode()).hexdigest(),flush=True)
        # Generate ephemeral CA/certificate inside the private local temporary directory.
        with tempfile.TemporaryDirectory(prefix="minimarket-tls-") as folder:
            p=Path(folder);os.chmod(p,0o700)
            def openssl(*args):
                call(["openssl",*args],cwd=p)
            openssl("req","-x509","-newkey","rsa:2048","-nodes","-days","2","-subj","/CN=Minimarket laboratory CA","-keyout","ca.key","-out","ca.pem")
            openssl("req","-newkey","rsa:2048","-nodes","-subj","/CN=127.0.0.1","-keyout","server.key","-out","server.csr")
            (p/"ext.cnf").write_text("subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\n")
            openssl("x509","-req","-in","server.csr","-CA","ca.pem","-CAkey","ca.key","-CAcreateserial","-days","2","-extfile","ext.cnf","-out","server.pem")
            openssl("req","-x509","-newkey","rsa:2048","-nodes","-days","2","-subj","/CN=Unrelated lab CA","-keyout","wrong.key","-out","wrong.pem")
            for name in ("ca.pem","server.pem","server.key","wrong.pem"):
                call(["docker","cp",str(p/name),dest+":/tmp/minimarket-"+name])
            call(["docker","exec","-u","0",dest,"chown","postgres:postgres","/tmp/minimarket-server.key"])
            call(["docker","exec","-u","0",dest,"chmod","0600","/tmp/minimarket-server.key"])
            call(["docker","exec","-u","0",dest,"chmod","0644","/tmp/minimarket-server.pem","/tmp/minimarket-ca.pem","/tmp/minimarket-wrong.pem"])
            for statement in ("ALTER SYSTEM SET ssl='on';","ALTER SYSTEM SET ssl_cert_file='/tmp/minimarket-server.pem';","ALTER SYSTEM SET ssl_key_file='/tmp/minimarket-server.key';","ALTER SYSTEM SET ssl_min_protocol_version='TLSv1.3';"):
                sql(dest,statement)
            # Restrict TCP in this disposable restore instance; local owner maintenance remains available.
            hba=b"local all postgres trust\nlocal all all reject\nhostssl minimarket_api all 127.0.0.1/32 scram-sha-256\nhostnossl all all 127.0.0.1/32 reject\nhost all all 0.0.0.0/0 reject\nhost all all ::/0 reject\n"
            call(["docker","exec","-i","-u","postgres",dest,"sh","-c",'cat > "$PGDATA/pg_hba.conf"'],input=hba)
            sql(dest,"SELECT pg_reload_conf();")
            def remote(query, user="retail_api_login", password=runtime_pass, mode="verify-full", root="/tmp/minimarket-ca.pem", host="127.0.0.1", binding="require"):
                return subprocess.run(["docker","exec","-e","PGPASSWORD="+password,"-e","PGSSLMODE="+mode,"-e","PGSSLROOTCERT="+root,"-e","PGCHANNELBINDING="+binding,dest,"psql","-X","-qAt","-v","ON_ERROR_STOP=1","-h",host,"-U",user,"-d","minimarket_api","-c",query],capture_output=True,timeout=10)
            for _ in range(20):
                r=remote("SELECT ssl,version FROM pg_stat_ssl WHERE pid=pg_backend_pid();")
                if r.returncode==0:break
                time.sleep(.25)
            else:raise RuntimeError("TLS connection not ready: "+r.stderr.decode(errors="replace")[:300])
            assert r.stdout.strip()==b"t|TLSv1.3"
            print("PASS TLS 1.3 verify-full with SCRAM channel binding",flush=True)
            for label,result in (
                ("plaintext",remote("SELECT 1",mode="disable",binding="disable")),
                ("untrusted CA",remote("SELECT 1",root="/tmp/minimarket-wrong.pem")),
                ("hostname mismatch",remote("SELECT 1",host="localhost")),
                ("wrong password",remote("SELECT 1",password=secrets.token_hex(24))),
                ("POS direct ledger read",remote("SELECT * FROM retail.sale")),
                ("verifier direct ledger read",remote("SELECT * FROM retail.sale",user="retail_verifier_login",password=verifier_pass)),
            ):
                assert result.returncode!=0,label+" unexpectedly succeeded"
                print("PASS rejected",label,flush=True)
            assert remote("SELECT has_function_privilege(current_user,'retail.record_partial_refund(uuid,uuid,uuid,uuid,uuid,bigint,text,text,timestamptz)','EXECUTE');").stdout.strip()==b"f"
            assert remote("SELECT has_function_privilege(current_user,'retail.record_partial_refund(uuid,uuid,uuid,uuid,uuid,bigint,text,text,timestamptz)','EXECUTE');",user="retail_verifier_login",password=verifier_pass).stdout.strip()==b"t"
            print("PASS separate verifier privilege after restoration",flush=True)
        print("PASS laboratory backup/restore/TLS elapsed seconds",round(time.monotonic()-started,2),flush=True)
    finally:
        subprocess.run(["docker","rm","-f",dest],capture_output=True,timeout=30)
