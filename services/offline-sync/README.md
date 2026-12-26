# Offline Sync Coordinator (B14 Partial, HTTPS transport)

Partial offline sync coordinator in `services/offline-sync/sync.mjs` using Node 22 ESM stdlib and `OfflineTerminalQueue` (`services/offline-terminal/queue.mjs`).

## Scope & Boundaries (Partial)

- **Authenticated HTTPS**: createOfflineHttpsTransport supplies the coordinator with a fixed-origin TLS client for the real reconciliation endpoints. The coordinator still accepts an injected transport for isolated unit tests.
- **Server owns lease issuance and settlement**: the API implements lease issuance and authoritative stock/cash; this module submits exact reconciliation only.
- **No connection to ordinary cash checkout**: operates strictly on queued offline intents in `OfflineTerminalQueue`.

## Authoritative Receipt Contract

Every transport response is treated as untrusted until validated against the persisted intent:

- `ACKNOWLEDGED`:
  - Must bind `tenantId`, `storeId`, `terminalId`, `requestId`, and `payloadHash` to the intent.
  - Must include `saleId` (lowercase canonical UUID) and exact `totalMinor`, `receivedMinor`, `changeMinor` as canonical decimal strings matching the intent.
- `CONFLICT`:
  - Must bind `tenantId`, `storeId`, `terminalId`, `requestId`, and `payloadHash` to the intent.
  - Quarantines the intent via `queue.quarantineConflict(...)` without freeing local stock budget.
- Any throw, timeout (`AbortSignal`), malformed payload, or field mismatch leaves the intent `uncertain` (`UNCERTAIN`), preserving its `requestId` and local budget.

## Safety Invariants

- Persists `queue.prepareReplay(...)` before invoking `transport`.
- Reuses the same `requestId` across restarts/reopens.
- Bounds one in-flight operation per coordinator (`SYNC_IN_FLIGHT`).
- Blocks replay after timeout while the underlying transport promise is still running (`TRANSPORT_STILL_RUNNING`).
- Never persists or surfaces raw transport error text or credentials.

## Test

```bash
node --test services/offline-sync/sync.test.mjs
```

### Flexible budget reconciliation
The injected authenticated transport must route a payload containing budgetId to /v1/offline/budget/reconcile. An exact bound PENDING_REVIEW response keeps the intent uncertain and replayable after administrative review; NO_PHYSICAL_SALE quarantines it for explicit local reconciliation, never acknowledges a sale. The existing exact authoritative ACK checks remain mandatory. No operational network credentials or production endpoint are supplied here.

Fixed quotes now also return scope-bound PENDING_REVIEW and NO_PHYSICAL_SALE dispositions. The coordinator leaves the former replayable and quarantines the latter for explicit local reconciliation. The transport must obtain the register proof separately from the local credential helper; no proof is stored in a canonical intent or sync journal. Revoked or replacement-terminal intents remain pending until matching administrative recovery and commercial validation. See ADR-0025.

### Direct authenticated reconciliation (Linux)

Configure createOfflineHttpsTransport with an exact HTTPS origin, register UUID, enrollment UUID, private credential file and getAccessToken callback returning the active cashier session. Optionally pass the authorized CA certificate for a private installation. The transport never follows redirects, uses normal hostname/certificate verification, rejects oversized requests/receipts, and sends only canonical reconciliation fields; it chooses the fixed or budget reconciliation endpoint internally. Pass this function to OfflineSyncCoordinator. Its deadline and receipt binding remain authoritative; rejection, aborted connections, malformed or non-200 replies remain uncertain, never sales or stock releases.

The integration laboratory terminates actual TLS on an ephemeral loopback gateway forwarding exclusively to the actual API/PostgreSQL. It verifies rejection of untrusted certificates, bad credential scope, wrong origin and redirects, then deliberately drops the real socket after a committed sale and proves the exact retry yields one sale. Flexible budget replay also uses the same HTTPS client. This is not a deployed gateway; trust configuration and physical custody remain operational acceptance items. No production secrets or destination are included.

### Automatic durable retry
Use runOfflineRetryLoop with the authenticated coordinator and a caller-owned AbortSignal. Defaults: 15 seconds initial exponential delay, capped at five minutes; one sequential bounded cycle (20 attempts) and one-second polling. The queue claims the oldest eligible intent in one SQLite write transaction, persisting the attempt before network I/O. The attempt count and last updated time survive restart; the delay is longer than the configured transport deadline. A reviewed-pending result remains uncertain with an immutable reason event, never sold or released. Quarantined and acknowledged intents are not selected. An earlier uncertainty outcome cannot overwrite a later attempt. The scheduler stops accepting new work on abort; current bounded transport completes without inventing an acknowledgment. An OS service, target terminal and network credentials are not installed automatically.
