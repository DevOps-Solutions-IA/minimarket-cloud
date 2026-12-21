"""Actual image smoke test on an ephemeral internal network; no published API ports."""
import json, os, subprocess, tempfile, time, uuid
from pathlib import Path
from urllib.parse import urlsplit, urlunsplit

def call(*args, timeout=60):
    r=subprocess.run(args,capture_output=True,text=True,timeout=timeout)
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
            def request(route):
                code="""const r=await fetch('http://127.0.0.1:3302'+process.argv[1],{headers:{'x-request-id':'synthetic-untrusted-marker'},signal:AbortSignal.timeout(6000)});console.log(JSON.stringify({status:r.status,body:await r.json(),id:r.headers.get('x-request-id')}))"""
                return json.loads(call("docker","exec",api,"node","--input-type=module","-e",code,route,timeout=10))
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
            hc=json.loads(call("docker","inspect",api,"--format","{{json .HostConfig}}"))
            assert hc["ReadonlyRootfs"] and not hc["Privileged"] and "ALL" in hc["CapDrop"] and "no-new-privileges" in hc["SecurityOpt"]
            assert not hc["PortBindings"]
            assert call("docker","exec",api,"id","-u")=="1000"
            print("PASS non-root, read-only root, no capabilities, no published ports",flush=True)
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
            assert env["MFA_ENCRYPTION_KEY"] not in logs and old.password not in logs and "synthetic-untrusted-marker" not in logs
            entries=[json.loads(line) for line in logs.splitlines() if line.startswith('{"event":"http_request"')]
            assert len(entries)>=5 and all(set(x)=={"event","requestId","method","status","durationMs","traceId","spanId","parentSpanId"} for x in entries)
            print("PASS bounded structured request logs, no raw request identifiers or credentials",flush=True)
            print("PASS container image",call("docker","image","inspect",image,"--format","{{.Id}}"),flush=True)
        finally:
            if started:subprocess.run(["docker","rm","-f",api],capture_output=True,timeout=30,check=True)
            if connected:subprocess.run(["docker","network","disconnect",net,source],capture_output=True,timeout=30,check=True)
            if created:subprocess.run(["docker","network","rm",net],capture_output=True,timeout=30,check=True)
