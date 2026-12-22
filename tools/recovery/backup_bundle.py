"""Non-destructive, signed OpenPGP envelope for a successful PostgreSQL custom dump.

The sender needs only the recovery public key and its own signing key. Recovery
uses separately provisioned keys. This tool never restores into a database.
"""
import argparse
import datetime as dt
import hashlib
import json
import os
import re
import stat
import subprocess
import tempfile
import uuid
from pathlib import Path

FPR = re.compile(r"[A-F0-9]{40}(?:[A-F0-9]{24})?")
LABEL = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,79}")
CHUNK = 1024 * 1024
TIMEOUT = 1800


def require(condition, message):
    if not condition:
        raise ValueError(message)


def private_dir(path):
    p = Path(path).absolute()
    s = p.lstat()
    require(stat.S_ISDIR(s.st_mode) and s.st_uid == os.getuid()
            and not s.st_mode & 0o077, "directory must be private, owned and not a symlink")
    return p


def private_file(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        s = os.fstat(fd)
        require(stat.S_ISREG(s.st_mode) and s.st_uid == os.getuid()
                and not s.st_mode & 0o077, "file must be private, owned and regular")
        return os.fdopen(fd, "rb")
    except BaseException:
        os.close(fd)
        raise


def exclusive(path):
    return os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600), "wb")


def sync_file(stream):
    stream.flush()
    os.fsync(stream.fileno())


def sync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def digest(stream):
    h = hashlib.sha256()
    n = 0
    while block := stream.read(CHUNK):
        h.update(block)
        n += len(block)
    return {"sha256": h.hexdigest(), "bytes": n}


def fingerprint(value):
    require(isinstance(value, str) and FPR.fullmatch(value), "full uppercase key fingerprint required")
    return value


def label(value):
    require(isinstance(value, str) and LABEL.fullmatch(value), "invalid source label")
    return value


def gpg(home, args, **kw):
    result = subprocess.run(
        ["gpg", "--no-options", "--homedir", str(private_dir(home)), "--batch",
         "--no-tty", "--no-auto-key-retrieve", "--status-fd", "2", *args],
        stderr=subprocess.PIPE, timeout=TIMEOUT, **kw)
    status = [line.split()[1:] for line in result.stderr.decode("utf-8", "replace").splitlines()
              if line.startswith("[GNUPG:] ")]
    require(result.returncode == 0, "OpenPGP operation failed")
    require(not any(s[0] in {"BADSIG", "ERRSIG", "EXPSIG", "EXPKEYSIG", "REVKEYSIG",
                            "KEYREVOKED", "BADMDC", "DECRYPTION_FAILED", "NODATA"} for s in status),
            "OpenPGP rejected key, signature or ciphertext")
    return status


def seal(dump, output, home, signer, recipient, source):
    signer, recipient, source = fingerprint(signer), fingerprint(recipient), label(source)
    require(signer != recipient, "signing and recovery keys must differ")
    root = private_dir(output)
    # Stage a private copy to prevent changes between hash and encryption. No named plaintext.
    with tempfile.TemporaryFile(dir=root) as snapshot:
        require(dump.read(5) == b"PGDMP", "not a PostgreSQL custom dump")
        snapshot.write(b"PGDMP")
        while block := dump.read(CHUNK):
            snapshot.write(block)
        snapshot.seek(0)
        plain = digest(snapshot)
        snapshot.seek(0)
        require(plain["bytes"] > 5, "empty dump")
        identity = uuid.uuid4().hex
        stage = Path(tempfile.mkdtemp(prefix=".pending-" + identity + "-", dir=root))
        final = root / ("backup-" + identity)
        with exclusive(stage / "dump.gpg") as encrypted:
            state = gpg(home, ["--trust-model", "always", "--recipient", recipient + "!",
                               "--cipher-algo", "AES256", "--compress-algo", "none", "--encrypt"],
                        stdin=snapshot, stdout=encrypted)
            require(any(s[0] == "END_ENCRYPTION" for s in state), "missing encryption completion")
            sync_file(encrypted)
        with private_file(stage / "dump.gpg") as encrypted:
            cipher = digest(encrypted)
        manifest = {"version": 1, "id": identity, "source": source,
                    "created_utc": dt.datetime.now(dt.UTC).isoformat(),
                    "format": "postgres-custom", "signer": signer, "recipient": recipient,
                    "plaintext": plain, "ciphertext": cipher}
        blob = json.dumps(manifest, sort_keys=True, separators=(",", ":")).encode() + b"\n"
        with exclusive(stage / "manifest.json") as f:
            f.write(blob)
            sync_file(f)
        with private_file(stage / "manifest.json") as f, exclusive(stage / "manifest.sig") as sig:
            state = gpg(home, ["--local-user", signer + "!", "--digest-algo", "SHA256",
                               "--detach-sign"], stdin=f, stdout=sig)
            require(any(s[0] == "SIG_CREATED" and s[-1] == signer for s in state),
                    "signer mismatch")
            sync_file(sig)
        sync_dir(stage)
        require(not final.exists(), "backup ID collision")
        # Only our freshly created random name can be introduced; never replace old bundles.
        stage.rename(final)
        sync_dir(root)
        return final


