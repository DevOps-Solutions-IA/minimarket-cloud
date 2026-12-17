import contextlib, io, json, os, shutil, subprocess, tempfile, unittest
from pathlib import Path
from scripts import orchestrator as o
SOURCE=Path(__file__).resolve().parents[1]
class OrchestratorTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory(); self.base=Path(self.tmp.name)
        self.root=self.base/"repo"; self.root.mkdir()
        for name in (*o.POLICY,"governance/phase-contracts.json","memory/ACTUAL.json"):
            p=self.root/name; p.parent.mkdir(parents=True,exist_ok=True); shutil.copy2(SOURCE/name,p)
        self.g("init","-b",o.BRANCH); self.g("config","user.name","Fixture"); self.g("config","user.email","fixture@example.invalid")
        self.g("add","."); self.g("commit","-m","fixture")
        self.folder=self.base/"private"; self.groups=o.plan(self.root)[:2]; self.calls=[]
    def tearDown(self): self.tmp.cleanup()
    def g(self,*a): return o.git(self.root,*a)
    def state(self): return o.read(self.folder/"state.json")
    def runner(self,statuses,used=10,code=0,commit=True):
        def run(root,sel,prompt,folder,timeout):
            self.calls.append(sel); status=statuses.pop(0)
            if commit:
                p=root/"memory/ACTUAL.json"; data=json.loads(p.read_text()); data["fixture_progress"]=len(self.calls); p.write_text(json.dumps(data,indent=2)+"\n")
                (root/"work.txt").write_text(str(len(self.calls)))
            log=folder/"events.jsonl"; log.write_text(json.dumps({"type":"turn.completed","usage":{"input_tokens":used,"cached_input_tokens":0,"output_tokens":1}})+"\n")
            out=folder/"result.json"; out.write_text(json.dumps({"status":status,"summary":"fixture, not real certification","blockers":["fixture dependency"] if status=="blocked" else [],"evidence":["fixture test"]}))
            return code,o.usage(log),out
        return run
    def go(self,runner,limit=10,budget=100):
        with contextlib.redirect_stdout(io.StringIO()): o.execute(self.root,self.groups,self.folder,limit,budget,60,runner,lambda _:None)
    def test_full_plan(self):
        self.assertEqual(sum(len(g["contracts"]) for g in o.plan(self.root)),23)
    def test_budget_and_resume(self):
        self.go(self.runner(["implementation_ready"],used=20),budget=10)
        self.assertEqual(len(self.calls),1)
        self.go(self.runner(["implementation_ready"]))
        self.assertEqual(len(self.calls),2)
        self.go(self.runner([])); self.assertEqual(len(self.calls),2)
    def test_call_limit(self):
        self.go(self.runner(["implementation_ready"]),limit=1); self.assertEqual(len(self.calls),1)
    def test_escalate(self):
        self.go(self.runner(["retryable","implementation_ready","implementation_ready"]))
        self.assertEqual([x["effort"] for x in self.calls],["medium","high","high"])
    def test_no_infinite_retry(self):
        self.go(self.runner(["retryable","retryable"]))
        self.assertEqual(len(self.calls),2); self.go(self.runner([])); self.assertEqual(len(self.calls),2)
    def test_block_and_reconcile(self):
        self.go(self.runner(["blocked"])); self.go(self.runner([]))
        self.assertEqual(len(self.calls),1)
        with contextlib.redirect_stdout(io.StringIO()): o.reconcile(self.root,self.folder,"fixture resolved")
        self.go(self.runner(["implementation_ready","implementation_ready"])); self.assertEqual(len(self.calls),3)
        self.assertEqual(len(self.state()["reconciliations"]),1)
    def test_failed_cli_is_not_retried(self):
        with self.assertRaisesRegex(RuntimeError,"CLI failed"): self.go(self.runner(["retryable"],code=1))
        self.assertIsNotNone(self.state()["in_flight"])
        with self.assertRaisesRegex(RuntimeError,"interrupted"): self.go(self.runner([]))
    def test_ready_without_commit_rejected(self):
        with self.assertRaisesRegex(RuntimeError,"updated project memory"): self.go(self.runner(["implementation_ready"],commit=False))
    def test_unknown_usage(self):
        run=self.runner(["implementation_ready"])
        def no_usage(*a):
            code,_,out=run(*a); return code,{},out
        self.go(no_usage); self.assertEqual(len(self.calls),1)
    def test_dirty_tree_stops(self):
        self.go(self.runner(["implementation_ready"]),limit=1)
        (self.root/"untracked").write_text("fixture")
        with self.assertRaisesRegex(RuntimeError,"working tree"): self.go(self.runner([]))
    def test_usage(self):
        p=self.base/"events"; p.write_text('not JSON\n'+json.dumps({"type":"turn.completed","usage":{"input_tokens":100,"cached_input_tokens":80,"output_tokens":20,"reasoning_output_tokens":5}})+'\n')
        self.assertEqual(o.counted(o.usage(p)),40)
        self.assertIsNone(o.counted(o.usage(self.base/"missing")))
    def test_local_commit_and_no_publication(self):
        before=self.g("rev-parse","HEAD")
        self.go(self.runner(["implementation_ready"]),limit=1)
        self.assertNotEqual(before,self.g("rev-parse","HEAD"))
        self.assertEqual(self.g("status","--porcelain"),"")
        self.assertEqual(self.g("remote"),"")
    def test_secret_marker_rejected(self):
        run=self.runner(["implementation_ready"])
        def bad(*a):
            code,u,out=run(*a); (self.root/"untracked.txt").write_text("AK"+"IA"+"A"*16); return code,u,out
        with self.assertRaisesRegex(RuntimeError,"secret marker"): self.go(bad)
        self.assertIsNotNone(self.state()["in_flight"])
    def test_policy_change_rejected(self):
        run=self.runner(["implementation_ready"])
        def bad(*a):
            code,u,out=run(*a); p=self.root/"AGENTS.md"; p.write_text(p.read_text()+"\nfixture"); return code,u,out
        with self.assertRaisesRegex(RuntimeError,"protected policy"): self.go(bad)
    def test_false_phase_go_rejected(self):
        run=self.runner(["implementation_ready"])
        def bad(*a):
            code,u,out=run(*a); p=self.root/"memory/ACTUAL.json"; data=json.loads(p.read_text()); data["decision"]="GO"; p.write_text(json.dumps(data)); return code,u,out
        with self.assertRaisesRegex(RuntimeError,"phase gate"): self.go(bad)
    def test_provider_limit_no_fallback(self):
        run=self.runner(["retryable"],code=1,commit=False)
        def quota(*a):
            code,u,out=run(*a)
            (out.parent/"events.jsonl").write_text(json.dumps({"type":"error","message":"You've hit your usage limit"})+"\n")
            return code,{},out
        with self.assertRaisesRegex(RuntimeError,"provider usage limit"): self.go(quota)
        self.assertEqual(self.state()["quota_hold"]["reason"],"PROVIDER_LIMIT")
        with self.assertRaisesRegex(RuntimeError,"provider usage limit"): self.go(self.runner([]))
        with self.assertRaisesRegex(RuntimeError,"confirm restored entitlement"): o.reconcile(self.root,self.folder,"not restored")
        self.assertEqual(len(self.calls),1)
    def test_older_model_first(self):
        self.assertEqual(o.choice(self.groups[0],0)["model"],"gpt-6.2-astra")
        self.assertEqual(o.choice(self.groups[0],1)["model"],"gpt-6.2-astra")
        self.assertEqual(o.choice(self.groups[1],1)["model"],"gpt-6.3-astra")
    def test_private_state(self):
        self.folder.mkdir(mode=0o755)
        self.folder.chmod(0o755)  # Exercise rejection independently of the parent umask.
        with self.assertRaisesRegex(RuntimeError,"private"): self.go(self.runner([]))
if __name__=="__main__": unittest.main()
