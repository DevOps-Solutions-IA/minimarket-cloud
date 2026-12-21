import gzip,hashlib,http.client,io,json,tarfile,tempfile,threading,unittest
from pathlib import Path
from oci_admission import VerifiedArchive,Registry,INDEX,MANIFEST,CONFIG,LAYER,REPO
def raw(obj):return json.dumps(obj,separators=(",",":")).encode()
def sha(data):return "sha256:"+hashlib.sha256(data).hexdigest()
def desc(data,media):return {"mediaType":media,"digest":sha(data),"size":len(data)}
def fixture(path,*,wrong_diff=False,alter=False,extra=False,duplicate=False,wrong_platform=False,link=False):
    layer=io.BytesIO()
    with tarfile.open(fileobj=layer,mode="w") as t:
        content=b"fixture only";m=tarfile.TarInfo("test");m.size=len(content);t.addfile(m,io.BytesIO(content))
    diff=layer.getvalue();compressed=gzip.compress(diff,mtime=0)
    config=raw({"os":"linux","architecture":"amd64","rootfs":{"type":"layers","diff_ids":["sha256:"+"0"*64 if wrong_diff else sha(diff)]},"config":{"User":"1000:1000"}})
    manifest=raw({"schemaVersion":2,"mediaType":MANIFEST,"config":desc(config,CONFIG),"layers":[desc(compressed,LAYER)]})
    index=raw({"schemaVersion":2,"mediaType":INDEX,"manifests":[{**desc(manifest,MANIFEST),"platform":{"architecture":"arm64" if wrong_platform else "amd64","os":"linux"}}]})
    def blob(d):return "blobs/sha256/"+sha(d)[7:]
    files={"index.json":index,"oci-layout":raw({"imageLayoutVersion":"1.0.0"}),blob(manifest):manifest,blob(config):config,blob(compressed):compressed}
    if alter:files[blob(compressed)]=bytes([compressed[0]^1])+compressed[1:]
    if extra:files["blobs/sha256/"+"a"*64]=b"unreferenced"
    with tarfile.open(path,"w") as t:
        for name,data in files.items():
            m=tarfile.TarInfo(name);m.size=len(data);t.addfile(m,io.BytesIO(data))
        if duplicate:
            m=tarfile.TarInfo("index.json");m.size=len(index);t.addfile(m,io.BytesIO(index))
        if link:
            m=tarfile.TarInfo("blobs/sha256/"+"b"*64);m.type=tarfile.SYMTYPE;m.linkname="/etc/passwd";t.addfile(m)
    return sha(manifest)
class OCITests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.path=Path(self.tmp.name)/"fixture.tar"
    def tearDown(self):self.tmp.cleanup()
    def test_valid_exact_identity(self):
        expected=fixture(self.path)
        with VerifiedArchive(self.path,expected) as a:
            self.assertEqual(a.manifest_digest,expected);self.assertEqual(len(a.layers),1)
            self.assertEqual(a.report()["user"],"1000:1000")
        with self.assertRaisesRegex(ValueError,"unexpected manifest"):VerifiedArchive(self.path,"sha256:"+"0"*64)
    def test_compressed_blob_tamper(self):
        fixture(self.path,alter=True)
        with self.assertRaisesRegex(ValueError,"blob digest mismatch"):VerifiedArchive(self.path)
    def test_uncompressed_diff_mismatch(self):
        fixture(self.path,wrong_diff=True)
        with self.assertRaisesRegex(ValueError,"diff ID mismatch"):VerifiedArchive(self.path)
    def test_reject_extra_duplicate_link_and_platform(self):
        for opt in ("extra","duplicate","link","wrong_platform"):
            with self.subTest(opt=opt):
                fixture(self.path,**{opt:True})
                with self.assertRaises(ValueError):VerifiedArchive(self.path)
    def test_read_only_registry_exact_paths_and_mutation_detection(self):
        manifest=fixture(self.path)
        with VerifiedArchive(self.path) as a:
            server=Registry(a);thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
            def req(method,path):
                c=http.client.HTTPConnection("127.0.0.1",server.server_address[1],timeout=3)
                try:
                    c.request(method,path);r=c.getresponse();return r.status,r.getheader("Docker-Content-Digest"),r.read()
                finally:c.close()
            try:
                prefix="/v2/"+REPO
                status,digest,body=req("GET",prefix+"/manifests/"+manifest)
                self.assertEqual((status,digest,sha(body)),(200,manifest,manifest))
                layer=a.layers[0]["digest"]
                self.assertEqual(req("HEAD",prefix+"/blobs/"+layer)[:2],(200,layer))
                self.assertEqual(sha(req("GET",prefix+"/blobs/"+layer)[2]),layer)
                self.assertEqual(req("PUT",prefix+"/manifests/"+manifest)[0],405)
                self.assertEqual(req("GET",prefix+"/manifests/latest")[0],404)
                self.assertEqual(req("GET","/v2/other/blobs/"+layer)[0],404)
                with self.path.open("ab") as f:f.write(b"altered")
                self.assertEqual(req("GET",prefix+"/manifests/"+manifest)[0],503)
            finally:server.shutdown();server.server_close();thread.join(timeout=5)
if __name__=="__main__":unittest.main(verbosity=2)
