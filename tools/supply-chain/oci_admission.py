#!/usr/bin/env python3
"""Verify an uncompressed single-platform OCI tar and admit its exact digest locally.
Read-only ephemeral loopback registry; no external registry, signature or daemon reconfiguration.
"""
import argparse,gzip,hashlib,http.server,json,os,re,stat,subprocess,tarfile,threading
from pathlib import Path

SHA=re.compile(r"sha256:[0-9a-f]{64}\Z")
BLOB=re.compile(r"blobs/sha256/[0-9a-f]{64}\Z")
INDEX="application/vnd.oci.image.index.v1+json"
MANIFEST="application/vnd.oci.image.manifest.v1+json"
CONFIG="application/vnd.oci.image.config.v1+json"
LAYER="application/vnd.oci.image.layer.v1.tar+gzip"
REPO="minimarket-cloud/api"
MAX_META=2*1024*1024
MAX_DIFF=4*1024*1024*1024
CHUNK=1024*1024

def check(condition,message):
    if not condition:raise ValueError(message)
def hash_stream(stream,limit=None):
    h=hashlib.sha256();total=0
    while True:
        data=stream.read(CHUNK)
        if not data:break
        total+=len(data)
        check(limit is None or total<=limit,"uncompressed layer exceeds bound")
        h.update(data)
    return "sha256:"+h.hexdigest(),total
def descriptor(obj,media):
    check(isinstance(obj,dict) and obj.get("mediaType")==media and isinstance(obj.get("digest"),str) and SHA.fullmatch(obj["digest"]) and type(obj.get("size")) is int and obj["size"]>0 and not obj.get("urls") and "data" not in obj,"invalid descriptor")
    return obj["digest"],obj["size"]
class VerifiedArchive:
    def __init__(self,path,expected=None):
        self.file=os.fdopen(os.open(path,os.O_RDONLY|os.O_NOFOLLOW),"rb")
        try:
            st=os.fstat(self.file.fileno());check(stat.S_ISREG(st.st_mode),"archive must be regular file")
            self.fingerprint=(st.st_dev,st.st_ino,st.st_size,st.st_mtime_ns,st.st_ctime_ns)
            self.archive_sha,self.archive_bytes=hash_stream(self.file);self.file.seek(0)
            check(self.archive_bytes==st.st_size,"archive size changed")
            self.tar=tarfile.open(fileobj=self.file,mode="r:")
            self.members={}
            seen=set()
            for m in self.tar:
                check(m.name not in seen,"duplicate archive member");seen.add(m.name)
                if m.isdir():
                    check(m.name in ("blobs","blobs/sha256"),"unexpected archive directory")
                    continue
                check(m.isfile() and (m.name in ("index.json","oci-layout") or BLOB.fullmatch(m.name)),"unexpected archive member")
                check(m.offset_data+m.size<=st.st_size,"archive member beyond file")
                self.members[m.name]=m
            layout=self.read_json("oci-layout")
            check(layout=={"imageLayoutVersion":"1.0.0"},"invalid OCI layout")
            index=self.read_json("index.json")
            check(index.get("schemaVersion")==2 and index.get("mediaType")==INDEX and isinstance(index.get("manifests"),list) and len(index["manifests"])==1,"only single OCI image index is supported")
            ref=index["manifests"][0];check(ref.get("platform")=={"architecture":"amd64","os":"linux"},"unexpected target platform")
            md,ms=descriptor(ref,MANIFEST)
            if expected is not None:check(md==expected,"unexpected manifest identity")
            self.manifest_digest=md;self.manifest_member=self.verify_blob(md,ms)
            manifest=self.read_json(self.manifest_member.name)
            check(manifest.get("schemaVersion")==2 and manifest.get("mediaType")==MANIFEST and isinstance(manifest.get("layers"),list) and 1<=len(manifest["layers"])<=128,"invalid OCI manifest")
            cd,cs=descriptor(manifest.get("config"),CONFIG)
            self.config_digest=cd;cfg_member=self.verify_blob(cd,cs)
            cfg=self.read_json(cfg_member.name)
            check(cfg.get("os")=="linux" and cfg.get("architecture")=="amd64" and cfg.get("rootfs",{}).get("type")=="layers","config platform/rootfs mismatch")
            diff=cfg["rootfs"].get("diff_ids")
            check(isinstance(diff,list) and len(diff)==len(manifest["layers"]) and all(isinstance(d,str) and SHA.fullmatch(d) for d in diff),"invalid rootfs diff IDs")
            self.diff_ids=diff;self.config=cfg;self.blobs={cd:cfg_member};self.layers=[]
            for layer,uncompressed in zip(manifest["layers"],diff):
                ld,ls=descriptor(layer,LAYER);m=self.verify_blob(ld,ls)
                with self.tar.extractfile(m) as raw:
                    with gzip.GzipFile(fileobj=raw) as data:
                        actual,n=hash_stream(data,MAX_DIFF)
                check(actual==uncompressed,"uncompressed layer diff ID mismatch")
                self.blobs[ld]=m;self.layers.append({"digest":ld,"size":ls,"diff_id":actual,"uncompressed_bytes":n})
            expected_names={"index.json","oci-layout",self.manifest_member.name}|{m.name for m in self.blobs.values()}
            check(set(self.members)==expected_names,"unreferenced archive content")
            self.unchanged()
        except BaseException:
            self.close();raise
    def read_json(self,name):
        member=self.members.get(name);check(member is not None and 0<member.size<=MAX_META,"missing or oversized metadata")
        with self.tar.extractfile(member) as f:return json.load(f)
    def verify_blob(self,digest,size):
        name="blobs/sha256/"+digest[7:];m=self.members.get(name)
        check(m is not None and m.size==size,"blob missing or size mismatch")
        with self.tar.extractfile(m) as f:actual,n=hash_stream(f)
        check(actual==digest and n==size,"blob digest mismatch")
        return m
    def unchanged(self):
        st=os.fstat(self.file.fileno())
        check((st.st_dev,st.st_ino,st.st_size,st.st_mtime_ns,st.st_ctime_ns)==self.fingerprint,"archive changed after verification")
    def report(self):
        return {"archive_sha256":self.archive_sha,"archive_bytes":self.archive_bytes,"manifest":self.manifest_digest,"config":self.config_digest,"layers":self.layers,"platform":"linux/amd64","user":self.config.get("config",{}).get("User"),"source":"byte-verified OCI manifest/config/compressed blobs and uncompressed rootfs diff IDs"}
    def close(self):
        if hasattr(self,"tar"):self.tar.close()
        self.file.close()
    def __enter__(self):return self
    def __exit__(self,*args):self.close()

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version="HTTP/1.0"
    def log_message(self,*args):pass
    def handle_request(self,body):
        a=self.server.archive
        try:a.unchanged()
        except ValueError:self.send_error(503);return
        if self.path in ("/v2","/v2/"):
            self.send_response(200);self.send_header("Docker-Distribution-Api-Version","registry/2.0");self.send_header("Content-Type","application/json");self.send_header("Content-Length","2");self.end_headers()
            if body:self.wfile.write(b"{}")
            return
        prefix="/v2/"+REPO+"/"
        if self.path==prefix+"manifests/"+a.manifest_digest:
            member=a.manifest_member;digest=a.manifest_digest;media=MANIFEST
        elif self.path.startswith(prefix+"blobs/") and self.path[len(prefix+"blobs/"):] in a.blobs:
            digest=self.path[len(prefix+"blobs/"):];member=a.blobs[digest];media="application/octet-stream"
        else:self.send_error(404);return
        self.send_response(200);self.send_header("Docker-Distribution-Api-Version","registry/2.0");self.send_header("Docker-Content-Digest",digest)
        self.send_header("Content-Type",media);self.send_header("Content-Length",str(member.size));self.end_headers()
        if body:
            start=member.offset_data;remaining=member.size
            while remaining:
                data=os.pread(a.file.fileno(),min(CHUNK,remaining),start)
                if not data:raise OSError("archive truncated")
                self.wfile.write(data);start+=len(data);remaining-=len(data)
    def do_GET(self):self.handle_request(True)
    def do_HEAD(self):self.handle_request(False)
    def do_POST(self):self.send_error(405)
    do_PUT=do_PATCH=do_DELETE=do_POST
