#!/usr/bin/env python3
"""Preflight offline. Never claims official certification."""
import argparse, hashlib, json, re, sys
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
SHA=re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")
STATES={"NOT_STARTED","BLOCKED","IN_PROGRESS","LOCAL_PASS","CI_PASS","REVIEW_PASS","MERGED_PENDING_CERT","CLOSED_PASS","FAIL"}
def read(path):
    with path.open(encoding="utf-8") as f: return json.load(f)
def require(ok,msg):
    if not ok: raise ValueError(msg)
def digest(path):
    h=hashlib.sha256()
    with path.open("rb") as f:
        for b in iter(lambda:f.read(1024*1024),b""): h.update(b)
    return h.hexdigest()
def verify(root, manifest=None):
    project=read(root/"governance/PROJECT.json"); state=read(root/"memory/ACTUAL.json"); contracts=read(root/"governance/phase-contracts.json")["phases"]
    require(project["phase_order"]==["F01","F02"] and set(contracts)=={"F01","F02"},"invalid phase order")
    require(project["roles"]==["ADMIN","CASHIER"],"invalid roles")
    ps=state["phase_states"]; require(set(ps)==set(contracts) and all(s in STATES for s in ps.values()),"invalid phase states")
    require(state["active_phase"] in contracts,"invalid active phase")
    require(ps["F01"]=="CLOSED_PASS" or (ps["F02"]=="BLOCKED" and state["active_phase"]=="F01"),"F02 locked")
    require(state["decision"] in {"GO","NO_GO"},"invalid decision")
    if state["decision"]=="GO":
        require(ps[state["active_phase"]]=="CLOSED_PASS" and not state["blockers"],"GO without closed phase")
    if "CLOSED_PASS" in ps.values():
        require(isinstance(state["certified_main_sha"],str) and SHA.fullmatch(state["certified_main_sha"]),"missing certified SHA")
        require(bool(state["last_checkpoint"]),"missing checkpoint reference")
    for phase,rows in contracts.items():
        ids=[x["id"] for x in rows]; require(ids and len(ids)==len(set(ids)),f"duplicate/empty controls: {phase}")
    if manifest is None: return
    m=read(manifest); phase=m["phase"]; require(phase in contracts,"unknown evidence phase")
    require(isinstance(m["candidate_sha"],str) and SHA.fullmatch(m["candidate_sha"]),"invalid candidate SHA")
    rows=m["controls"]; ids=[x["id"] for x in rows]
    require(len(ids)==len(set(ids)) and set(ids)=={x["id"] for x in contracts[phase]},"missing, duplicate or unknown controls")
    for row in rows:
        require(row["result"]=="PASS" and type(row.get("exit_code")) is int and row["exit_code"]==0,f"non-PASS: {row['id']}")
        require(all(isinstance(row.get(k),str) and row[k].strip() for k in ("runner","executed_at","command")),"missing execution metadata")
        require(bool(row["evidence"]),"missing evidence")
        for item in row["evidence"]:
            rel=Path(item["path"]); require(not rel.is_absolute() and ".." not in rel.parts,"unsafe evidence path")
            path=(root/rel).resolve(); require(path.is_relative_to(root.resolve()) and path.is_file(),"evidence missing/outside root")
            require(digest(path)==item["sha256"],"evidence hash mismatch")
if __name__=="__main__":
    parser=argparse.ArgumentParser(); parser.add_argument("--manifest",type=Path); args=parser.parse_args()
    try: verify(ROOT,args.manifest)
    except (OSError,ValueError,KeyError,TypeError,AttributeError) as exc:
        print(f"NO_GO structural: {exc}",file=sys.stderr); sys.exit(2)
    print("PASS structural only; official phase certification NOT established")
