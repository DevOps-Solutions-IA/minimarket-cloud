#!/usr/bin/env python3
"""Zero-token routing. Prints a recommendation; never launches an agent."""
import argparse, json, shlex
from pathlib import Path
ROOT="/home/wundah/minimarket-cloud"
TIERS=("local","economy","standard","complex","critical")
KINDS={"deterministic":0,"routine":1,"feature":2,"architecture":3,"critical":4}
HIGH_RISK={"auth","money","stock","migration","offline","recovery","release","security","concurrency","production","fiscal","hardware-integrity"}
CODEX=[None,("gpt-6-luna","low"),("gpt-6.2-sol","medium"),("gpt-6.2-astra","medium"),("gpt-6.2-astra","high")]
CLAUDE=[None,("haiku","low"),("sonnet","medium"),("sonnet","high"),("opus","xhigh")]
ANTIGRAVITY=[None,("gemini-4-hydrogen-low","low"),("gemini-4-hydrogen-medium","medium"),("gemini-4-hydrogen-high","high"),("gemini-4-hydrogen-high","high")]
GEMINI=[None,("flash","native"),("auto","native"),("pro","native"),("pro","native")]
def route(kind,risks=(),failures=0,agent="codex"):
    if kind not in KINDS or agent not in {"codex","claude","gemini","antigravity"} or failures<0: raise ValueError("invalid input")
    risks=set(risks)
    if risks-HIGH_RISK: raise ValueError("unknown risk")
    tier=KINDS[kind]
    if tier and risks: tier=max(tier,4)
    if tier and failures>=2: tier=max(tier,3)
    if tier and failures>=4: return {"action":"STOP_AND_DIAGNOSE","tier":TIERS[tier],"reason":"Repeated failure; preserve logs and inspect cause before another paid run"}
    if tier==0: return {"action":"LOCAL_TOOLS_ONLY","tier":"local"}
    model,effort={"codex":CODEX,"claude":CLAUDE,"gemini":GEMINI,"antigravity":ANTIGRAVITY}[agent][tier]
    if agent=="codex":
        cmd=["codex","-C",ROOT,"-m",model,"-c",f'model_reasoning_effort="{effort}"']
    elif agent=="claude": cmd=["claude","--model",model,"--effort",effort]
    elif agent=="antigravity": cmd=["agy","--sandbox","--mode","auto","--model",model]
    else: cmd=["gemini","--model",model]
    return {"action":"RECOMMEND_ONLY","tier":TIERS[tier],"agent":agent,"model":model,"effort":effort,"cwd":ROOT,"command":shlex.join(cmd),"context":"Read canonical entry once; current contract, relevant files and checkpoint; preserve full logs outside model context.","availability":"Verify model and account entitlement before invocation; never silently downgrade a critical task."}
def main():
    p=argparse.ArgumentParser()
    p.add_argument("--kind",required=True,choices=KINDS)
    p.add_argument("--risk",action="append",choices=sorted(HIGH_RISK),default=[])
    p.add_argument("--failures",type=int,default=0)
    p.add_argument("--agent",choices=["codex","claude","gemini","antigravity"],default="codex")
    a=p.parse_args()
    try: print(json.dumps(route(a.kind,a.risk,a.failures,a.agent),indent=2))
    except ValueError as e: p.error(str(e))
if __name__=="__main__": main()
