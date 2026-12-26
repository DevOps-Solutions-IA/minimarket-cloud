#!/usr/bin/env python3
"""Read-only CLI preflight: never starts an agent or reads credentials."""
import json, shutil, subprocess, sys
from pathlib import Path
root=Path(__file__).resolve().parents[1]
def git(*args):
    return subprocess.check_output(["git","-C",str(root),*args],text=True).strip()
def main():
    p=json.loads((root/"governance/PROJECT.json").read_text())
    m=json.loads((root/"memory/ACTUAL.json").read_text())
    expected="https://github.com/"+p["repository"]+".git"
    if git("remote","get-url","origin")!=expected: raise SystemExit("NO_GO: unexpected origin")
    branch=git("branch","--show-current")
    if branch not in {"main","phase/f01-backend-infra","phase/f02-frontend-ux"}: raise SystemExit("NO_GO: unexpected branch")
    if branch=="phase/f02-frontend-ux" and m["phase_states"]["F01"]!="CLOSED_PASS": raise SystemExit("NO_GO: F02 locked")
    if git("status","--porcelain"): print("WARNING: working tree has changes; preserve and reconcile before coding")
    required=["git","gh","python3","node","pnpm","cargo","rustc","docker"]
    agents=["codex","claude","gemini"]
    missing=[x for x in required if not shutil.which(x)]
    print(json.dumps({"root":str(root),"branch":branch,"head":git("rev-parse","HEAD"),"active_phase":m["active_phase"],"checkpoint":m["last_checkpoint"],"tools":{x:bool(shutil.which(x)) for x in required+agents},"free_gib":round(shutil.disk_usage(root).free/2**30,1)},indent=2))
    if missing: raise SystemExit("NO_GO missing tools: "+", ".join(missing))
    if not any(shutil.which(x) for x in agents): raise SystemExit("NO_GO no CLI installed")
    if shutil.disk_usage(root).free<20*2**30: raise SystemExit("NO_GO less than 20 GiB free; ask owner")
    print("PASS local preflight only; credentials, runtime services and official CI require separate checks")
if __name__=="__main__": main()