def recover(bundle, output, home, signer, recipient, source):
    signer, recipient, source = fingerprint(signer), fingerprint(recipient), label(source)
    require(signer != recipient, "signing and recovery keys must differ")
    bundle = private_dir(bundle)
    output = Path(output).absolute()
    root = private_dir(output.parent)
    require(not os.path.lexists(output), "recovery output already exists")
    require(set(x.name for x in bundle.iterdir()) == {"manifest.json", "manifest.sig", "dump.gpg"},
            "unexpected or missing bundle members")
    # Read signed metadata and signature into private, stable copies before verification.
    with tempfile.TemporaryDirectory(prefix=".verify-", dir=root) as scratch:
        p = Path(scratch)
        for name in ("manifest.json", "manifest.sig"):
            with private_file(bundle / name) as src, exclusive(p / name) as dst:
                b = src.read(16385)
                require(len(b) <= 16384, "metadata too large")
                dst.write(b)
        state = gpg(home, ["--verify", str(p / "manifest.sig"), str(p / "manifest.json")],
                    stdout=subprocess.DEVNULL)
        valid = [s for s in state if s[0] == "VALIDSIG"]
        require(len(valid) == 1 and valid[0][1] == signer and valid[0][8] == "8",
                "signature does not match pinned signing key and SHA256")
        manifest = json.loads((p / "manifest.json").read_bytes())
        require(manifest["version"] == 1 and manifest["format"] == "postgres-custom"
                and manifest["signer"] == signer and manifest["recipient"] == recipient
                and manifest["source"] == source
                and bundle.name == "backup-" + manifest["id"], "manifest binding mismatch")
        require(re.fullmatch(r"[a-f0-9]{32}", manifest["id"]), "invalid backup ID")
        with private_file(bundle / "dump.gpg") as src, tempfile.TemporaryFile(dir=root) as stable:
            # Stable ciphertext prevents replacement between digest validation and decryption.
            while block := src.read(CHUNK):
                stable.write(block)
            stable.seek(0)
            require(digest(stable) == manifest["ciphertext"], "ciphertext digest/size mismatch")
            stable.seek(0)
            with exclusive(p / "verified.dump") as plaintext:
                state = gpg(home, ["--decrypt"], stdin=stable, stdout=plaintext)
                keys = [s for s in state if s[0] == "DECRYPTION_KEY"]
                require(len(keys) == 1 and keys[0][1] == recipient
                        and any(s[0] == "DECRYPTION_OKAY" for s in state), "recovery key/integrity mismatch")
                sync_file(plaintext)
        with private_file(p / "verified.dump") as f:
            require(f.read(5) == b"PGDMP", "not a PostgreSQL custom dump")
            f.seek(0)
            require(digest(f) == manifest["plaintext"], "plaintext digest/size mismatch")
        # Atomic no-overwrite publication, even if another process creates output meanwhile.
        os.link(p / "verified.dump", output, follow_symlinks=False)
        sync_dir(root)
    return manifest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("seal", "recover"):
        s = sub.add_parser(name)
        s.add_argument("--home", required=True)
        s.add_argument("--signer", required=True)
        s.add_argument("--recipient", required=True)
        s.add_argument("--source", required=True)
        s.add_argument("--output", required=True)
        s.add_argument("--dump" if name == "seal" else "--bundle", required=True)
    args = parser.parse_args()
    try:
        if args.command == "seal":
            with private_file(args.dump) as dump:
                print(seal(dump, args.output, args.home, args.signer, args.recipient, args.source).name)
        else:
            m = recover(args.bundle, args.output, args.home, args.signer, args.recipient, args.source)
            print(json.dumps({"id": m["id"], "verified": True, "plaintext": m["plaintext"]}))
    except (ValueError, OSError, KeyError, TypeError, subprocess.SubprocessError) as exc:
        # Do not print child log, paths, key identifiers or sensitive metadata.
        parser.exit(1, "Backup operation rejected: " + type(exc).__name__ + "\n")


if __name__ == "__main__":
    os.umask(0o077)
    main()
