"""Scoped worktree extension to the existing orchestrator; no independent phase state."""
import contextlib, fcntl, json, os, re, shutil, signal, subprocess, sys, time
from pathlib import Path
try:
    from scripts import orchestrator as core
except ModuleNotFoundError:
    import orchestrator as core

ROOT=core.ROOT
JOURNAL=Path.home()/".local/state/minimarket-cloud/orchestrator"
WORKTREES=Path.home()/"minimarket-cloud-worktrees"
PROVIDERS=("antigravity","codex")
def require(ok,msg): core.require(ok,msg)
def read(p): return core.read(p)
def git(root,*args): return core.git(root,*args)
def config(root):
    p=read(root/"governance/delegation-plan.json")
    require(p["phase"]=="F01" and p["version"]==1,"invalid delegation plan")
    require(1<=p["max_parallel"]<=2 and p["max_per_provider"]==1,"unsafe concurrency")
    ids=set(); paths=[]
    for t in p["tasks"]:
        require(re.fullmatch("[a-z0-9-]+",t["id"]) and t["id"] not in ids,"invalid task id")
        ids.add(t["id"])
        require(t["checks"] in ("analytics","hardware","offline","hardware-service","offline-sync","performance-profile") and t["tier"] in ("routine","feature","critical"),"unsupported task")
        for v in t["paths"]:
            q=Path(v)
            require(not q.is_absolute() and ".." not in q.parts and not any(x.startswith(".") for x in q.parts),"unsafe scope")
            require(not any(overlap(v,w) for w in paths),"overlapping delegation scopes")
            paths.append(v)
    return p
def overlap(a,b):
    return a.rstrip("/")==b.rstrip("/") or a.rstrip("/").startswith(b.rstrip("/")+"/") or b.rstrip("/").startswith(a.rstrip("/")+"/")
def allowed(path,scopes):
    return any(path.startswith(s) if s.endswith("/") else path==s for s in scopes)
def task(root,tid):
    return next((x for x in config(root)["tasks"] if x["id"]==tid),None)
def private_dir(p):
    p.mkdir(mode=0o700,parents=True,exist_ok=True)
    require(not p.is_symlink() and p.stat().st_uid==os.getuid() and p.stat().st_mode&0o077==0,"private directory required")
@contextlib.contextmanager
def locked(root,journal=JOURNAL):
    private_dir(journal)
    with (journal/"lock").open("a") as f:
        try: fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError: raise RuntimeError("orchestrator busy")
        sf=journal/"state.json"
        s=read(sf) if sf.exists() else core.default_state(root)
        require(s["policy"]==core.fingerprint(root),"policy changed: explicit migration required")
        s.setdefault("delegations",{}); s.setdefault("provider_holds",{})
        yield s,sf
def root_guard(root,s,clean=True):
    require(git(root,"remote","get-url","origin")==core.ORIGIN and git(root,"branch","--show-current")==core.BRANCH,"wrong integration root")
    core.phase_guard(root)
    require(s["head"]==git(root,"rev-parse","HEAD"),"integration HEAD changed; reconcile first")
    if clean: require(core.clean(root),"integration tree is dirty")
def pending(s):
    return any(r["status"]!="INTEGRATED" for r in s.get("delegations",{}).values())
def selection(root,t,provider,attempt=0):
    require(provider in PROVIDERS,"unsupported provider")
    profiles=config(root)["providers"][provider]["models"]
    tier=t["tier"] if attempt==0 else ("escalation" if t["tier"]=="critical" else "critical")
    model=profiles[tier]
    if provider=="antigravity": effort=model.rsplit("-",1)[1]
    else: effort={"routine":"low","feature":"medium","critical":"high","escalation":"high"}[tier]
    return {"provider":provider,"model":model,"effort":effort}
