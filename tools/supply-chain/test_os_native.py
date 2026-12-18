import importlib.util,io,tarfile,hashlib,unittest
from pathlib import Path
spec=importlib.util.spec_from_file_location("os_native",Path(__file__).with_name("os-native.py"))
m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)
STATUS=b"Package: zlib1g\nStatus: install ok installed\nArchitecture: amd64\nVersion: 1:1.2.13\n\nPackage: removed\nStatus: deinstall ok config-files\nArchitecture: all\nVersion: 1\n"
ELF=b"\x7fELFtest"
def archive(status=STATUS,elf=ELF):
    b=io.BytesIO()
    with tarfile.open(fileobj=b,mode="w") as t:
        for name,data in [("var/lib/dpkg/status",status),("usr/bin/node",elf),("usr/share/plain",b"not elf")]:
            i=tarfile.TarInfo(name);i.size=len(data);t.addfile(i,io.BytesIO(data))
        i=tarfile.TarInfo("usr/bin/node-alias");i.type=tarfile.LNKTYPE;i.linkname="usr/bin/node";t.addfile(i)
    b.seek(0);return b
class InventoryTests(unittest.TestCase):
    def test_dpkg_and_elf(self):
        d=m.inventory(archive(),"sha256:test");c=d["components"]
        self.assertEqual(len(c),3);self.assertEqual(c[0]["name"],"zlib1g")
        self.assertEqual(c[1]["hashes"][0]["content"],hashlib.sha256(ELF).hexdigest())
        self.assertEqual(c[2]["hashes"],c[1]["hashes"])
        self.assertEqual(d,m.inventory(archive(),"sha256:test"))
    def test_missing_packages(self):
        with self.assertRaises(ValueError):m.inventory(archive(status=b""),"test")
    def test_missing_elf(self):
        with self.assertRaises(ValueError):m.inventory(archive(elf=b"none"),"test")
if __name__=="__main__":unittest.main()
