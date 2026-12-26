import contextlib, io, json, shutil, subprocess, tempfile, unittest
from pathlib import Path
from unittest.mock import patch
from scripts import delegation as d
from scripts import orchestrator as o
ROOT=Path(__file__).resolve().parents[1]
class DelegationTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory(); self.base=Path(self.tmp.name)
        self.root=self.base/"repo"; self.root.mkdir(); self.j=self.base/"journal"; self.trees=self.base/"trees"
        for name in (*o.POLICY,"memory/ACTUAL.json"):
            p=self.root/name; p.parent.mkdir(parents=True,exist_ok=True); shutil.copy2(ROOT/name,p)
        (self.root/"memory/checkpoints").mkdir()
        (self.root/"memory/checkpoints/.keep").touch()
        self.g("init","-b",o.BRANCH); self.g("config","user.name","Fixture"); self.g("config","user.email","fixture@example.invalid")
        self.g("remote","add","origin",o.ORIGIN); self.g("add","."); self.g("commit","-m","fixture")
    def tearDown(self): self.tmp.cleanup()
    def g(self,*a): return o.git(self.root,*a)
    def state(self): return o.read(self.j/"state.json")
    def prep(self,tid="analytics-core"):
        with patch.object(d.shutil,"disk_usage",return_value=type("D",(),{"free":100*2**30})()):
            d.prepare(self.root,tid,self.j,self.trees)
        return self.trees/tid
    def fake_run(self,wt,sel,text,folder,timeout):
        for path in ("packages/domain/src/analytics.ts","packages/domain/tests/analytics.test.mjs"):
            p=wt/path;p.parent.mkdir(parents=True,exist_ok=True);p.write_text("// synthetic fixture only\n")
        return {"exit":0,"status":"SUCCESS","usage":{"total_tokens":5},"output_sha256":"fixture"}
    def run_ok(self,tid="analytics-core"):
        with patch.object(d,"agy_preflight",return_value={"remaining_fraction":1}),patch.object(d,"invoke_agy",side_effect=self.fake_run):
            d.run(self.root,tid,"antigravity",60,self.j)
    def test_profiles_and_quota(self):
        self.assertEqual(d.selection(self.root,d.task(self.root,"analytics-core"),"antigravity")["model"],"gemini-4-hydrogen-medium")
        x={"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":.75}]}]}}}
        self.assertEqual(d.quota_from_json(x)["remaining_fraction"],.75)
        with self.assertRaises(RuntimeError): d.quota_from_json({"status":"ERROR"})
    def test_disjoint_worktrees(self):
        a=self.prep(); b=self.prep("hardware-core")
        self.assertNotEqual(a,b); self.assertEqual(self.state()["delegations"]["analytics-core"]["status"],"READY")
        self.assertTrue(o.clean(self.root))
        with self.assertRaises(RuntimeError): self.prep()
    def test_scope_rejection(self):
        wt=self.prep(); (wt/"AGENTS.md").write_text("changed")
        with self.assertRaisesRegex(RuntimeError,"out-of-scope"): d.changes(wt,self.state()["head"],d.task(self.root,"analytics-core"))
    def test_provider_hold_and_no_retry(self):
        self.prep()
        with d.locked(self.root,self.j) as (s,sf):
            s["quota_hold"]={"reason":"PROVIDER_LIMIT"};o.atomic(sf,s)
        with self.assertRaisesRegex(RuntimeError,"Codex provider hold"): d.run(self.root,"analytics-core","codex",60,self.j)
    def test_quota_error_stops_and_preserves(self):
        self.prep()
        with patch.object(d,"agy_preflight",return_value={"remaining_fraction":1}),patch.object(d,"invoke_agy",return_value={"exit":1,"status":"PROVIDER_LIMIT","usage":None}):
            with self.assertRaisesRegex(RuntimeError,"worker stopped"): d.run(self.root,"analytics-core","antigravity",60,self.j)
        self.assertEqual(self.state()["delegations"]["analytics-core"]["status"],"BLOCKED")
        self.assertIn("antigravity",self.state()["provider_holds"])
        with self.assertRaises(RuntimeError): d.reassign(self.root,"analytics-core","antigravity","no",self.j)
    def test_parallel_provider_limit(self):
        self.prep();self.prep("hardware-core")
        with d.locked(self.root,self.j) as (s,sf):
            s["delegations"]["analytics-core"].update(status="RUNNING",provider="antigravity");o.atomic(sf,s)
        with self.assertRaisesRegex(RuntimeError,"parallel/provider limit"): d.run(self.root,"hardware-core","antigravity",60,self.j)
    def test_collect_exact_patch_and_partial(self):
        self.prep();self.run_ok();before=self.g("rev-parse","HEAD")
        with patch.object(d,"checks",return_value=[{"exit":0,"sha256":"fixture"}]):
            d.collect(self.root,"analytics-core",self.j)
        self.assertNotEqual(before,self.g("rev-parse","HEAD"))
        self.assertTrue(o.clean(self.root))
        self.assertEqual(self.state()["delegations"]["analytics-core"]["status"],"INTEGRATED")
        m=o.read(self.root/"memory/ACTUAL.json")
        self.assertEqual(m["decision"],"NO_GO")
        self.assertEqual(m["delegated_slices"]["analytics-core"]["status"],"PARTIAL")
    def test_reassignment_keeps_changes(self):
        wt=self.prep()
        with patch.object(d,"agy_preflight",return_value={"remaining_fraction":1}),patch.object(d,"invoke_agy",return_value={"exit":1,"status":"CLI_ERROR","usage":None}):
            with self.assertRaises(RuntimeError): d.run(self.root,"analytics-core","antigravity",60,self.j)
        p=wt/"packages/domain/src/analytics.ts";p.parent.mkdir(parents=True,exist_ok=True);p.write_text("// prior work\n")
        d.reassign(self.root,"analytics-core","codex","independent authorized provider",self.j)
        self.assertTrue(p.exists());self.assertEqual(self.state()["delegations"]["analytics-core"]["reassigned_to"],"codex")
    def test_usage_and_classification(self):
        self.assertEqual(d.classify_agy({"status":"ERROR","error":"quota exceeded"}),"PROVIDER_LIMIT")
        self.assertEqual(d.classify_agy({"status":"SUCCESS"}),"SUCCESS")
        self.assertEqual(d.usage_agy({"usage":{"total_tokens":10}})["total_tokens"],10)
        self.assertIsNone(d.usage_agy({})["input_tokens"])
    def test_no_duplicate_root_writer(self):
        self.prep()
        with self.assertRaisesRegex(RuntimeError,"delegated worktrees outstanding"):
            o.execute(self.root,[],self.j,1,100,60,lambda *a:None,lambda *a:None)
if __name__=="__main__": unittest.main()