def quota_from_json(x):
    require(x.get("status")=="SUCCESS","quota status unavailable")
    groups=x.get("command",{}).get("data",{}).get("groups",[])
    buckets=[b for g in groups if g.get("name")=="Gemini Models" for b in g.get("buckets",[]) if b.get("window")=="weekly"]
    require(len(buckets)==1,"unknown Antigravity quota schema")
    b=buckets[0]; f=b.get("remaining_fraction")
    require(type(f) in (int,float) and 0<=f<=1,"invalid quota fraction")
    return {"remaining_fraction":f,"reset_time":b.get("reset_time")}
def agy_preflight(root,sel):
    version=subprocess.check_output(["agy","--version"],text=True,timeout=15).strip()
    require(version in ("1.5.32","1.6.0"),"Antigravity version changed; re-audit adapter")
    models=subprocess.run(["agy","models"],capture_output=True,text=True,timeout=30,check=True)
    require(sel["model"] in {x.split("\t")[0].strip() for x in models.stdout.splitlines()},"model unavailable")
    quota=subprocess.run(["agy","usage","--json"],capture_output=True,text=True,timeout=30,check=True)
    q=quota_from_json(json.loads(quota.stdout))
    require(q["remaining_fraction"]>=config(root)["providers"]["antigravity"]["quota_reserve_fraction"],"Antigravity shared quota reserve reached; no inference")
    return q
def usage_agy(x):
    u=x.get("usage") or {}
    return {k:u[k] if type(u.get(k)) is int and u[k]>=0 else None for k in ("input_tokens","output_tokens","thinking_tokens","cache_read_tokens","total_tokens")}
def classify_agy(x):
    if x.get("status")=="SUCCESS": return "SUCCESS"
    msg=str(x.get("error") or "").lower()
    return "PROVIDER_LIMIT" if any(k in msg for k in ("quota","usage limit","rate limit","resource_exhausted","429","too many requests")) else "CLI_ERROR"
def invoke_agy(wt,sel,prompt,folder,timeout):
    out=folder/"response.json"; err=folder/"stderr.log"
    cmd=["agy","--sandbox","--mode","auto","--model",sel["model"],"--print-timeout",str(timeout)+"s","--output-format","json","--disable-slash-commands","-p",prompt]
    with out.open("xb") as a,err.open("xb") as b:
        p=subprocess.Popen(cmd,cwd=wt,stdout=a,stderr=b,start_new_session=True)
        try: code=p.wait(timeout=timeout+15)
        except (subprocess.TimeoutExpired,KeyboardInterrupt):
            try: os.killpg(p.pid,signal.SIGTERM); p.wait(timeout=10)
            except subprocess.TimeoutExpired: os.killpg(p.pid,signal.SIGKILL); p.wait()
            except ProcessLookupError: pass
            code=124
    try: x=read(out)
    except (ValueError,OSError): x={}
    status=classify_agy(x)
    return {"exit":code,"status":status if code==0 or status=="PROVIDER_LIMIT" else "CLI_ERROR","usage":usage_agy(x),"output_sha256":core.digest(out),"conversation_id":x.get("conversation_id")}
def changes(wt,base,t):
    require(git(wt,"rev-parse","HEAD")==base,"worker committed independently; manual review required")
    require(not git(wt,"diff","--cached","--name-only"),"worker staged files; manual review required")
    require(not git(wt,"diff","--diff-filter=D","--name-only",base),"worker deleted baseline files")
    paths=set()
    for args in (("diff","--no-renames","--name-only","-z",base),("ls-files","--others","--exclude-standard","-z")):
        raw=subprocess.check_output(["git","-C",str(wt),*args])
        paths.update(os.fsdecode(v) for v in raw.split(b"\0") if v)
    require(paths,"no deliverable changes")
    markers=re.compile(rb"(?:-----BEGIN [A-Z ]*PRIVATE KEY-----|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{40,}|AKIA[A-Z0-9]{16})")
    for name in sorted(paths):
        p=wt/name
        require(allowed(name,t["paths"]) and not p.is_symlink() and p.resolve().is_relative_to(wt.resolve()),"out-of-scope or unsafe path: "+name)
        require(p.is_file() and p.stat().st_size<=1024*1024 and not any(x.startswith(".") for x in Path(name).parts),"nonregular/hidden/large worker file")
        require(not markers.search(p.read_bytes()) and b"\x00" not in p.read_bytes(),"secret marker or binary worker file")
    return {name:core.digest(wt/name) for name in sorted(paths)}
