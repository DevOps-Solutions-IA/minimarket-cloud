import copy, hashlib, importlib.util, json, shutil, tempfile, unittest
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
spec=importlib.util.spec_from_file_location("verify",ROOT/"scripts/verify_governance.py")
v=importlib.util.module_from_spec(spec); spec.loader.exec_module(v)
class GovernanceTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory(); self.root=Path(self.tmp.name)/"repo"; self.root.mkdir(); [shutil.copytree(ROOT/name,self.root/name,ignore=shutil.ignore_patterns("__pycache__")) for name in ("governance","memory","evidence")]
    def tearDown(self): self.tmp.cleanup()
    def change(self,fn):
        p=self.root/"memory/ACTUAL.json"; s=json.loads(p.read_text()); fn(s); p.write_text(json.dumps(s))
    def manifest(self):
        p=self.root/"evidence/log.txt"; p.write_text("synthetic unit-test fixture only")
        rows=json.loads((self.root/"governance/phase-contracts.json").read_text())["phases"]["F01"]
        m={"phase":"F01","candidate_sha":"a"*40,"controls":[{"id":x["id"],"result":"PASS","exit_code":0,"runner":"unit-fixture","executed_at":"fixture","command":"fixture","evidence":[{"path":"evidence/log.txt","sha256":hashlib.sha256(p.read_bytes()).hexdigest()}]} for x in rows]}
        return m
    def check(self,m):
        p=self.root/"evidence/test.json"; p.write_text(json.dumps(m)); v.verify(self.root,p)
    def test_baseline(self): v.verify(self.root)
    def test_f02_lock(self):
        self.change(lambda s:s["phase_states"].update(F02="IN_PROGRESS")); self.assertRaises(ValueError,v.verify,self.root)
    def test_false_go(self):
        self.change(lambda s:s.update(decision="GO")); self.assertRaises(ValueError,v.verify,self.root)
    def test_complete_fixture(self): self.check(self.manifest())
    def test_missing_control(self):
        m=self.manifest(); m["controls"].pop(); self.assertRaises(ValueError,self.check,m)
    def test_failed_control(self):
        m=self.manifest(); m["controls"][0]["result"]="FAIL"; self.assertRaises(ValueError,self.check,m)
    def test_tampered_hash(self):
        m=self.manifest(); m["controls"][0]["evidence"][0]["sha256"]="0"*64; self.assertRaises(ValueError,self.check,m)
    def test_path_escape(self):
        m=self.manifest(); m["controls"][0]["evidence"][0]["path"]="../outside"; self.assertRaises(ValueError,self.check,m)
