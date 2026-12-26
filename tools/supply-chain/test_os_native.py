import importlib.util,io,tarfile,hashlib,unittest
from pathlib import Path
spec=importlib.util.spec_from_file_location("os_native",Path(__file__).with_name("os-native.py"))
m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)
STATUS=b"Package: zlib1g\nStatus: install ok installed\nArchitecture: amd64\nVersion: 1:1.2.13\n\nPackage: removed\nStatus: deinstall ok config-files\nArchitecture: all\nVersion: 1\n"
ELF=b"\x7fELFtest"
def archive(status=STATUS,elf=ELF,fragments=()):
    b=io.BytesIO()
    with tarfile.open(fileobj=b,mode="w") as t:
        for name,data in ([("var/lib/dpkg/status",status)] if status is not None else [])+[("usr/bin/node",elf),("usr/share/plain",b"not elf")]+list(fragments):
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
    def test_distroless_fragments(self):
        fragment=b"Package: zlib1g\nArchitecture: amd64\nVersion: 1:1.2.13\n"
        entries=[("var/lib/dpkg/status.d/zlib1g",fragment),("var/lib/dpkg/status.d/zlib1g.md5sums",b"hash file")]
        d=m.inventory(archive(status=None,fragments=entries),"test")
        self.assertEqual(d["components"][0]["name"],"zlib1g")
        self.assertEqual(d,m.inventory(archive(status=None,fragments=reversed(entries)),"test"))
    def test_reject_ambiguous_status(self):
        with self.assertRaises(ValueError):
            m.inventory(archive(fragments=[("var/lib/dpkg/status.d/zlib1g",b"Package: zlib1g\nArchitecture: amd64\nVersion: 1\n")]),"test")
    def test_reject_invalid_fragment(self):
        for filename,record in [("wrong",b"Package: zlib1g\nArchitecture: amd64\nVersion: 1\n"),("zlib1g",b"Package: zlib1g\nArchitecture: amd64\n"),("zlib1g",b"Package: zlib1g\nArchitecture: amd64\nVersion: 1\nStatus: deinstall ok config-files\n")]:
            with self.subTest(filename=filename,record=record):
                with self.assertRaises(ValueError):m.inventory(archive(status=None,fragments=[("var/lib/dpkg/status.d/"+filename,record)]),"test")
if __name__=="__main__":unittest.main()