def prepare(root,tid,journal=JOURNAL,trees=WORKTREES):
    t=task(root,tid); require(t is not None,"unknown task")
    with locked(root,journal) as (s,sf):
        root_guard(root,s)
        require(tid not in s["delegations"],"task already allocated; inspect status")
        require(shutil.disk_usage(root).free>=config(root)["minimum_free_gib"]*2**30,"disk floor")
        private_dir(trees)
        wt=trees/tid; branch="delegate/f01/"+tid
        require(not wt.exists(),"worktree path already exists")
        base=s["head"]
        s["delegations"][tid]={"status":"PREPARING","base":base,"path":str(wt),"branch":branch,"attempts":[]}
        core.atomic(sf,s)
        subprocess.run(["git","-C",str(root),"worktree","add","-b",branch,str(wt),base],check=True)
        s["delegations"][tid]["status"]="READY"; core.atomic(sf,s)
        print("READY",tid,wt)
def run(root,tid,provider,timeout,journal=JOURNAL):
    t=task(root,tid); require(t is not None,"unknown task")
    with locked(root,journal) as (s,sf):
        root_guard(root,s)
        r=s["delegations"].get(tid); require(r and r["status"]=="READY","task not ready; reconcile explicitly")
        require(not s["provider_holds"].get(provider),"provider hold; no retry")
        require(provider!="codex" or not s.get("quota_hold"),"Codex provider hold; no retry")
        running=[v for v in s["delegations"].values() if v["status"]=="RUNNING"]
        require(len(running)<config(root)["max_parallel"] and not any(v["provider"]==provider for v in running),"parallel/provider limit")
        require(len(r["attempts"])<2,"task retry limit")
        require(not r.get("reassigned_to") or r["reassigned_to"]==provider,"task assigned to another provider")
        sel=selection(root,t,provider,len(r["attempts"]))
        wt=Path(r["path"])
        require(git(wt,"rev-parse","HEAD")==r["base"] and git(wt,"branch","--show-current")==r["branch"],"worktree identity changed")
        if not core.clean(wt):
            require(bool(r["attempts"]),"unexpected pre-existing worker changes")
            changes(wt,r["base"],t)
        if provider=="antigravity": q=agy_preflight(root,sel)
        else:
            core.catalog_check(sel)
            auth=subprocess.run(["codex","login","status"],capture_output=True,text=True,timeout=15)
            require(auth.returncode==0 and "logged in using chatgpt" in (auth.stdout+auth.stderr).lower(),"Codex subscription authentication required")
            q=None
        folder=journal/("delegate-"+tid+"-"+str(time.time_ns())); private_dir(folder)
        attempt={"provider":provider,"selection":sel,"folder":folder.name,"quota_before":q,"started":core.now()}
        r["attempts"].append(attempt); r.update(status="RUNNING",provider=provider); core.atomic(sf,s)
    print("RUN",tid,sel["model"],flush=True)
    text=(root/t["prompt"]).read_text()+"\nWORKTREE EXACT: "+str(wt)+"\nBASE SHA: "+r["base"]+"\nDo not write in the integration root or other worktrees. Existing changes, if any, are the prior handoff; inspect and reuse, do not overwrite blindly."
    try:
        if provider=="antigravity": res=invoke_agy(wt,sel,text,folder,timeout)
        else:
            code,u,out=core.run_agent(wt,sel,text+"\nReturn the required JSON handoff schema.",folder,timeout)
            res={"exit":code,"status":core.provider_failure(folder/"events.jsonl") or ("SUCCESS" if code==0 else "CLI_ERROR"),"usage":u,"output_sha256":core.digest(folder/"events.jsonl")}
    except (OSError,ValueError,RuntimeError,subprocess.SubprocessError) as e:
        res={"exit":None,"status":"CLI_ERROR","error_type":type(e).__name__,"usage":None}
    with locked(root,journal) as (s,sf):
        r=s["delegations"][tid]
        require(r["status"]=="RUNNING" and r["attempts"][-1]["folder"]==folder.name,"worker journal changed")
        r["attempts"][-1].update(res,finished=core.now())
        if res["status"]=="PROVIDER_LIMIT": s["provider_holds"][provider]={"at":core.now(),"task":tid,"folder":folder.name}
        r["status"]="HANDOFF" if res["status"]=="SUCCESS" and res["exit"]==0 else "BLOCKED"
        core.atomic(sf,s)
        print(r["status"],tid,"usage",res.get("usage"),flush=True)
        require(r["status"]=="HANDOFF","worker stopped; preserve worktree, no automatic retry")