class Registry(http.server.ThreadingHTTPServer):
    daemon_threads=True
    request_queue_size=16
    def __init__(self,archive):
        self.archive=archive
        super().__init__(("127.0.0.1",0),Handler)
    def get_request(self):
        sock,addr=super().get_request();sock.settimeout(30);return sock,addr

def admit(archive):
    server=Registry(archive);thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
    reference=f"127.0.0.1:{server.server_address[1]}/{REPO}@{archive.manifest_digest}"
    try:
        subprocess.run(["docker","pull","--platform","linux/amd64",reference],check=True,timeout=300)
        data=json.loads(subprocess.check_output(["docker","image","inspect",reference],timeout=15))[0]
        check(data["Id"]==archive.config_digest and data["RootFS"]["Layers"]==archive.diff_ids and reference in data["RepoDigests"] and data["Architecture"]=="amd64" and data["Os"]=="linux","runtime identity mismatch")
        return {**archive.report(),"runtime_reference":reference,"runtime_image_id":data["Id"],"runtime_rootfs":data["RootFS"]["Layers"],"digest_admitted":True,"registry":"ephemeral read-only loopback; HTTP only, no external publication or signing"}
    finally:server.shutdown();server.server_close();thread.join(timeout=5)
def main():
    p=argparse.ArgumentParser();p.add_argument("mode",choices=("verify","admit"));p.add_argument("archive",type=Path);p.add_argument("--manifest");p.add_argument("--output",type=Path)
    a=p.parse_args()
    with VerifiedArchive(a.archive,a.manifest) as archive:
        result=admit(archive) if a.mode=="admit" else archive.report()
    if a.output:
        with a.output.open("x") as f:json.dump(result,f,indent=2);f.write("\n")
    print(json.dumps(result))
if __name__=="__main__":main()
