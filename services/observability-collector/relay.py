#!/usr/bin/env python3
"""Explicitly configured mTLS transport for sanitized B18 events only.
Receiver ACK means durable inbox acceptance, never notification delivery.
"""
import argparse, hashlib, http.client, json, os, re, sqlite3, ssl, stat, time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import urlsplit
from collector import connect, normalize, MAX_LINE

SOURCE = re.compile(r"^[A-Za-z0-9_.-]{1,100}$")
DIGEST = re.compile(r"^[a-f0-9]{64}$")
LIMIT = MAX_LINE * 2
PATH = "/v1/events"
class Rejected(ValueError):pass
class InvalidAck(ValueError):pass
def canonical(obj):
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), allow_nan=False).encode("utf-8")
def digest(data):
    return hashlib.sha256(data).hexdigest()
def scope(source):
    if not isinstance(source, str) or not SOURCE.fullmatch(source):
        raise ValueError("invalid source")
    return source
def private_db(path, existing=False):
    os.umask(0o077)
    parent=path.parent
    st=parent.stat()
    if not stat.S_ISDIR(st.st_mode) or st.st_uid!=os.getuid() or st.st_mode&0o077 or parent.is_symlink():
        raise ValueError("database directory must be private and owned")
    if existing and not path.is_file():
        raise ValueError("collector database missing")
    if path.is_symlink() or (path.exists() and (path.stat().st_uid!=os.getuid() or not stat.S_ISREG(path.stat().st_mode) or path.stat().st_mode&0o077)):
        raise ValueError("database must be a private owned regular file")
def validated(event):
    if not isinstance(event, dict):
        raise ValueError("invalid event")
    raw=canonical(event)
    if len(raw)>MAX_LINE:
        raise ValueError("event exceeds limit")
    item=normalize(raw)
    if item is None or item[1]!=event:
        raise ValueError("event fields must match sanitized contract")
    return item[0], raw
def endpoint(origin):
    u=urlsplit(origin)
    if (u.scheme!="https" or not u.hostname or u.username is not None or u.password is not None
            or u.path not in ("","/") or u.query or u.fragment or origin not in (f"https://{u.netloc}",f"https://{u.netloc}/")):
        raise ValueError("explicit HTTPS origin required")
    return u.hostname,u.port or 443
def secure_context(ca,cert,key,server=False):
    st=key.lstat()
    if not stat.S_ISREG(st.st_mode) or st.st_uid!=os.getuid() or st.st_mode&0o077:raise ValueError("private TLS key required")
    context=ssl.create_default_context(ssl.Purpose.CLIENT_AUTH if server else ssl.Purpose.SERVER_AUTH,cafile=str(ca))
    context.minimum_version=ssl.TLSVersion.TLSv1_2
    context.verify_mode=ssl.CERT_REQUIRED
    context.load_cert_chain(str(cert),str(key))
    return context
def open_inbox(path):
    private_db(path)
    db=sqlite3.connect(path, timeout=5, isolation_level=None)
    db.executescript("""
    PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;
    CREATE TABLE IF NOT EXISTS inbound_events(source TEXT NOT NULL,kind TEXT NOT NULL,id TEXT NOT NULL,
      payload TEXT NOT NULL,sha256 TEXT NOT NULL,PRIMARY KEY(source,kind,id));
    CREATE TABLE IF NOT EXISTS inbound_alert_intents(source TEXT NOT NULL,event_id TEXT NOT NULL,
      payload TEXT NOT NULL,status TEXT NOT NULL CHECK(status='PENDING'),PRIMARY KEY(source,event_id));
    """)
    return db
def accept(db,source,event):
    identity, raw=validated(event)
    kind=event["event"];checksum=digest(raw)
    db.execute("BEGIN IMMEDIATE")
    try:
        old=db.execute("SELECT payload,sha256 FROM inbound_events WHERE source=? AND kind=? AND id=?",(source,kind,identity)).fetchone()
        if old is not None and old!=(raw.decode(),checksum):
            raise ValueError("identity conflict")
        if old is None:
            db.execute("INSERT INTO inbound_events VALUES(?,?,?,?,?)",(source,kind,identity,raw.decode(),checksum))
            if kind=="worker_incident" and event["state"]=="FAILED":
                db.execute("INSERT INTO inbound_alert_intents VALUES(?,?,?,'PENDING')",(source,identity,raw.decode()))
        db.execute("COMMIT")
    except BaseException:
        db.execute("ROLLBACK");raise
    return {"source":source,"kind":kind,"id":identity,"sha256":checksum,"status":"STORED"}
