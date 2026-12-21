#!/usr/bin/env python3
"""Fail-closed severity gate on the exact admitted OCI, never publish raw findings."""
import argparse,collections,datetime,hashlib,json,os,shutil,subprocess,tempfile
from pathlib import Path
from oci_admission import VerifiedArchive,check,hash_stream

SCANNER="aquasec/trivy@sha256:62b1e65e8869bc4b4c6aa4fa2b21595256c7c2f6018a9d9ad61caf87187c1969"
SCANNER_ID="sha256:1105aaf5e7223aac9caeb251ff2ad4eb09d9f4d97ba4e5afde52e0f017f848aa"
VERSION="0.74.0"
SEVERITIES=("CRITICAL","HIGH","MEDIUM","LOW","UNKNOWN")
UTC=datetime.timezone.utc

def digest(path):
    with path.open("rb") as f:return hashlib.file_digest(f,"sha256").hexdigest()

def db_fresh(metadata,now):
    check(metadata.get("Version")==2,"unexpected Trivy database version")
    # ISO timestamps include timezone; reject expired, stale or future metadata.
    def when(k):
        v=datetime.datetime.fromisoformat(metadata[k].replace("Z","+00:00"))
        check(v.tzinfo is not None,"database timestamp needs timezone")
        return v
    updated,downloaded,next_update=(when(k) for k in ("UpdatedAt","DownloadedAt","NextUpdate"))
    skew=datetime.timedelta(minutes=5)
    check(updated<=downloaded+skew and downloaded<=now+skew and updated<=now+skew and now<next_update and now-updated<=datetime.timedelta(hours=48),"stale or invalid vulnerability database")

def summarize(report,identity):
    check(report.get("SchemaVersion")==2 and report.get("Trivy",{}).get("Version")==VERSION and report.get("ArtifactType")=="container_image","unexpected scanner report")
    m=report.get("Metadata",{})
    check(m.get("ImageID")==identity["config"] and m.get("DiffIDs")==[x["diff_id"] for x in identity["layers"]],"scanner report refers to another image")
    check(m.get("OS",{}).get("Family")=="debian","missing Debian OS identity")
    results=report.get("Results")
    check(isinstance(results,list) and results,"missing scanner results")
    total=collections.Counter({s:0 for s in SEVERITIES});fixable=collections.Counter({s:0 for s in SEVERITIES});secrets=0;scopes=[]
    for r in results:
        check(isinstance(r,dict),"invalid scanner result")
        packages=r.get("Packages",[]);vulnerabilities=r.get("Vulnerabilities",[]);findings=r.get("Secrets",[])
        check(all(isinstance(x,list) for x in (packages,vulnerabilities,findings)),"invalid scanner findings")
        group=collections.Counter({s:0 for s in SEVERITIES})
        for v in vulnerabilities:
            check(isinstance(v,dict) and v.get("Severity") in SEVERITIES and isinstance(v.get("VulnerabilityID"),str) and isinstance(v.get("PkgName"),str),"malformed vulnerability")
            sev=v["Severity"];group[sev]+=1;total[sev]+=1
            fixable[sev]+=bool(v.get("FixedVersion"))
        secrets+=len(findings)
        scopes.append({"class":r.get("Class"),"type":r.get("Type"),"packages":len(packages),"severity":dict(group),"secret_findings":len(findings)})
    check(any(x["class"]=="os-pkgs" and x["type"]=="debian" and x["packages"]>0 for x in scopes),"missing installed OS package scan")
    check(any(x["class"]=="lang-pkgs" and x["type"]=="node-pkg" and x["packages"]>0 for x in scopes),"missing Node package scan")
    return {"counts":dict(total),"fix_available":dict(fixable),"secrets_detected":secrets,"scopes":scopes,"decision":"PASS" if not (total["HIGH"] or total["CRITICAL"] or secrets) else "FAIL"}

def copy_layout(archive,layout):
    """Copy only admitted regular members from the already opened verified archive."""
    archive.unchanged()
    for name,member in sorted(archive.members.items()):
        dest=layout/name;dest.parent.mkdir(parents=True,exist_ok=True)
        with archive.tar.extractfile(member) as src,dest.open("xb") as out:
            shutil.copyfileobj(src,out,1024*1024)
        if name.startswith("blobs/sha256/"):
            with dest.open("rb") as f:actual,size=hash_stream(f)
            check(actual=="sha256:"+dest.name and size==member.size,"scanner input blob mismatch")
    archive.unchanged()