def checks(root,wt,t,folder):
    if t["checks"]=="analytics":
        require((wt/"packages/domain/src/analytics.ts").is_file() and (wt/"packages/domain/tests/analytics.test.mjs").is_file(),"missing analytics source/tests")
        compiler=root/"node_modules/.bin/tsc"; require(compiler.is_file(),"install frozen root dependencies first")
        cmds=[[str(compiler),"-p","tsconfig.json"],["node","--test","packages/domain/tests/analytics.test.mjs"]]
    elif t["checks"]=="offline":
        folder_src=wt/"services/offline-terminal"
        require((folder_src/"queue.mjs").is_file() and (folder_src/"queue.test.mjs").is_file(),"missing offline queue source/tests")
        require(not (folder_src/"package.json").exists(),"unexpected package manifest")
        cmds=[["node","--test","services/offline-terminal/queue.test.mjs"]]
    elif t["checks"]=="offline-sync":
        folder_src=wt/"services/offline-sync"
        require((folder_src/"sync.mjs").is_file() and (folder_src/"sync.test.mjs").is_file(),"missing offline sync source/tests")
        require(not (folder_src/"package.json").exists(),"unexpected package manifest")
        cmds=[["node","--test","services/offline-sync/sync.test.mjs"]]
    elif t["checks"]=="performance-profile":
        require((wt/"tools/performance/profile.py").is_file() and (wt/"tools/performance/test_profile.py").is_file(),"missing profile source/tests")
        cmds=[["python3","-m","unittest","discover","-s","tools/performance","-v"]]
    elif t["checks"]=="hardware-service":
        manifest=wt/"services/hardware-service/Cargo.toml"
        require(manifest.is_file(),"missing service manifest")
        import tomllib
        x=tomllib.loads(manifest.read_text())
        require(x.get("dependencies")=={"hardware-bridge":{"path":"../hardware-bridge"}} and not any(x.get(k) for k in ("build-dependencies","dev-dependencies","workspace","target","patch","replace")) and not (manifest.parent/"build.rs").exists(),"unexpected service dependency/build script")
        cmds=[["cargo","fmt","--manifest-path",str(manifest),"--check"],["cargo","clippy","--locked","--offline","--manifest-path",str(manifest),"--target-dir",str(folder/"target"),"--all-targets","--","-D","warnings"],["cargo","test","--locked","--offline","--manifest-path",str(manifest),"--target-dir",str(folder/"target")]]
    else:
        manifest=wt/"services/hardware-bridge/Cargo.toml"
        require(manifest.is_file(),"missing Rust manifest")
        import tomllib
        x=tomllib.loads(manifest.read_text())
        require(not any(x.get(k) for k in ("dependencies","build-dependencies","dev-dependencies","workspace","target")) and not (manifest.parent/"build.rs").exists(),"unexpected dependency/build script; manual review")
        cmds=[["cargo","test","--offline","--manifest-path",str(manifest),"--target-dir",str(folder/"target")]]
    logs=[]
    for i,cmd in enumerate(cmds):
        log=folder/("check-"+str(i)+".log")
        with log.open("xb") as f:
            p=subprocess.run(cmd,cwd=wt,stdout=f,stderr=subprocess.STDOUT,timeout=180)
        logs.append({"command":cmd,"exit":p.returncode,"sha256":core.digest(log)})
        require(p.returncode==0,"delegated check failed: "+log.name)
    return logs
