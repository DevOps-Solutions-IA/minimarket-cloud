#!/usr/bin/env python3
"""Laboratory acceptance using actual API-written worker incident files, not fabricated events."""
import argparse,json,sqlite3,tempfile,threading
from pathlib import Path
from collector import connect,collect_spool
from relay import Receiver,relay_once,secure_context
from lab_tls import credentials
def rows(db,query):
    with sqlite3.connect(db) as c:return c.execute(query).fetchall()
def verify(spool):
    files=sorted(spool.glob("worker-*.jsonl"))
    if not files:raise RuntimeError("missing actual producer spool")
    with tempfile.TemporaryDirectory(prefix="b18-actual-") as folder:
        root=Path(folder);tx=root/"local";rx=root/"independent";tx.mkdir(mode=0o700);rx.mkdir(mode=0o700)
        source=tx/"collector.sqlite";inbox=rx/"inbox.sqlite"
        db=connect(source);accepted=0
        try:
            result=collect_spool(db,spool)
            assert not result["blocked_sources"] and result["files"]==len(files)
            accepted=result["accepted"]
            for file in files:
                assert db.execute("SELECT offset,ignored FROM cursors WHERE source=?",(file.stem,)).fetchone()==(file.stat().st_size,0)
            replay=collect_spool(db,spool)
            assert replay["accepted"]==0 and not replay["blocked_sources"]
        finally:db.close()
        actual=rows(source,"SELECT payload FROM events ORDER BY kind,id")
        events=[json.loads(x[0]) for x in actual]
        assert len(events)==accepted and accepted>1
        assert any(e["worker"]=="cart_expiry" and e["state"]=="FAILED" and e["category"]=="LOCK_TIMEOUT" for e in events)
        assert any(e["worker"]=="cart_expiry" and e["state"]=="RECOVERED" for e in events)
        pending=rows(source,"SELECT count(*) FROM alert_intents WHERE status='PENDING'")[0][0]
        ca,pin=credentials(root)
        receiver=Receiver(("127.0.0.1",0),inbox,"actual-lab",pin,secure_context(ca,root/"server.pem",root/"server.key",True))
        thread=threading.Thread(target=receiver.serve_forever,daemon=True);thread.start()
        try:
            origin=f"https://127.0.0.1:{receiver.server_address[1]}"
            args=(source,origin,ca,root/"client.pem",root/"client.key","actual-lab")
            assert relay_once(*args)==accepted and relay_once(*args)==0
            assert rows(inbox,"SELECT payload FROM inbound_events ORDER BY kind,id")==actual
            assert rows(inbox,"SELECT count(*) FROM inbound_alert_intents WHERE status='PENDING'")==[(pending,)]
            assert rows(source,"SELECT count(*) FROM relay_acks")==[(accepted,)]
        finally:receiver.shutdown();receiver.server_close();thread.join(timeout=5)
        print(json.dumps({"result":"PASS_ACTUAL_LAB","producer_files":len(files),"collected":accepted,"remote_stored":accepted,"pending_alerts":pending,"external_notification":"NOT_EXECUTED"}))
if __name__=="__main__":
    p=argparse.ArgumentParser();p.add_argument("--spool",type=Path,required=True);verify(p.parse_args().spool)