def main():
    p=argparse.ArgumentParser();p.add_argument("archive",type=Path);p.add_argument("--admission",type=Path,required=True);p.add_argument("--cache",type=Path,required=True);p.add_argument("--output",type=Path,required=True);p.add_argument("--update-db",action="store_true")
    a=p.parse_args();os.umask(0o077)
    a.output.mkdir();out=a.output.resolve();private=out/"private";private.mkdir()
    a.cache.mkdir(parents=True,exist_ok=True);cache=a.cache.resolve()
    identity=json.loads(a.admission.read_text());check(identity.get("digest_admitted") is True,"no exact runtime admission")
    with VerifiedArchive(a.archive,identity["manifest"]) as archive:
        for k,v in archive.report().items():check(identity.get(k)==v,"admission metadata mismatch: "+k)
        check(identity.get("runtime_image_id")==archive.config_digest and identity.get("runtime_rootfs")==archive.diff_ids,"admission runtime mismatch")
        with tempfile.TemporaryDirectory(prefix="scan-",dir=private) as tmpname:
            tmp=Path(tmpname);layout=tmp/"layout";layout.mkdir();scratch=tmp/"scratch";scratch.mkdir()
            copy_layout(archive,layout)
            if subprocess.run(["docker","image","inspect",SCANNER],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL).returncode:
                subprocess.run(["docker","pull","--platform","linux/amd64",SCANNER],check=True,timeout=240)
            image=json.loads(subprocess.check_output(["docker","image","inspect",SCANNER]))[0]
            check(image["Id"]==SCANNER_ID and SCANNER in image["RepoDigests"],"scanner image identity mismatch")
            common=["docker","run","--rm","--pull=never","--read-only","--cap-drop","ALL","--security-opt","no-new-privileges","--user",str(os.getuid())+":"+str(os.getgid()),"--memory","1536m","--cpus","1","-e","TMPDIR=/scan-tmp","-v",str(scratch)+":/scan-tmp","-v",str(cache)+":/cache"]
            if a.update_db:
                with (private/"database-download.log").open("x") as log:
                    subprocess.run(common+[SCANNER,"--cache-dir","/cache","image","--download-db-only","--no-progress"],stdout=log,stderr=subprocess.STDOUT,check=True,timeout=300)
            meta=cache/"db"/"metadata.json";db=cache/"db"/"trivy.db";metadata=json.loads(meta.read_text())
            db_fresh(metadata,datetime.datetime.now(UTC));db_sha=digest(db);meta_sha=digest(meta)
            check(db.stat().st_size>0,"empty database")
            with (private/"scan.log").open("x") as log:
                subprocess.run(common+["--network","none","-v",str(layout)+":/input:ro","-v",str(private)+":/out",SCANNER,"--cache-dir","/cache","image","--input","/input","--skip-db-update","--skip-java-db-update","--offline-scan","--scanners","vuln,secret","--list-all-pkgs","--format","json","--output","/out/report.json","--no-progress"],stdout=log,stderr=subprocess.STDOUT,check=True,timeout=240)
            check(digest(db)==db_sha and digest(meta)==meta_sha,"database mutated during scan")
            report_path=private/"report.json";result=summarize(json.loads(report_path.read_text()),identity)
            summary={"manifest":identity["manifest"],"config":identity["config"],"archive_sha256":identity["archive_sha256"],"scanner":SCANNER,"scanner_config":SCANNER_ID,"db":metadata,"db_sha256":db_sha,"db_metadata_sha256":meta_sha,"report_sha256":digest(report_path),"scope":"Exact OCI offline vuln/secret scan, no ignored findings; includes installed OS and Node scanner package records. No claim of absence of all risk.",**result}
            with (out/"summary.json").open("x") as f:json.dump(summary,f,indent=2);f.write("\n")
            print(json.dumps(summary))
            return 0 if result["decision"]=="PASS" else 1
if __name__=="__main__":raise SystemExit(main())
