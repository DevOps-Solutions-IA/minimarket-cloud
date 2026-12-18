#!/usr/bin/env python3
"""Deterministic OS packages and ELF file inventory from the runtime filesystem.
Reads a Docker export stream; never extracts or executes image content.
"""
import hashlib,json,sys,tarfile
from urllib.parse import quote

def packages(status):
    found={}
    for paragraph in status.split("\n\n"):
        fields={}
        for line in paragraph.splitlines():
            if line and not line[0].isspace() and ": " in line:
                k,v=line.split(": ",1);fields[k]=v
        if fields.get("Status")!="install ok installed":
            continue
        name,version,arch=(fields[k] for k in ("Package","Version","Architecture"))
        key=(name,arch)
        if key in found: raise ValueError("duplicate installed package")
        found[key]={"type":"library","name":name,"version":version,
                    "bom-ref":"dpkg:"+name+":"+arch,"purl":"pkg:deb/debian/"+quote(name,safe="")+"@"+quote(version,safe="")+"?arch="+quote(arch,safe=""),
                    "properties":[{"name":"minimarket:architecture","value":arch}]}
    if not found: raise ValueError("no installed dpkg packages")
    return [found[k] for k in sorted(found)]

def inventory(stream,image):
    status=None;native={};aliases=[]
    with tarfile.open(fileobj=stream,mode="r|*") as tar:
        for member in tar:
            name=member.name
            if name.startswith("./"):name=name[2:]
            if member.islnk():
                aliases.append((name,member.linkname.removeprefix("./")));continue
            if not member.isfile():continue
            file=tar.extractfile(member)
            if name=="var/lib/dpkg/status":
                if status is not None or member.size>50_000_000:raise ValueError("invalid dpkg status")
                status=file.read().decode("utf-8");continue
            first=file.read(4)
            if first!=b"\x7fELF":continue
            h=hashlib.sha256(first)
            while chunk:=file.read(1024*1024):h.update(chunk)
            if name in native:raise ValueError("duplicate ELF path")
            native[name]={"type":"file","name":"/"+name,"bom-ref":"elf:/"+name,
                          "hashes":[{"alg":"SHA-256","content":h.hexdigest()}]}
    if status is None or not native:raise ValueError("missing dpkg/ELF evidence")
    # Capture aliases for hard-linked ELF files without inventing duplicate hashes.
    known=dict(native)
    pending=aliases
    while pending:
        nxt=[];changed=False
        for name,target in pending:
            if target not in known:nxt.append((name,target));continue
            if name in known:raise ValueError("duplicate ELF alias")
            known[name]={"type":"file","name":"/"+name,"bom-ref":"elf:/"+name,
                         "hashes":known[target]["hashes"],"properties":[{"name":"minimarket:hardlink-target","value":"/"+target}]}
            changed=True
        if not changed:break
        pending=nxt
    components=packages(status)+[known[k] for k in sorted(known)]
    return {"bomFormat":"CycloneDX","specVersion":"1.5","version":1,"metadata":{"component":{"type":"container","name":"minimarket-cloud-runtime","version":image,"bom-ref":"runtime"},
            "properties":[{"name":"minimarket:scope","value":"Installed dpkg package records and final filesystem ELF regular files/hardlinks; no vulnerability or native dependency graph claim"}]},
            "components":components}
if __name__=="__main__":
    print(json.dumps(inventory(sys.stdin.buffer,sys.argv[1]),sort_keys=True,separators=(",",":")))
