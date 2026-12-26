#!/usr/bin/env python3
"""Deterministic OS packages and ELF file inventory from the runtime filesystem.
Reads a Docker export stream; never extracts or executes image content.
"""
import hashlib,json,re,sys,tarfile
from urllib.parse import quote

PACKAGE=re.compile(r"[a-z0-9][a-z0-9+.-]*\Z")
ARCH=re.compile(r"[a-z0-9][a-z0-9-]*\Z")
MAX_STATUS=50_000_000

def package_fields(paragraph):
    fields={}
    for line in paragraph.splitlines():
        if line and not line[0].isspace() and ": " in line:
            k,v=line.split(": ",1)
            if k in fields:raise ValueError("duplicate package field")
            fields[k]=v
    return fields

def packages(status,fragments=None):
    if (status is None)==(not fragments):raise ValueError("missing or ambiguous dpkg metadata")
    found={}
    if fragments:
        records=[]
        for filename,record in sorted(fragments.items()):
            paragraphs=[p for p in record.split("\n\n") if p.strip()]
            if len(paragraphs)!=1:raise ValueError("invalid dpkg status fragment")
            fields=package_fields(paragraphs[0])
            # Distroless status.d records describe installed packages and omit Status.
            if fields.get("Status","install ok installed")!="install ok installed":
                raise ValueError("non-installed package in status fragment")
            if filename not in (fields.get("Package"),str(fields.get("Package"))+":"+str(fields.get("Architecture"))):
                raise ValueError("status fragment/package mismatch")
            records.append(fields)
    else:
        records=[package_fields(p) for p in status.split("\n\n") if p.strip()]
        records=[f for f in records if f.get("Status")=="install ok installed"]
    for fields in records:
        name,version,arch=(fields.get(k) for k in ("Package","Version","Architecture"))
        if not isinstance(name,str) or not PACKAGE.fullmatch(name) or not isinstance(arch,str) or not ARCH.fullmatch(arch) or not isinstance(version,str) or not version.strip():
            raise ValueError("invalid installed package record")
        key=(name,arch)
        if key in found: raise ValueError("duplicate installed package")
        found[key]={"type":"library","name":name,"version":version,
                    "bom-ref":"dpkg:"+name+":"+arch,"purl":"pkg:deb/debian/"+quote(name,safe="")+"@"+quote(version,safe="")+"?arch="+quote(arch,safe=""),
                    "properties":[{"name":"minimarket:architecture","value":arch}]}
    if not found: raise ValueError("no installed dpkg packages")
    return [found[k] for k in sorted(found)]

def inventory(stream,image):
    status=None;fragments={};status_bytes=0;native={};aliases=[]
    with tarfile.open(fileobj=stream,mode="r|*") as tar:
        for member in tar:
            name=member.name
            if name.startswith("./"):name=name[2:]
            fragment=name.removeprefix("var/lib/dpkg/status.d/") if name.startswith("var/lib/dpkg/status.d/") else None
            if name=="var/lib/dpkg/status" or (fragment is not None and fragment and not fragment.endswith(".md5sums")):
                if not member.isfile() or (fragment is not None and "/" in fragment):raise ValueError("invalid dpkg metadata path")
                status_bytes+=member.size
                if status_bytes>MAX_STATUS:raise ValueError("oversized dpkg metadata")
                with tar.extractfile(member) as record:text=record.read().decode("utf-8")
                if fragment is None:
                    if status is not None:raise ValueError("duplicate dpkg status")
                    status=text
                else:
                    if fragment in fragments:raise ValueError("duplicate dpkg status fragment")
                    fragments[fragment]=text
                continue
            if member.islnk():
                aliases.append((name,member.linkname.removeprefix("./")));continue
            if not member.isfile():continue
            file=tar.extractfile(member)
            first=file.read(4)
            if first!=b"\x7fELF":continue
            h=hashlib.sha256(first)
            while chunk:=file.read(1024*1024):h.update(chunk)
            if name in native:raise ValueError("duplicate ELF path")
            native[name]={"type":"file","name":"/"+name,"bom-ref":"elf:/"+name,
                          "hashes":[{"alg":"SHA-256","content":h.hexdigest()}]}
    if not native:raise ValueError("missing ELF evidence")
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
    components=packages(status,fragments)+[known[k] for k in sorted(known)]
    return {"bomFormat":"CycloneDX","specVersion":"1.5","version":1,"metadata":{"component":{"type":"container","name":"minimarket-cloud-runtime","version":image,"bom-ref":"runtime"},
            "properties":[{"name":"minimarket:scope","value":"Installed dpkg status or status.d package records and final filesystem ELF regular files/hardlinks; no vulnerability or native dependency graph claim"}]},
            "components":components}
if __name__=="__main__":
    print(json.dumps(inventory(sys.stdin.buffer,sys.argv[1]),sort_keys=True,separators=(",",":")))
