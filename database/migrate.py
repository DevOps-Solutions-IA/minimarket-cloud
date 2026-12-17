#!/usr/bin/env python3
"""Canonical SQL runner. Uses psql environment; never takes a password argument.
No implicit baseline adoption: untracked existing schemas fail rather than be marked applied.
"""
import argparse, hashlib, re, subprocess
from pathlib import Path
ROOT=Path(__file__).resolve().parent
def script(through=None):
    files=sorted((ROOT/"migrations").glob("*.sql"))
    all_files=list(files)
    if not all_files: raise ValueError("no migrations")
    if through is not None:
        if not any(p.name==through for p in files): raise ValueError("unknown migration")
        files=[p for p in files if p.name<=through]
    parts=["\\set ON_ERROR_STOP on","SELECT pg_advisory_lock(1920261217);","CREATE SCHEMA IF NOT EXISTS retail_migration;","REVOKE ALL ON SCHEMA retail_migration FROM PUBLIC;","CREATE TABLE IF NOT EXISTS retail_migration.applied (name text PRIMARY KEY, sha256 text NOT NULL CHECK(sha256 ~ '^[0-9a-f]{64}$'), applied_at timestamptz NOT NULL DEFAULT clock_timestamp());"]
    names=",".join("'"+p.name+"'" for p in all_files if re.fullmatch(r"[0-9]{4}_[a-z0-9_]+[.]sql",p.name))
    if len(names.split(","))!=len(all_files): raise ValueError("invalid migration filename")
    expected="ARRAY["+names+"]::text[]"
    parts.append("DO $$ DECLARE actual text[]; expected text[]:="+expected+"; BEGIN SELECT COALESCE(array_agg(name ORDER BY name),ARRAY[]::text[]) INTO actual FROM retail_migration.applied; IF actual IS DISTINCT FROM expected[1:cardinality(actual)] THEN RAISE EXCEPTION 'MIGRATION_HISTORY_DIVERGED'; END IF; END $$;")
    for p in all_files:
        h=hashlib.sha256(p.read_bytes()).hexdigest()
        parts.append(f"DO $$ BEGIN IF EXISTS(SELECT 1 FROM retail_migration.applied WHERE name='{p.name}' AND sha256<>'{h}') THEN RAISE EXCEPTION 'MIGRATION_CHECKSUM_MISMATCH'; END IF; END $$;")
    for p in files:
        if not re.fullmatch(r"[0-9]{4}_[a-z0-9_]+\.sql",p.name): raise ValueError("invalid migration filename")
        raw=p.read_bytes(); body=raw.decode()
        lines=body.splitlines()
        first=next(i for i,x in enumerate(lines) if x.strip() and not x.lstrip().startswith("--"))
        last=max(i for i,x in enumerate(lines) if x.strip())
        if lines[first].strip()!="BEGIN;" or lines[last].strip()!="COMMIT;": raise ValueError("migration must have one outer transaction")
        h=hashlib.sha256(raw).hexdigest()
        parts.extend([f"DO $$ BEGIN IF EXISTS(SELECT 1 FROM retail_migration.applied WHERE name='{p.name}' AND sha256<>'{h}') THEN RAISE EXCEPTION 'MIGRATION_CHECKSUM_MISMATCH'; END IF; END $$;",
            f"SELECT EXISTS(SELECT 1 FROM retail_migration.applied WHERE name='{p.name}') AS already \\gset",
            "\\if :already",f"\\echo verified {p.name}","\\else",
            "\n".join(lines[:last]),f"INSERT INTO retail_migration.applied(name,sha256) VALUES ('{p.name}','{h}');","COMMIT;","\\endif"])
    parts.append("SELECT pg_advisory_unlock(1920261217);")
    return "\n".join(parts)+"\n"
if __name__=="__main__":
    p=argparse.ArgumentParser();p.add_argument("--through"); p.add_argument("--emit",action="store_true")
    a=p.parse_args(); s=script(a.through)
    if a.emit: print(s,end="")
    else: subprocess.run(["psql","-X","-v","ON_ERROR_STOP=1"],input=s,text=True,check=True)
