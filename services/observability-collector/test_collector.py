import json,os,sqlite3,subprocess,sys,tempfile,unittest,uuid
from pathlib import Path
P=Path(__file__).with_name("collector.py")
def event(state="FAILED"):
    return {"event":"worker_incident","id":str(uuid.uuid4()),"instanceId":str(uuid.uuid4()),"worker":"cart_expiry","state":state,"category":"LOCK_TIMEOUT" if state=="FAILED" else "RECOVERED","durationMs":10,"private":"never persist"}
class CollectorTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.root=Path(self.tmp.name);self.src=self.root/"source.jsonl";self.db=self.root/"external.sqlite";self.src.touch()
    def tearDown(self):self.tmp.cleanup()
    def append(self,e):
        with self.src.open("ab") as f:f.write(json.dumps(e).encode()+b"\n");f.flush();os.fsync(f.fileno())
    def run_collector(self,identity="api-1",ok=True):
        r=subprocess.run([sys.executable,str(P),"--source-id",identity,"--source",str(self.src),"--db",str(self.db)],capture_output=True,text=True)
        self.assertEqual(r.returncode==0,ok,r.stderr);return json.loads(r.stdout) if ok else None
    def rows(self,sql):
        with sqlite3.connect(self.db) as c:return c.execute(sql).fetchall()
    def test_producer_death_replay_and_restart(self):
        e=event()
        p=subprocess.Popen([sys.executable,"-c","import os,sys,time;f=open(sys.argv[1],'ab');f.write(sys.argv[2].encode()+b'\\n');f.flush();os.fsync(f.fileno());print('ready',flush=True);time.sleep(60)",str(self.src),json.dumps(e)],stdout=subprocess.PIPE,text=True)
        try:self.assertEqual(p.stdout.readline().strip(),"ready");p.kill();p.wait(timeout=5)
        finally:
            if p.poll() is None:p.kill();p.wait(timeout=5)
            p.stdout.close()
        self.assertEqual(self.run_collector()["accepted"],1)
        self.append(e);self.append(event("RECOVERED"))
        self.assertEqual(self.run_collector()["replayed"],1)
        self.assertEqual(self.rows("SELECT count(*) FROM events"),[(2,)])
        self.assertEqual(self.rows("SELECT count(*) FROM alert_intents WHERE status='PENDING'"),[(1,)])
        self.assertTrue(all("private" not in row[0] for row in self.rows("SELECT payload FROM events")))
    def test_conflicting_replay_rolls_back_cursor_and_batch(self):
        e=event();self.append(e);offset=self.run_collector()["offset"]
        self.append(event());self.append({**e,"durationMs":11})
        self.run_collector(ok=False)
        self.assertEqual(self.rows("SELECT offset FROM cursors"),[(offset,)])
        self.assertEqual(self.rows("SELECT count(*) FROM events"),[(1,)])
    def test_partial_line_and_rotation(self):
        e=event()
        self.src.write_bytes(json.dumps(e).encode());self.assertEqual(self.run_collector()["accepted"],0)
        with self.src.open("ab") as f:f.write(b"\n")
        self.assertEqual(self.run_collector()["accepted"],1)
        self.src.rename(self.root/"prior.jsonl");self.src.touch();self.run_collector(ok=False)
        self.append(event());self.assertEqual(self.run_collector("api-2")["accepted"],1)
    def test_http_correlation_and_unrecognized(self):
        request=str(uuid.uuid4());self.append({"event":"http_request","requestId":request,"method":"GET","status":503,"durationMs":4.2,"url":"private"});self.append({"unrecognized":"ignored"})
        result=self.run_collector();self.assertEqual(result["ignored_total"],1)
        payload=json.loads(self.rows("SELECT payload FROM events")[0][0]);self.assertEqual(payload["requestId"],request);self.assertNotIn("url",payload)
if __name__=="__main__":unittest.main()