class Handler(BaseHTTPRequestHandler):
    protocol_version="HTTP/1.0"
    def log_message(self,*args): pass # never log arbitrary remote content
    def reply(self,status,body):
        raw=canonical(body)
        self.send_response(status);self.send_header("Content-Type","application/json")
        self.send_header("Content-Length",str(len(raw)));self.end_headers();self.wfile.write(raw)
    def do_POST(self):
        peer=self.connection.getpeercert(binary_form=True)
        if not peer or digest(peer)!=self.server.client_sha:
            self.reply(403,{"code":"CLIENT_NOT_AUTHORIZED"});return
        if self.path!=PATH or self.headers.get("Transfer-Encoding") or self.headers.get("Content-Type")!="application/json":
            self.reply(400,{"code":"INVALID_REQUEST"});return
        lengths=self.headers.get_all("Content-Length",[])
        if len(lengths)!=1 or not re.fullmatch(r"[0-9]{1,5}",lengths[0]) or not 1<=int(lengths[0])<=LIMIT:
            self.reply(400,{"code":"INVALID_LENGTH"});return
        try:
            raw=self.rfile.read(int(lengths[0]))
            if len(raw)!=int(lengths[0]):raise ValueError("incomplete")
            body=json.loads(raw)
            if not isinstance(body,dict) or set(body)!={"source","event"} or body["source"]!=self.server.source:
                raise ValueError("wrong source")
            db=open_inbox(self.server.db_path)
            try: ack=accept(db,self.server.source,body["event"])
            finally: db.close()
        except (ValueError,TypeError,KeyError,UnicodeError,RecursionError):
            self.reply(409,{"code":"REJECTED"});return
        except (sqlite3.Error,OSError):
            self.reply(503,{"code":"INBOX_UNAVAILABLE"});return
        self.reply(200,ack)
class Receiver(HTTPServer):
    allow_reuse_address=True
    def __init__(self,address,db,source,client_sha,tls,handler=Handler):
        self.db_path=db;self.source=scope(source)
        if not DIGEST.fullmatch(client_sha):raise ValueError("invalid client fingerprint")
        self.client_sha=client_sha
        initial=open_inbox(db);initial.close()
        super().__init__(address,handler)
        self.socket=tls.wrap_socket(self.socket,server_side=True,do_handshake_on_connect=False)
    def get_request(self):
        sock,addr=super().get_request()
        try:
            sock.settimeout(5);sock.do_handshake();return sock,addr
        except (OSError,ssl.SSLError):
            sock.close();raise
def send(origin,ctx,source,event,timeout=5):
    host,port=endpoint(origin)
    identity, raw=validated(event)
    request=canonical({"source":scope(source),"event":event})
    expected={"source":source,"kind":event["event"],"id":identity,"sha256":digest(raw),"status":"STORED"}
    conn=http.client.HTTPSConnection(host,port,context=ctx,timeout=timeout)
    try:
        conn.request("POST",PATH,request,{"Content-Type":"application/json","Accept":"application/json"})
        response=conn.getresponse()
        if response.status!=200 or response.getheader("Content-Type")!="application/json":
            raise Rejected("receiver rejected event")
        answer=response.read(2049)
        if len(answer)>2048 or json.loads(answer)!=expected:
            raise InvalidAck("invalid acknowledgement")
        return expected
    finally:conn.close()
def destination_identity(origin,ca,cert,source):
    scope(source);endpoint(origin)
    return digest(canonical([origin.rstrip("/"),source,digest(ca.read_bytes()),digest(cert.read_bytes())]))
def failure_category(error):
    if isinstance(error,ssl.SSLError):return "TLS"
    if isinstance(error,Rejected):return "REJECTED"
    if isinstance(error,(InvalidAck,ValueError)):return "INVALID_ACK"
    return "CONNECTION"
