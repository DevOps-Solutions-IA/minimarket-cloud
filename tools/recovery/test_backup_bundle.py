"""Real OpenPGP negative tests; artificial PGDMP bytes test only envelope semantics."""
import io
import json
import os
import tempfile
import unittest
from pathlib import Path
from backup_bundle import seal, recover
from lab_keys import setup, close


class BundleTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(prefix="mm-b19-")
        cls.root = Path(cls.tmp.name)
        cls.sender, cls.receiver, cls.signer, cls.recipient = setup(cls.root)

    @classmethod
    def tearDownClass(cls):
        close(cls.sender, cls.receiver)
        cls.tmp.cleanup()

    def setUp(self):
        self.folder = Path(tempfile.mkdtemp(dir=self.root))
        self.data = b"PGDMP" + b"synthetic envelope-only data\x00" * 500
        self.bundle = seal(io.BytesIO(self.data), self.folder, self.sender,
                           self.signer, self.recipient, "lab")
        self.output = self.folder / "restored.dump"

    def open(self, **overrides):
        args = dict(bundle=self.bundle, output=self.output, home=self.receiver,
                    signer=self.signer, recipient=self.recipient, source="lab")
        args.update(overrides)
        return recover(**args)

    def rejected(self, **overrides):
        with self.assertRaises((ValueError, OSError)):
            self.open(**overrides)
        self.assertFalse(self.output.exists())

    def test_roundtrip_separate_keys_private_and_no_plaintext_in_bundle(self):
        result = self.open()
        self.assertEqual(self.output.read_bytes(), self.data)
        self.assertEqual(result["plaintext"]["bytes"], len(self.data))
        self.assertEqual(self.output.stat().st_mode & 0o777, 0o600)
        self.assertNotIn(self.data, (self.bundle / "dump.gpg").read_bytes())
        self.assertEqual({p.name for p in self.bundle.iterdir()}, {"dump.gpg", "manifest.json", "manifest.sig"})

    def test_sender_cannot_decrypt(self):
        self.rejected(home=self.sender)

    def test_wrong_source_or_signer_rejected(self):
        self.rejected(source="another")
        self.rejected(signer="A" * 40)

    def test_tampered_cipher_rejected(self):
        p = self.bundle / "dump.gpg"
        b = bytearray(p.read_bytes())
        b[len(b)//2] ^= 1
        p.write_bytes(b)
        self.rejected()

    def test_tampered_manifest_rejected(self):
        p = self.bundle / "manifest.json"
        d = json.loads(p.read_bytes())
        d["source"] = "another"
        p.write_text(json.dumps(d))
        self.rejected(source="another")

    def test_signature_truncation_rejected(self):
        p = self.bundle / "manifest.sig"
        p.write_bytes(p.read_bytes()[:20])
        self.rejected()

    def test_wrong_recipient_rejected(self):
        self.rejected(recipient="B" * 40)

    def test_missing_or_symlink_cipher_rejected(self):
        p = self.bundle / "dump.gpg"
        p.rename(self.folder / "original")
        self.rejected()
        p.symlink_to(self.folder / "original")
        self.rejected()

    def test_output_never_overwritten(self):
        self.output.write_bytes(b"keep me")
        with self.assertRaises(ValueError):
            self.open()
        self.assertEqual(self.output.read_bytes(), b"keep me")

    def test_reject_public_directory_and_wrong_magic(self):
        self.folder.chmod(0o755)
        self.rejected()
        self.folder.chmod(0o700)
        with self.assertRaises(ValueError):
            seal(io.BytesIO(b"invalid"), self.folder, self.sender, self.signer, self.recipient, "lab")

    def test_successors_keep_original_bundle(self):
        other = seal(io.BytesIO(self.data + b"next"), self.folder, self.sender,
                     self.signer, self.recipient, "lab")
        self.assertNotEqual(other, self.bundle)
        self.open()
        self.assertEqual(self.output.read_bytes(), self.data)
        self.assertTrue(other.is_dir())


if __name__ == "__main__":
    os.umask(0o077)
    unittest.main(verbosity=2)
