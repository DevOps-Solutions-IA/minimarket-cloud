# B19 — local authenticated encrypted PostgreSQL backup

The tool uses installed GnuPG OpenPGP (AES-256 encryption, detached SHA-256 signature with an exact pinned signing-key fingerprint) and a separate recovery recipient fingerprint. It stages a private, unnamed plaintext snapshot, hashes the plaintext and ciphertext, signs the manifest, fsyncs the files/directories, and exposes a uniquely named complete bundle. Recovery verifies the signature, source, exact recovery key and both hashes/sizes before creating a private output without overwrite. Pending incomplete bundles are not valid backups and are preserved for diagnosis. No purge, scheduling installation, cloud access or automatic database restoration is included.

## Operator boundary (not activated)

Use a dedicated private directory and independently provisioned, approved GnuPG homes. The sending principal must have only the recovery **public** key plus its signing secret; the recovery principal holds the decryption secret and the verified sender public key. Pin exact fingerprints (not email/short IDs), preferably dedicated subkeys. Provision key custody, revocation/rotation, recoverability and access auditing before activation. Do not use the ephemeral unprotected laboratory keys operationally. Ensure trusted parent directories, sufficient free capacity, a protected encrypted filesystem or equivalent for plaintext staging, and no untrusted same-UID processes. An unnamed temporary file is not a guarantee against forensic recovery or swap; recover only in private authorized storage.

Generate a custom dump only after the approved database/role, verified TLS and destination are established. Check pg_dump exit status and validate the archive with the same compatible pg_restore version; never seal an interrupted stream. This is one database, not cluster globals, WAL/PITR or an offsite strategy. Maintain separately approved outside-database role/bootstrap and recovery procedures. The included actual laboratory restoration provisions roles before restore; it is not an operational restoration of external credentials.

Example (replace placeholders locally; do not put secrets in commands or Git):

    umask 077
    pg_dump --format=custom --no-password --dbname='service=APPROVED_BACKUP_SERVICE sslmode=verify-full' --file="$PRIVATE_NEW_DUMP"
    pg_restore --list "$PRIVATE_NEW_DUMP" > /dev/null
    python3 tools/recovery/backup_bundle.py seal --dump "$PRIVATE_NEW_DUMP" --output "$PRIVATE_BACKUP_DIR" --home "$SENDER_GPG_HOME" --signer "$SIGNER_FPR" --recipient "$RECOVERY_FPR" --source "$APPROVED_SOURCE_LABEL"
    python3 tools/recovery/backup_bundle.py recover --bundle "$EXACT_BUNDLE" --output "$NEW_PRIVATE_RESTORE_FILE" --home "$RECOVERY_GPG_HOME" --signer "$SIGNER_FPR" --recipient "$RECOVERY_FPR" --source "$APPROVED_SOURCE_LABEL"

Run each step with fail-closed shell control (`set -e`), never overwrite a previous dump. Use an operator-controlled restore into a new isolated database, with explicit roles and `pg_restore --exit-on-error --single-transaction`. Compare data, ACLs, schema and sequences before acceptance. The seal command assumes a previously successful dump and does not certify its database contents. Use the exact expected bundle ID and separately recorded backup age/checkpoint; the signed creation timestamp is seal time, not a measured RPO. Do not rely on a filename or select "latest" blindly.

No approved schedule, retention, backup key escrow, cloud/storage or SLO/RPO/RTO is assumed. The lab keys are disposable, the lab data are synthetic, and the actual restore to network-none PostgreSQL proves local mechanics only. No claim about physical failure domains, AES key custody, PITR or production recovery.

## Tests

`python3 tools/recovery/test_backup_bundle.py` performs real GnuPG operations; synthetic magic-prefixed bytes test the envelope only. `python3 apps/api/tests/lab.py --recovery` exercises a real pg_dump, separate GnuPG sender/recovery homes, actual decrypted pg_restore, row hashes, DDL/ACL/sequence fingerprints and TLS/SCRAM negatives. The source and destination are disposable local test containers, not production.
