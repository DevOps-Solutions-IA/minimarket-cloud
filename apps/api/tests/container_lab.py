"""Actual image smoke test on an ephemeral internal network; no published API ports."""
import json, os, subprocess, tempfile, time, uuid
from pathlib import Path
from urllib.parse import urlsplit, urlunsplit

def call(*args, timeout=60, stdin=None):
    r=subprocess.run(args,capture_output=True,text=True,timeout=timeout,input=stdin)
    if r.returncode:
        raise RuntimeError("Container lab command failed: "+args[1]+": "+r.stderr[:240])
    return r.stdout.strip()

def verify_container(source,image,env):
    suffix=uuid.uuid4().hex[:12]
    net="minimarket-runtime-net-"+suffix
    api="minimarket-runtime-api-"+suffix
    created=False;connected=False;started=False
    with tempfile.TemporaryDirectory(prefix="minimarket-runtime-") as folder:
        path=Path(folder)/"runtime.env"
        old=urlsplit(env["DATABASE_URL"])
        url=urlunsplit((old.scheme,old.netloc.rsplit("@",1)[0]+"@db:5432",old.path,old.query+"&connect_timeout=3&socket_timeout=3&pool_timeout=2",old.fragment))
        fd=os.open(path,os.O_CREAT|os.O_EXCL|os.O_WRONLY,0o600)
        with os.fdopen(fd,"w") as f:
            f.write("DATABASE_URL="+url+"\nMFA_ENCRYPTION_KEY="+env["MFA_ENCRYPTION_KEY"]+"\n")
        try:
            call("docker","network","create","--internal","--label","project=minimarket-cloud",net)
            created=True
            call("docker","network","connect","--alias","db",net,source)
            connected=True
            call("docker","run","-d","--name",api,"--label","project=minimarket-cloud","--network",net,"--read-only","--tmpfs","/tmp:rw,noexec,nosuid,nodev,size=64m","--cap-drop","ALL","--security-opt","no-new-privileges","--memory","512m","--cpus","1","--pids-limit","128","--env-file",str(path),image)
            started=True
            def request(route,method="GET",body=None,token=None):
                code="""const q=JSON.parse(require('fs').readFileSync(0,'utf8'));const headers={'x-request-id':'synthetic-untrusted-marker'};if(q.token)headers.authorization='Bearer '+q.token;if(q.body!==null)headers['content-type']='application/json';fetch('http://127.0.0.1:3302'+q.route,{method:q.method,headers,...(q.body!==null?{body:JSON.stringify(q.body)}:{}),signal:AbortSignal.timeout(6000)}).then(async r=>console.log(JSON.stringify({status:r.status,body:await r.json(),id:r.headers.get('x-request-id')}))).catch(()=>{process.exitCode=1})"""
                payload=json.dumps({"route":route,"method":method,"body":body,"token":token})
                return json.loads(call("docker","exec","-i",api,"node","-e",code,stdin=payload,timeout=10))
            for _ in range(30):
                try:
                    ready=request("/v1/ready")
                    if ready["status"]==200:break
                except (RuntimeError,subprocess.TimeoutExpired):pass
                time.sleep(.5)
            else:raise RuntimeError("Container readiness not established")
            assert ready["body"]=={"status":"ready"} and ready["id"]!="synthetic-untrusted-marker"
            assert request("/v1/health")["status"]==200
            assert request("/v1/catalog")["status"]==401
            print("PASS actual container startup, PostgreSQL readiness and unauthenticated denial",flush=True)
            ids=json.loads(env["FIXTURE_IDS"])
            fixture={"tenantId":ids["tenant"],"storeId":ids["store"],"username":"fixture-cashier","password":env["FIXTURE_PASSWORD"]}
            denied=request("/v1/auth/login","POST",{**fixture,"password":"wrong-laboratory-password"})
            assert denied["status"]==401 and denied["body"]["code"]=="AUTH_DENIED"
            login=request("/v1/auth/login","POST",fixture)
            assert login["status"]==200 and login["body"]["tokenType"]=="Bearer"
            token=login["body"]["accessToken"];assert isinstance(token,str) and len(token)==43
            who=request("/v1/auth/me",token=token)
            assert who["status"]==200 and who["body"]=={"tenant_id":ids["tenant"],"store_id":ids["store"],"staff_id":ids["cashier"],"role":"CASHIER"}
            catalog=request("/v1/catalog?limit=1",token=token)
            assert catalog["status"]==200 and len(catalog["body"])==1
            item=catalog["body"][0]
            assert item["id"]==ids["product"] and item["price_minor"]=="3333" and item["available"]=="9000" and "cost_minor" not in item
            invalid=request("/v1/catalog?tenantId="+ids["other_tenant"],token=token)
            assert invalid["status"]==400 and invalid["body"]["code"]=="INVALID_INPUT"
            logout=request("/v1/auth/logout","POST",token=token)
            assert logout["status"]==200 and logout["body"]=={"revoked":True} and request("/v1/catalog",token=token)["status"]==401
            print("PASS exact OCI authenticated cashier, scoped real catalog, wrong-password, cross-tenant rejection and logout",flush=True)
            hc=json.loads(call("docker","inspect",api,"--format","{{json .HostConfig}}"))
            assert hc["ReadonlyRootfs"] and not hc["Privileged"] and "ALL" in hc["CapDrop"] and "no-new-privileges" in hc["SecurityOpt"]
            assert not hc["PortBindings"]
            assert call("docker","exec",api,"node","-e","console.log(process.getuid()+\":\"+process.getgid())")=="1000:1000"
            print("PASS non-root, read-only root, no capabilities, no published ports",flush=True)
            runtime=json.loads(call("docker","exec",api,"node","-e","const fs=require('fs');console.log(JSON.stringify({node:process.version,uid:process.getuid(),gid:process.getgid(),forbidden:['/bin/sh','/usr/bin/apt','/usr/bin/dpkg','/usr/bin/gcc','/usr/local/bin/npm','/nodejs/bin/npm'].filter(x=>fs.existsSync(x)),ca:fs.existsSync('/etc/ssl/certs/ca-certificates.crt')}))"))
            assert runtime["node"].startswith("v22.") and runtime["uid"]==1000 and runtime["gid"]==1000 and not runtime["forbidden"] and runtime["ca"]
            print("PASS minimal runtime Node, CA, no shell/package manager/compiler executables",flush=True)
            # Stop connectivity only for this disposable API, never the host or commercial DB.
            call("docker","network","disconnect",net,api)
            assert request("/v1/health")["status"]==200
            before=time.monotonic()
            down=request("/v1/ready")
            assert time.monotonic()-before<5
            assert down["status"]==503 and down["body"]=={"code":"DATABASE_UNAVAILABLE"}
            print("PASS database disconnection distinguishes liveness and readiness",flush=True)
            call("docker","network","connect",net,api)
            for _ in range(30):
                if request("/v1/ready")["status"]==200:break
                time.sleep(.5)
            else:raise RuntimeError("Readiness did not recover")
            print("PASS readiness recovery after reconnect",flush=True)
            logs=call("docker","logs",api)
            assert env["MFA_ENCRYPTION_KEY"] not in logs and old.password not in logs and "synthetic-untrusted-marker" not in logs and env["FIXTURE_PASSWORD"] not in logs and token not in logs
            entries=[json.loads(line) for line in logs.splitlines() if line.startswith('{"event":"http_request"')]
            assert len(entries)>=5 and all(set(x)=={"event","requestId","method","status","durationMs","traceId","spanId","parentSpanId"} for x in entries)
            print("PASS bounded structured request logs, no raw request identifiers or credentials",flush=True)
            print("PASS container image",call("docker","image","inspect",image,"--format","{{.Id}}"),flush=True)
        finally:
            if started:subprocess.run(["docker","rm","-f",api],capture_output=True,timeout=30,check=True)
            if connected:subprocess.run(["docker","network","disconnect",net,source],capture_output=True,timeout=30,check=True)
            if created:subprocess.run(["docker","network","rm",net],capture_output=True,timeout=30,check=True)
