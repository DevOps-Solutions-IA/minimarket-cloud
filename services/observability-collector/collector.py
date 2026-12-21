#!/usr/bin/env python3
"""Independent local collector for sanitized API/worker JSONL logs.
Source must be an append-only durable transport file, on a separate process/volume
from API and PostgreSQL. No network delivery, raw payload storage or credentials.
"""
import argparse,json,os,re,sqlite3,stat,time
from pathlib import Path
UUID=re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
WORKERS={"cart_expiry","inventory_alerts"}
CATEGORIES={"LOCK_TIMEOUT","STATEMENT_TIMEOUT","POOL_TIMEOUT","TRANSACTION_TIMEOUT","DEADLOCK","SERIALIZATION","CONNECTION","OTHER"}
MAX_LINE=16384
TRACE_ID=re.compile(r"^[0-9a-f]{32}$")
SPAN_ID=re.compile(r"^[0-9a-f]{16}$")
OUTCOMES={"HTTP_ACCEPTED","OFFLINE_TRANSPORT_RESPONSE_FAILED","OFFLINE_TRANSPORT_HTTP_REJECTED","OFFLINE_TRANSPORT_RECEIPT_LIMIT","OFFLINE_TRANSPORT_RECEIPT_INVALID","OFFLINE_TRANSPORT_REQUEST_FAILED"}
def trace_fields(e,required=False):
    keys=("traceId","spanId","parentSpanId")
    if not required and not any(k in e for k in keys):return {}
    t,s,p=(e.get(k) for k in keys)
    def valid(x,pattern):return isinstance(x,str) and pattern.fullmatch(x) is not None and any(c!="0" for c in x)
    if not all(k in e for k in keys) or not valid(t,TRACE_ID) or not valid(s,SPAN_ID) or (p is not None and (not valid(p,SPAN_ID) or p==s)):raise ValueError("invalid trace context")
    return {k:e[k] for k in keys}
def uid(x):
    return isinstance(x,str) and UUID.fullmatch(x) is not None
def integer(x,lo,hi):
    return type(x) is int and lo<=x<=hi
def normalize(raw):
    try:e=json.loads(raw)
    except (ValueError,UnicodeError):return None
    if not isinstance(e,dict):return None
    kind=e.get("event")
    if kind=="worker_incident":
        if not uid(e.get("id")) or not uid(e.get("instanceId")) or not isinstance(e.get("worker"),str) or e["worker"] not in WORKERS or not integer(e.get("durationMs"),0,2147483647):raise ValueError("invalid worker event")
        if (e.get("state")=="FAILED" and isinstance(e.get("category"),str) and e["category"] in CATEGORIES) or (e.get("state")=="RECOVERED" and e.get("category")=="RECOVERED"):
            return (e["id"],{k:e[k] for k in ("event","id","instanceId","worker","state","category","durationMs")})
        raise ValueError("invalid worker transition")
    if kind=="http_request":
        if not uid(e.get("requestId")) or e.get("method") not in ("GET","POST","PUT","PATCH","DELETE","HEAD","OPTIONS","OTHER") or not integer(e.get("status"),100,599):raise ValueError("invalid request event")
        duration=e.get("durationMs")
        if type(duration) not in (int,float) or not 0<=duration<=2147483647:raise ValueError("invalid request duration")
        return (e["requestId"],{**{k:e[k] for k in ("event","requestId","method","status","durationMs")},**trace_fields(e)})
    if kind=="offline_transport":
        if not uid(e.get("id")) or not isinstance(e.get("outcome"),str) or e["outcome"] not in OUTCOMES or not integer(e.get("durationMs"),0,2147483647):raise ValueError("invalid transport event")
        trace=trace_fields(e,True)
        if trace["parentSpanId"] is not None:raise ValueError("offline transport must be root span")
        return (e["id"],{**{k:e[k] for k in ("event","id","outcome","durationMs")},**trace})
    return None
def connect(path):
    os.umask(0o077)
    if path.exists() and (path.is_symlink() or not stat.S_ISREG(path.stat().st_mode) or path.stat().st_mode&0o077):raise ValueError("collector db must be private regular file")
    db=sqlite3.connect(path,timeout=5,isolation_level=None)
    db.executescript("""
    PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;
    CREATE TABLE IF NOT EXISTS cursors(source TEXT PRIMARY KEY,device INTEGER NOT NULL,inode INTEGER NOT NULL,offset INTEGER NOT NULL CHECK(offset>=0),ignored INTEGER NOT NULL CHECK(ignored>=0));
    CREATE TABLE IF NOT EXISTS events(kind TEXT NOT NULL,id TEXT NOT NULL,payload TEXT NOT NULL,PRIMARY KEY(kind,id));
    CREATE TABLE IF NOT EXISTS alert_intents(event_id TEXT PRIMARY KEY, payload TEXT NOT NULL, status TEXT NOT NULL CHECK(status='PENDING'));
    """)
    return db
