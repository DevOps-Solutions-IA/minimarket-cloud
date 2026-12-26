import http.client, json, os, select, sqlite3, ssl, subprocess, sys, tempfile, unittest, uuid
from pathlib import Path
from collector import collect, connect
from relay import relay_once, relay_status, secure_context, send
from lab_tls import credentials
from archive import archive_segment
from relay import digest

ROOT=Path(__file__).resolve().parent
def event(state="FAILED"):
    return {"event":"worker_incident","id":str(uuid.uuid4()),"instanceId":str(uuid.uuid4()),"worker":"cart_expiry","state":state,"category":"LOCK_TIMEOUT" if state=="FAILED" else "RECOVERED","durationMs":10}
CHILD="""
import os,sys
from pathlib import Path
from relay import Receiver,Handler,secure_context
class Crash(Handler):
 def reply(self,status,body):
  if status==200:os._exit(23)
  super().reply(status,body)
class WrongAck(Handler):
 def reply(self,status,body):
  if status==200:body={**body,"sha256":"0"*64}
  super().reply(status,body)
db,ca,cert,key,pin,port,mode=sys.argv[1:]
r=Receiver(("127.0.0.1",int(port)),Path(db),"site-a",pin,secure_context(Path(ca),Path(cert),Path(key),True),{"crash":Crash,"wrong":WrongAck,"normal":Handler}[mode])
print(r.server_address[1],flush=True)
r.serve_forever()
"""
class RelayTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp=tempfile.TemporaryDirectory()
        p=Path(cls.tmp.name);cls.p=p
        cls.ca,cls.pin=credentials(p)
    @classmethod
    def tearDownClass(cls):cls.tmp.cleanup()
    def setUp(self):
        self.work=tempfile.TemporaryDirectory();p=Path(self.work.name)
        self.sender=p/"sender";self.receiver=p/"receiver";self.sender.mkdir(mode=0o700);self.receiver.mkdir(mode=0o700)
        self.src=self.sender/"producer.jsonl";self.local=self.sender/"collector.sqlite";self.remote=self.receiver/"inbox.sqlite"
        self.events=[event(),event("RECOVERED")]
        with self.src.open("wb") as f:
            for e in self.events:f.write(json.dumps({**e,"private":"never persist"}).encode()+b"\n")
            f.flush();os.fsync(f.fileno())
        db=connect(self.local)
        try:self.assertEqual(collect(db,"producer",self.src)["accepted"],2)
        finally:db.close()
        self.proc=None;self.port=0
    def tearDown(self):
        self.stop();self.work.cleanup()
    def start(self,mode="normal"):
        self.proc=subprocess.Popen([sys.executable,"-c",CHILD,str(self.remote),str(self.ca),str(self.p/"server.pem"),str(self.p/"server.key"),self.pin,str(self.port),mode],cwd=ROOT,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
        ready,_,_=select.select([self.proc.stdout],[],[],10)
        self.assertTrue(ready,"receiver did not start")
        line=self.proc.stdout.readline().strip()
        self.assertTrue(line, self.proc.stderr.read() if self.proc.poll() is not None else "empty")
        addr=int(line)
        if self.port:self.assertEqual(addr,self.port)
        self.port=addr
    def stop(self):
        if self.proc:
            if self.proc.poll() is None:self.proc.kill()
            self.proc.wait(timeout=5);self.proc.stdout.close();self.proc.stderr.close();self.proc=None
    def rows(self,db,query):
        with sqlite3.connect(db) as c:return c.execute(query).fetchall()
    def run_relay(self,name="client",origin=None,source="site-a"):
        return relay_once(self.local,origin or f"https://127.0.0.1:{self.port}",self.ca,self.p/(name+".pem"),self.p/(name+".key"),source)
    def test_receiver_crash_after_commit_before_ack_and_restart(self):
        self.start("crash")
        with self.assertRaises((OSError,http.client.HTTPException)):self.run_relay()
        self.assertEqual(self.proc.wait(timeout=5),23)
        self.assertEqual(self.rows(self.remote,"SELECT count(*) FROM inbound_events"),[(1,)])
        self.assertEqual(self.rows(self.remote,"SELECT count(*) FROM inbound_alert_intents"),[(1,)])
        self.assertEqual(self.rows(self.local,"SELECT count(*) FROM relay_acks"),[(0,)])
        args=(self.local,f"https://127.0.0.1:{self.port}",self.ca,self.p/"client.pem","site-a")
        self.assertEqual(relay_status(*args)["pending_failure_categories"],{"CONNECTION":1})
        self.stop()
        with self.assertRaises(OSError):self.run_relay()
        self.assertEqual(self.rows(self.local,"SELECT count(*) FROM events"),[(2,)])
        self.start()
        self.assertEqual(self.run_relay(),2);self.assertEqual(self.run_relay(),0)
        self.assertEqual(self.rows(self.remote,"SELECT count(*) FROM inbound_events"),[(2,)])
        self.assertEqual(self.rows(self.remote,"SELECT status,count(*) FROM inbound_alert_intents GROUP BY status"),[("PENDING",1)])
        self.assertEqual(self.rows(self.local,"SELECT count(*) FROM relay_acks"),[(2,)])
        self.assertEqual(relay_status(*args),{"events":2,"acknowledged":2,"pending":0,"pending_failure_categories":{},"local_alert_intents_pending":1})
        self.assertEqual(self.rows(self.local,"SELECT attempts FROM relay_failures"),[(2,)])
        self.assertTrue(all("private" not in x[0] for x in self.rows(self.remote,"SELECT payload FROM inbound_events")))
    def test_unauthorized_client_wrong_host_wrong_source(self):
        self.start()
        with self.assertRaises(ValueError):self.run_relay(name="other")
        with self.assertRaises(ssl.SSLCertVerificationError):self.run_relay(origin=f"https://localhost:{self.port}")
        with self.assertRaises(ValueError):self.run_relay(source="site-b")
        self.assertEqual(self.rows(self.remote,"SELECT count(*) FROM inbound_events"),[(0,)])
        self.assertEqual(self.run_relay(),2)
    def test_wrong_ack_never_marked_sent_and_replay(self):
        self.start("wrong")
        with self.assertRaises(ValueError):self.run_relay()
        self.assertEqual(self.rows(self.local,"SELECT count(*) FROM relay_acks"),[(0,)])
        self.assertEqual(self.rows(self.remote,"SELECT count(*) FROM inbound_events"),[(1,)])
        self.stop();self.start()
        self.assertEqual(self.run_relay(),2)
        self.assertEqual(self.rows(self.remote,"SELECT count(*) FROM inbound_events"),[(2,)])
    def test_archive_only_closed_collected_exact_remote_acked_segment_no_deletion(self):
        spool=self.sender/"spool";out=self.sender/"archive";spool.mkdir(mode=0o700);out.mkdir(mode=0o700)
        seg="worker-"+str(uuid.uuid4())+".jsonl";path=spool/seg
        new=event();raw=json.dumps(new).encode()+b"\n";path.write_bytes(raw);path.chmod(0o600)
        seal=spool/(seg+".seal.json")
        self.start();origin=f"https://127.0.0.1:{self.port}"
        args=(spool,seg,out,self.local,origin,self.ca,self.p/"client.pem","site-a")
        with self.assertRaises(FileNotFoundError):archive_segment(*args)
        seal.write_text(json.dumps({"version":1,"segment":seg,"bytes":len(raw),"events":1,"sha256":digest(raw)}));seal.chmod(0o600)
        with self.assertRaises(ValueError):archive_segment(*args)
        db=connect(self.local)
        try:collect(db,path.stem,path,strict=True)
        finally:db.close()
        with self.assertRaises(ValueError):archive_segment(*args)
        self.assertEqual(self.run_relay(),3)
        archived=archive_segment(*args);self.assertEqual(archived["status"],"ARCHIVED")
        self.assertFalse(archived["deletion_authorized"]);self.assertEqual(archive_segment(*args)["status"],"ALREADY_ARCHIVED")
        copy=out/path.stem/seg;self.assertEqual(copy.read_bytes(),raw)
        self.assertEqual(path.read_bytes(),raw);self.assertTrue(seal.is_file())
        self.assertEqual(self.rows(self.local,"SELECT count(*) FROM events"),[(3,)])
        wrong=(spool,seg,out,self.local,origin,self.ca,self.p/"other.pem","site-a")
        with self.assertRaises(ValueError):archive_segment(*wrong)
        path.write_bytes(raw+b"x")
        with self.assertRaises(ValueError):archive_segment(*args)
        self.assertEqual(copy.read_bytes(),raw)
        path.write_bytes(raw)
        copy.write_bytes(b"tampered")
        with self.assertRaises(ValueError):archive_segment(*args)
    def test_conflicting_ID_and_extra_fields_refused(self):
        self.start();self.assertEqual(self.run_relay(),2)
        ctx=secure_context(self.ca,self.p/"client.pem",self.p/"client.key")
        origin=f"https://127.0.0.1:{self.port}"
        with self.assertRaises(ValueError):send(origin,ctx,"site-a",{**self.events[0],"durationMs":11})
        with self.assertRaises(ValueError):send(origin,ctx,"site-a",{**self.events[0],"private":"not exported"})
        self.assertEqual(self.rows(self.remote,"SELECT count(*) FROM inbound_events"),[(2,)])
        self.assertEqual(self.rows(self.remote,"SELECT count(*) FROM inbound_alert_intents"),[(1,)])
if __name__=="__main__":unittest.main(verbosity=2)
