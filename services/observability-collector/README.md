# B18 independent observability transport

Run separately from the retail API and PostgreSQL. See ADR-0028 for guarantees and limits. No deployment is installed by this change.

## Producer and collection

Provision a dedicated private owned (0700) persistent directory outside the API root. Set B18_INCIDENT_SPOOL_DIR to its absolute path in the authorized API environment. Worker incidents are fsynced to unique private append-only JSONL segments independently of the database journal. New segments rotate at 4 MiB and clean closure creates a SHA-256 seal; see ADR-0029. Abrupt, unsealed files remain preserved. The spool is optional until an operational volume is authorized. If unavailable at runtime, the structured worker_incident_spool_unavailable signal is emitted; do not mistake stdout/DB fallback for external persistence. Keep originals; monitor filesystem capacity. Restart the API only under the operational runbook after correcting the fault.

After provisioning a separate private database directory, execute:
```sh
python3 services/observability-collector/collector.py --spool-dir "$SPOOL_DIR" --db "$COLLECTOR_DB" --watch
```
Generic append-only logs (including enabled API access/terminal trace logs) use --source-id and --source instead of --spool-dir. They must be written by an authorized persistent logging transport; source UUID/identity cannot be reused after rotation. A partial final line remains unacknowledged. A replaced/truncated file, malformed dedicated-source event or conflicting ID fails closed. Watch mode reports blocked source IDs while continuing valid independent files. Do not erase or silently skip the original file.

## Explicit mTLS relay

On the authorized receiver (independent site in operational deployments), provision a private owned database directory, dedicated CA trust, server certificate/key, and pin the approved client leaf certificate SHA-256. Configure one source and fixed bind address/port. Keep all keys private and outside Git. Use network admission rules and supervision in the deployment environment; the reference server is sequential and not an Internet-facing multi-tenant gateway.

```sh
python3 services/observability-collector/relay.py receive --db "$INBOX_DB" --source "$SOURCE_ID" --bind "$AUTHORIZED_BIND" --port "$PORT" --ca "$CLIENT_CA" --cert "$SERVER_CERT" --key "$SERVER_KEY" --client-sha256 "$CLIENT_CERT_SHA256"
python3 services/observability-collector/relay.py send --db "$COLLECTOR_DB" --source "$SOURCE_ID" --origin "$AUTHORIZED_HTTPS_ORIGIN" --ca "$SERVER_CA" --cert "$CLIENT_CERT" --key "$CLIENT_KEY" --watch
python3 services/observability-collector/relay.py status --db "$COLLECTOR_DB" --source "$SOURCE_ID" --origin "$AUTHORIZED_HTTPS_ORIGIN" --ca "$SERVER_CA" --cert "$CLIENT_CERT"
```

Sender uses bounded exponential delay on failure and retains source events, ACKs and attempts. On CONNECTION inspect authorized endpoint availability; on TLS inspect hostname, CA, certificate expiry and fingerprint; on REJECTED/INVALID_ACK preserve all evidence, stop/review identity or contract discrepancy rather than bypassing validation. Never weaken TLS. Correct the cause and replay. Status lists aggregate pending, acknowledged and pending failure categories, not event payloads. A pending alert intent is explicitly not delivered externally. Notification adapter/destination and retention remain authorization gates.

## Verified archival copy, never purge

Use an explicitly provisioned separate private directory. Only a closed segment whose collector cursor and exact receiver ACKs match the configured destination is eligible.

```sh
python3 services/observability-collector/archive.py --spool "$SPOOL_DIR" --segment "$CLOSED_SEGMENT" --archive "$ARCHIVE_DIR" --db "$COLLECTOR_DB" --origin "$AUTHORIZED_HTTPS_ORIGIN" --ca "$SERVER_CA" --cert "$CLIENT_CERT" --source "$SOURCE_ID"
```

The command verifies the complete source and produces a private, durable copy with its checksum manifest. The laboratory restores the archived bytes into a fresh collector and replays to the same receiver without duplicates. Repeat verifies the existing copy. It never deletes or changes the original, collector, receiver or prior archive. Unsealed or partially collected files and unconfirmed/altered facts fail closed. Retention/purge requires a separately authorized operational policy; no countdown is activated.

## Reproducible tests
```sh
python3 services/observability-collector/test_collector.py
python3 services/observability-collector/test_relay.py
pnpm build:api
node --test apps/api/tests/observability.test.mjs
```
The integration workflow sets a temporary B18_INCIDENT_SPOOL_DIR for the actual isolated API, induces PostgreSQL lock failure/recovery and runs verify_runtime.py --spool on its actual files. The receiver uses ephemeral test-only X.509 credentials. The tests prove durability of laboratory data, not acceptance of a real off-site destination or human alert receipt.