def relay_once(path,origin,ca,cert,key,source,limit=100):
    if type(limit) is not int or not 1<=limit<=1000:raise ValueError("invalid batch")
    scope(source);endpoint(origin);private_db(path,existing=True)
    ctx=secure_context(ca,cert,key)
    # Keep distinct ACK journals for distinct destination/source/trust configurations.
    destination=destination_identity(origin,ca,cert,source)
    db=connect(path)
    try:
        db.execute("""CREATE TABLE IF NOT EXISTS relay_acks(destination TEXT NOT NULL,kind TEXT NOT NULL,id TEXT NOT NULL,
          sha256 TEXT NOT NULL,PRIMARY KEY(destination,kind,id))""")
        db.execute("""CREATE TABLE IF NOT EXISTS relay_failures(destination TEXT NOT NULL,kind TEXT NOT NULL,id TEXT NOT NULL,
          attempts INTEGER NOT NULL CHECK(attempts>0),last_category TEXT NOT NULL,updated_at INTEGER NOT NULL,PRIMARY KEY(destination,kind,id))""")
        rows=db.execute("""SELECT e.kind,e.id,e.payload FROM events e LEFT JOIN relay_acks a
          ON a.destination=? AND a.kind=e.kind AND a.id=e.id WHERE a.id IS NULL ORDER BY e.rowid LIMIT ?""",(destination,limit)).fetchall()
        sent=0
        for kind,identity,raw in rows:
            event=json.loads(raw);actual,encoded=validated(event)
            if actual!=identity or event["event"]!=kind:raise ValueError("collector identity conflict")
            try:ack=send(origin,ctx,source,event)
            except (OSError,ssl.SSLError,http.client.HTTPException,ValueError) as error:
                db.execute("""INSERT INTO relay_failures VALUES(?,?,?,1,?,?) ON CONFLICT(destination,kind,id)
                  DO UPDATE SET attempts=attempts+1,last_category=excluded.last_category,updated_at=excluded.updated_at""",
                  (destination,kind,identity,failure_category(error),int(time.time())))
                raise
            db.execute("BEGIN IMMEDIATE")
            try:
                # Immutable receiver ACK; racing senders may replay but cannot change facts.
                old=db.execute("SELECT sha256 FROM relay_acks WHERE destination=? AND kind=? AND id=?",(destination,kind,identity)).fetchone()
                if old and old[0]!=ack["sha256"]:raise ValueError("ack conflict")
                if not old:db.execute("INSERT INTO relay_acks VALUES(?,?,?,?)",(destination,kind,identity,ack["sha256"]))
                db.execute("COMMIT")
            except BaseException:
                db.execute("ROLLBACK");raise
            sent+=1
        return sent
    finally:db.close()
def relay_status(path,origin,ca,cert,source):
    private_db(path,existing=True)
    destination=destination_identity(origin,ca,cert,source)
    db=sqlite3.connect(path.resolve().as_uri()+"?mode=ro",uri=True,timeout=5)
    try:
        total=db.execute("SELECT count(*) FROM events").fetchone()[0]
        pending_alerts=db.execute("SELECT count(*) FROM alert_intents WHERE status='PENDING'").fetchone()[0]
        tables={x[0] for x in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        acked=db.execute("SELECT count(*) FROM relay_acks WHERE destination=?",(destination,)).fetchone()[0] if "relay_acks" in tables else 0
        failures={}
        if "relay_failures" in tables:
            failures=dict(db.execute("""SELECT f.last_category,count(*) FROM relay_failures f
             LEFT JOIN relay_acks a ON a.destination=f.destination AND a.kind=f.kind AND a.id=f.id
             WHERE f.destination=? AND a.id IS NULL GROUP BY f.last_category""",(destination,)))
        return {"events":total,"acknowledged":acked,"pending":total-acked,"pending_failure_categories":failures,"local_alert_intents_pending":pending_alerts}
    finally:db.close()
def main():
    p=argparse.ArgumentParser();sp=p.add_subparsers(dest="mode",required=True)
    for name in ("receive","send"):
        q=sp.add_parser(name)
        for key in ("db","ca","cert","key"):q.add_argument("--"+key,type=Path,required=True)
        q.add_argument("--source",required=True)
    rec=sp.choices["receive"];rec.add_argument("--bind",required=True);rec.add_argument("--port",type=int,required=True);rec.add_argument("--client-sha256",required=True)
    tx=sp.choices["send"];tx.add_argument("--origin",required=True);tx.add_argument("--limit",type=int,default=100);tx.add_argument("--watch",action="store_true")
    status=sp.add_parser("status")
    for key in ("db","ca","cert"):status.add_argument("--"+key,type=Path,required=True)
    status.add_argument("--source",required=True);status.add_argument("--origin",required=True)
    a=p.parse_args()
    if a.mode=="status":
        print(json.dumps(relay_status(a.db,a.origin,a.ca,a.cert,a.source)));return
    if a.mode=="receive":
        server=Receiver((a.bind,a.port),a.db,a.source,a.client_sha256,secure_context(a.ca,a.cert,a.key,True))
        try:server.serve_forever()
        finally:server.server_close()
    else:
        delay=1
        while True:
            try:
                sent=relay_once(a.db,a.origin,a.ca,a.cert,a.key,a.source,a.limit)
                print(json.dumps({"event":"relay_batch","acknowledged":sent}),flush=True);delay=1
                if not a.watch:return
                time.sleep(0.1 if sent==a.limit else 1)
            except (OSError,ssl.SSLError,http.client.HTTPException,ValueError,sqlite3.Error):
                print('{"event":"relay_unavailable","acknowledged_state":"CHECK_DURABLE_JOURNAL"}',flush=True)
                if not a.watch:raise SystemExit(1)
                time.sleep(delay);delay=min(delay*2,60)
if __name__=="__main__":main()