def collect(root,tid,journal=JOURNAL):
    t=task(root,tid); require(t is not None,"unknown task")
    with locked(root,journal) as (s,sf):
        root_guard(root,s)
        r=s["delegations"].get(tid); require(r and r["status"]=="HANDOFF","no finished handoff")
        wt=Path(r["path"])
        require(git(wt,"branch","--show-current")==r["branch"],"wrong worker branch")
        before=changes(wt,r["base"],t)
        require(not git(root,"diff","--name-only",r["base"],"HEAD","--",*t["paths"]),"integration scope changed since allocation; manual review")
        folder=journal/("collect-"+tid+"-"+str(time.time_ns())); private_dir(folder)
        logs=checks(root,wt,t,folder)
        require(before==changes(wt,r["base"],t),"checks modified deliverable; review")
        require(core.clean(root) and git(root,"rev-parse","HEAD")==s["head"],"root changed during worker checks")
        # Persist intermediate state before touching either branch. Fail closed on interruption.
        r.update(status="INTEGRATING",checks=logs,files=before,collection_folder=folder.name); core.atomic(sf,s)
        subprocess.run(["git","-C",str(wt),"add","--",*before],check=True)
        subprocess.run(["git","-C",str(wt),"diff","--cached","--check"],check=True)
        subprocess.run(["git","-C",str(wt),"commit","-m","feat(f01): delegated "+tid],check=True)
        worker=git(wt,"rev-parse","HEAD")
        r["worker_sha"]=worker; core.atomic(sf,s)
        # Exact patch, no arbitrary agent-provided Git refs.
        patch=subprocess.check_output(["git","-C",str(wt),"diff","--binary",r["base"],worker])
        require(patch,"empty worker patch")
        (folder/"worker.patch").write_bytes(patch)
        subprocess.run(["git","-C",str(root),"apply","--check","--index","-"],input=patch,check=True)
        subprocess.run(["git","-C",str(root),"apply","--index","-"],input=patch,check=True)
        m=read(root/"memory/ACTUAL.json")
        checkpoint="F01-DELEGATED-"+tid
        ref="memory/checkpoints/"+checkpoint+".json"
        cp={"id":checkpoint,"phase":"F01","state":"IN_PROGRESS","decision":"NO_GO","previous_checkpoint":m["last_checkpoint"],"base_sha":r["base"],"worker_sha":worker,"contract":t["contract"],"contract_status":"PARTIAL","files":before,"checks":logs,"provider":r["provider"],"usage":r["attempts"][-1].get("usage"),"limitations":"Isolated implementation and selected tests; no complete contract or external acceptance."}
        (root/ref).write_text(json.dumps(cp,indent=2)+"\n")
        m["last_checkpoint"]=ref; m["next_action"]="Review delegated partial slices and complete residual contracts; preserve provider holds and F02 lock."; m["history"].append({"checkpoint":checkpoint,"purpose":"Scoped delegated implementation "+tid}); m.setdefault("delegated_slices",{})[tid]={"contract":t["contract"],"status":"PARTIAL","checkpoint":ref,"worker_sha":worker}
        (root/"memory/ACTUAL.json").write_text(json.dumps(m,indent=2)+"\n")
        subprocess.run(["git","-C",str(root),"add","--","memory/ACTUAL.json",ref],check=True)
        subprocess.run(["git","-C",str(root),"diff","--cached","--check"],check=True)
        subprocess.run(["git","-C",str(root),"commit","-m","feat(f01): integrate verified "+tid],check=True)
        s["head"]=git(root,"rev-parse","HEAD"); r.update(status="INTEGRATED",integrated_sha=s["head"],checkpoint=ref)
        core.atomic(sf,s); print("INTEGRATED_PARTIAL",tid,s["head"])
