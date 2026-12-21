# Offline Sync Coordinator (B14 Partial, No Network)

Partial offline sync coordinator in `services/offline-sync/sync.mjs` using Node 22 ESM stdlib and `OfflineTerminalQueue` (`services/offline-terminal/queue.mjs`).

## Scope & Boundaries (Partial)

- **No network or HTTP**: uses an injected trusted `transport(payload, { signal })` function.
- **No server lease issuance or authoritative endpoint**: this module does not implement server-side lease issuance, stock allocation, or HTTP endpoints.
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
The injected authenticated transport must route a payload containing budgetId to /v1/offline/budget/reconcile. An exact bound PENDING_REVIEW response keeps the intent uncertain and replayable after administrative review; NO_PHYSICAL_SALE quarantines it for explicit local reconciliation, never acknowledges a sale. The existing exact authoritative ACK checks remain mandatory. No network credentials or production transport are supplied here.

Fixed quotes now also return scope-bound PENDING_REVIEW and NO_PHYSICAL_SALE dispositions. The coordinator leaves the former replayable and quarantines the latter for explicit local reconciliation. The transport must obtain the register proof separately from the local credential helper; no proof is stored in a canonical intent or sync journal. Revoked or replacement-terminal intents remain pending until matching administrative recovery and commercial validation. See ADR-0025.
