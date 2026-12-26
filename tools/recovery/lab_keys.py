"""Disposable lab-only identities; never use unprotected keys operationally."""
import subprocess
from pathlib import Path


def setup(root):
    root = Path(root)
    sender, receiver = root / "sender", root / "receiver"
    for home in (sender, receiver):
        home.mkdir(mode=0o700)

    def call(home, *args, **kw):
        return subprocess.run(["gpg", "--no-options", "--homedir", str(home), "--batch",
                               "--no-tty", *args], check=True, capture_output=True, timeout=60, **kw).stdout

    def generate(home, uid, algo, usage):
        call(home, "--pinentry-mode", "loopback", "--passphrase", "", "--quick-generate-key",
             uid, algo, usage, "1d")
        rows = call(home, "--with-colons", "--list-keys", uid).decode().splitlines()
        return next(row.split(":")[9] for row in rows if row.startswith("fpr:"))

    signer = generate(sender, "Laboratory sender", "ed25519", "sign")
    recipient = generate(receiver, "Laboratory recovery", "rsa2048", "encr")
    call(sender, "--import", input=call(receiver, "--export", recipient))
    call(receiver, "--import", input=call(sender, "--export", signer))
    return sender, receiver, signer, recipient


def close(*homes):
    for home in homes:
        subprocess.run(["gpgconf", "--homedir", str(home), "--kill", "gpg-agent"],
                       capture_output=True, timeout=10)