def reassign(root,tid,provider,reason,journal=JOURNAL):
    require(provider in PROVIDERS and bool(reason.strip()) and len(reason)<=500,"provider and reason required")
    with locked(root,journal) as (s,sf):
        root_guard(root,s); r=s["delegations"].get(tid)
        require(r and r["status"]=="BLOCKED" and len(r["attempts"])<2,"not eligible for reassignment")
        require(not s["provider_holds"].get(provider) and (provider!="codex" or not s.get("quota_hold")),"target provider held")
        require(provider!=r["provider"] or (r["attempts"][-1].get("status")!="PROVIDER_LIMIT" or provider not in s["provider_holds"]),"provider still held")
        t=task(root,tid); wt=Path(r["path"])
        if not core.clean(wt): changes(wt,r["base"],t)
        r.update(status="READY",reassigned_to=provider); r.setdefault("reassignments",[]).append({"at":core.now(),"from":r["provider"],"to":provider,"reason":reason})
        core.atomic(sf,s)
def recover(root,tid,reason,journal=JOURNAL):
    require(bool(reason.strip()) and len(reason)<=500,"owner recovery reason required")
    with locked(root,journal) as (s,sf):
        root_guard(root,s); r=s["delegations"].get(tid)
        require(r and r["status"]=="RUNNING","only interrupted running task; integration failures need manual reconciliation")
        wt=Path(r["path"]).resolve()
        for p in Path("/proc").iterdir():
            if not p.name.isdigit() or int(p.name)==os.getpid(): continue
            try:
                if p.stat().st_uid==os.getuid() and (p/"cwd").resolve(strict=True).is_relative_to(wt):
                    raise RuntimeError("process still in worktree: "+p.name)
            except (FileNotFoundError,PermissionError,ProcessLookupError): pass
        r["status"]="BLOCKED"; r.setdefault("recoveries",[]).append({"at":core.now(),"reason":reason})
        core.atomic(sf,s)
def release_provider(root,provider,reason,journal=JOURNAL):
    require(provider=="antigravity" and bool(reason.strip()),"explicit restoration reason required")
    with locked(root,journal) as (s,sf):
        root_guard(root,s); require(provider in s["provider_holds"],"no provider hold")
        q=agy_preflight(root,{"model":"gemini-4-hydrogen-low"})
        old=s["provider_holds"].pop(provider)
        s.setdefault("provider_restorations",[]).append({"at":core.now(),"provider":provider,"old_hold":old,"quota":q,"reason":reason})
        core.atomic(sf,s)
def status(root,journal=JOURNAL):
    with locked(root,journal) as (s,_):
        print(json.dumps({"head":s["head"],"codex_hold":bool(s.get("quota_hold")),"provider_holds":s["provider_holds"],"delegations":s["delegations"]},indent=2))
def dispatch(a,root=ROOT):
    if a.pool_prepare: prepare(root,a.pool_prepare)
    elif a.pool_run: run(root,a.pool_run,a.provider,a.timeout)
    elif a.pool_collect: collect(root,a.pool_collect)
    elif a.pool_reassign: reassign(root,a.pool_reassign,a.provider,a.reason)
    elif a.pool_recover: recover(root,a.pool_recover,a.reason)
    elif a.pool_release_provider: release_provider(root,a.pool_release_provider,a.reason)
    elif a.pool_status: status(root)
    else: return False
    return True
