import copy,datetime,unittest
from security_gate import summarize,db_fresh,UTC
ID={"config":"sha256:config","layers":[{"diff_id":"sha256:a"}]}
REPORT={"SchemaVersion":2,"Trivy":{"Version":"0.74.0"},"ArtifactType":"container_image","Metadata":{"ImageID":ID["config"],"DiffIDs":["sha256:a"],"OS":{"Family":"debian"}},"Results":[{"Class":"os-pkgs","Type":"debian","Packages":[{}]},{"Class":"lang-pkgs","Type":"node-pkg","Packages":[{}]}]}
class GateTests(unittest.TestCase):
    def test_clean(self):self.assertEqual(summarize(REPORT,ID)["decision"],"PASS")
    def test_high_and_critical_no_exception(self):
        for sev in ("HIGH","CRITICAL"):
            r=copy.deepcopy(REPORT);r["Results"][0]["Vulnerabilities"]=[{"Severity":sev,"VulnerabilityID":"test","PkgName":"pkg"}]
            self.assertEqual(summarize(r,ID)["decision"],"FAIL")
    def test_secret(self):
        r=copy.deepcopy(REPORT);r["Results"].append({"Class":"secret","Secrets":[{"Match":"private"}]})
        s=summarize(r,ID);self.assertEqual(s["decision"],"FAIL");self.assertNotIn("private",str(s))
    def test_identity_and_layers(self):
        for k in ("ImageID","DiffIDs"):
            r=copy.deepcopy(REPORT);r["Metadata"][k]="other"
            with self.assertRaises(ValueError):summarize(r,ID)
    def test_missing_coverage(self):
        for i in (0,1):
            r=copy.deepcopy(REPORT);r["Results"].pop(i)
            with self.assertRaises(ValueError):summarize(r,ID)
    def test_unrecognized_severity(self):
        r=copy.deepcopy(REPORT);r["Results"][1]["Vulnerabilities"]=[{"Severity":"not-known","VulnerabilityID":"test","PkgName":"pkg"}]
        with self.assertRaises(ValueError):summarize(r,ID)
    def test_database_freshness(self):
        now=datetime.datetime(2026,12,21,12,tzinfo=UTC);d={"Version":2,"UpdatedAt":"2026-12-21T10:00:00Z","DownloadedAt":"2026-12-21T11:00:00Z","NextUpdate":"2026-12-22T10:00:00Z"}
        db_fresh(d,now)
        for k,v in [("NextUpdate","2026-12-21T11:00:00Z"),("DownloadedAt","2026-12-22T11:00:00Z"),("UpdatedAt","2026-12-10T11:00:00Z")]:
            with self.subTest(k=k):
                with self.assertRaises(ValueError):db_fresh({**d,k:v},now)
if __name__=="__main__":unittest.main()