def collect(db,source,path,limit=1000,strict=False):
    if not isinstance(source,str) or not re.fullmatch(r"[A-Za-z0-9_.-]{1,100}",source) or not 1<=limit<=10000:raise ValueError("invalid collection scope")
    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW)
    with os.fdopen(fd,"rb") as f:
        st=os.fstat(f.fileno())
        if not stat.S_ISREG(st.st_mode):raise ValueError("source must be regular file")
        db.execute("BEGIN IMMEDIATE")
        try:
            prior=db.execute("SELECT device,inode,offset,ignored FROM cursors WHERE source=?",(source,)).fetchone()
            if prior and (prior[:2]!=(st.st_dev,st.st_ino) or st.st_size<prior[2]):raise ValueError("source replaced or truncated; preserve old source and use new identity")
            offset,ignored=prior[2:] if prior else (0,0)
            f.seek(offset); accepted=0; replay=0
            for _ in range(limit):
                line=f.readline(MAX_LINE+1)
                if not line:break
                if len(line)>MAX_LINE:raise ValueError("oversize line; source retained for review")
                if not line.endswith(b"\n"):break
                item=normalize(line)
                if item is None:
                    if strict:raise ValueError("unknown or malformed event in dedicated spool")
                    ignored+=1
                else:
                    event_id,payload=item;kind=payload["event"]
                    encoded=json.dumps(payload,sort_keys=True,separators=(",",":"),allow_nan=False)
                    old=db.execute("SELECT payload FROM events WHERE kind=? AND id=?",(kind,event_id)).fetchone()
                    if old:
                        if old[0]!=encoded:raise ValueError("event identity conflict")
                        replay+=1
                    else:
                        db.execute("INSERT INTO events VALUES(?,?,?)",(kind,event_id,encoded));accepted+=1
                        if kind=="worker_incident" and payload["state"]=="FAILED":
                            db.execute("INSERT INTO alert_intents VALUES(?,?,'PENDING')",(event_id,encoded))
                offset=f.tell()
            db.execute("INSERT INTO cursors VALUES(?,?,?,?,?) ON CONFLICT(source) DO UPDATE SET offset=excluded.offset,ignored=excluded.ignored",(source,st.st_dev,st.st_ino,offset,ignored))
            db.execute("COMMIT")
            return {"accepted":accepted,"replayed":replay,"ignored_total":ignored,"offset":offset}
        except BaseException:
            db.execute("ROLLBACK");raise
def collect_spool(db,directory,limit=1000):
    st=directory.lstat()
    if not stat.S_ISDIR(st.st_mode) or st.st_uid!=os.getuid() or st.st_mode&0o077:
        raise ValueError("spool directory must be private and owned")
    accepted=replayed=files=0;blocked=[]
    for path in sorted(directory.glob("worker-*.jsonl")):
        if not UUID.fullmatch(path.stem.removeprefix("worker-")):continue
        files+=1
        try:
            st=path.lstat()
            if not stat.S_ISREG(st.st_mode) or st.st_uid!=os.getuid() or st.st_mode&0o077:
                raise ValueError("invalid spool file")
            result=collect(db,path.stem,path,limit,strict=True)
            accepted+=result["accepted"];replayed+=result["replayed"]
        except (ValueError,OSError,sqlite3.Error):
            blocked.append(path.stem)
    return {"files":files,"accepted":accepted,"replayed":replayed,"blocked_sources":blocked}
def main():
    p=argparse.ArgumentParser()
    p.add_argument("--source-id");p.add_argument("--source",type=Path);p.add_argument("--spool-dir",type=Path)
    p.add_argument("--db",type=Path,required=True);p.add_argument("--limit",type=int,default=1000)
    p.add_argument("--watch",action="store_true");a=p.parse_args()
    if a.spool_dir is not None:
        if a.source_id or a.source:p.error("choose dedicated spool or single source")
    elif not a.source_id or not a.source or a.watch:p.error("provide source-id/source or spool-dir")
    if not 1<=a.limit<=10000:p.error("invalid limit")
    db=connect(a.db)
    try:
        if a.spool_dir is None:print(json.dumps(collect(db,a.source_id,a.source,a.limit)));return
        while True:
            result=collect_spool(db,a.spool_dir,a.limit)
            print(json.dumps(result),flush=True)
            if not a.watch:
                if result["blocked_sources"]:raise SystemExit(1)
                return
            time.sleep(5 if result["blocked_sources"] else 1)
    finally:db.close()
if __name__=="__main__":main()
