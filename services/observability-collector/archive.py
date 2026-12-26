#!/usr/bin/env python3
"""Explicit verified copy of a closed, collected, remotely ACKed incident segment.
Never purges source, collector, inbox or archive data; no retention period inferred.
"""
import argparse, hashlib, json, os, sqlite3, stat, tempfile
from pathlib import Path
from collector import UUID
from relay import canonical, digest, destination_identity, private_db, validated
MAX_SEGMENT=64*1024*1024
def private_directory(path):
    st=path.lstat()
    if not stat.S_ISDIR(st.st_mode) or st.st_uid!=os.getuid() or st.st_mode&0o077:
        raise ValueError("private owned directory required")
def read_private(path,limit):
    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW)
    with os.fdopen(fd,"rb") as f:
        st=os.fstat(f.fileno())
        if not stat.S_ISREG(st.st_mode) or st.st_uid!=os.getuid() or st.st_mode&0o077 or st.st_size>limit:
            raise ValueError("invalid private file")
        raw=f.read(limit+1)
        if len(raw)!=st.st_size or len(raw)>limit:
            raise ValueError("file changed or size limit")
        return raw,st
def write_private(path,data):
    fd=os.open(path,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600)
    with os.fdopen(fd,"wb") as f:
        f.write(data);f.flush();os.fsync(f.fileno())
def sync_directory(path):
    fd=os.open(path,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
    try:os.fsync(fd)
    finally:os.close(fd)
def archive_segment(spool,segment,archive,db_path,origin,ca,cert,source):
    os.umask(0o077)
    private_directory(spool);private_directory(archive);private_db(db_path,existing=True)
    if archive.resolve()==spool.resolve() or spool.resolve() in archive.resolve().parents or archive.resolve() in spool.resolve().parents:
        raise ValueError("archive and spool must be separate directories")
    if not isinstance(segment,str) or not segment.startswith("worker-") or not segment.endswith(".jsonl") or not UUID.fullmatch(segment[len("worker-"):-len(".jsonl")]):
        raise ValueError("invalid segment identity")
    raw,st=read_private(spool/segment,MAX_SEGMENT)
    seal_raw,_=read_private(spool/(segment+".seal.json"),4096)
    seal=json.loads(seal_raw)
    lines=raw.splitlines(keepends=True)
    if any(not line.endswith(b"\n") for line in lines):
        raise ValueError("partial segment")
    want={"version":1,"segment":segment,"bytes":len(raw),"events":len(lines),"sha256":digest(raw)}
    if seal!=want:raise ValueError("segment seal mismatch")
    destination=destination_identity(origin,ca,cert,source)
    source_id=segment.removesuffix(".jsonl")
    db=sqlite3.connect(db_path.resolve().as_uri()+"?mode=ro",uri=True,timeout=5)
    try:
        db.execute("BEGIN")
        cursor=db.execute("SELECT device,inode,offset,ignored FROM cursors WHERE source=?",(source_id,)).fetchone()
        if cursor!=(st.st_dev,st.st_ino,len(raw),0):raise ValueError("segment not completely collected")
        identities=set();hasher=hashlib.sha256()
        for line in lines:
            event=json.loads(line)
            identity,data=validated(event)
            if event["event"]!="worker_incident" or identity in identities:raise ValueError("invalid closed worker segment")
            identities.add(identity);check=digest(data)
            stored=db.execute("SELECT payload FROM events WHERE kind=? AND id=?",(event["event"],identity)).fetchone()
            if stored!=(data.decode(),):raise ValueError("collector payload mismatch")
            try:
                ack=db.execute("SELECT sha256 FROM relay_acks WHERE destination=? AND kind=? AND id=?",(destination,event["event"],identity)).fetchone()
            except sqlite3.OperationalError as e:raise ValueError("remote ACK journal unavailable") from e
            if ack!=(check,):raise ValueError("event not acknowledged by selected destination")
            hasher.update(canonical([event["event"],identity,check])+b"\n")
        db.execute("COMMIT")
    finally:db.close()
    manifest={"version":1,"segment":segment,"segment_sha256":digest(raw),"seal_sha256":digest(seal_raw),"bytes":len(raw),"events":len(lines),"destination_identity":destination,"event_index_sha256":hasher.hexdigest(),"deletion_authorized":False}
    files={segment:raw,segment+".seal.json":seal_raw,"MANIFEST.json":canonical(manifest)+b"\n"}
    target=archive/source_id
    def verify():
        private_directory(target)
        if set(p.name for p in target.iterdir())!=set(files):raise ValueError("archive contents mismatch")
        for name,expected in files.items():
            data,_=read_private(target/name,max(len(expected),1))
            if data!=expected:raise ValueError("archive integrity mismatch")
    if target.exists() or target.is_symlink():
        verify();return {"status":"ALREADY_ARCHIVED",**manifest}
    # Publish only after all files are fsynced. Failed temporary directory is kept for review.
    temporary=Path(tempfile.mkdtemp(prefix=".archive-",dir=archive))
    for name,data in files.items():write_private(temporary/name,data)
    sync_directory(temporary)
    try:os.rename(temporary,target)
    except OSError:
        if target.exists():verify();return {"status":"ALREADY_ARCHIVED",**manifest}
        raise
    sync_directory(archive);verify()
    return {"status":"ARCHIVED",**manifest}
def main():
    p=argparse.ArgumentParser()
    for name in ("spool","archive","db","ca","cert"):
        p.add_argument("--"+name,type=Path,required=True)
    for name in ("segment","origin","source"):p.add_argument("--"+name,required=True)
    a=p.parse_args()
    print(json.dumps(archive_segment(a.spool,a.segment,a.archive,a.db,a.origin,a.ca,a.cert,a.source)))
if __name__=="__main__":main()
