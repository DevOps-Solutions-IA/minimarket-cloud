# offline-terminal (F01 / B14 partial)

Zero-dependency durable terminal-local SQLite journal for synthetic cash-only offline checkout intents, implemented with Node.js `v22.22.2` built-in `node:sqlite`.

## Implemented Scope

- **Explicit store/terminal identity**: `OfflineTerminalQueue.open` binds the SQLite journal to an immutable `(tenantId, storeId, terminalId)` identity and fails closed (`IDENTITY_MISMATCH`) if reopened or called with a different identity.
- **Exact integer pricing and quantities**: Rejects JS `number` values for monetary/quantity/version fields (`INVALID_INPUT`), enforces signed 64-bit integer (`BigInt`) bounds, stores immutable versioned `catalog_prices` (`EACH` / `GRAM`), rejects stale or unavailable price versions, and computes line totals with round-half-away-from-zero (`roundRatio`), matching `packages/domain/src/commerce.ts` and `database/migrations/0002_cash_checkout.sql`.
- **Preallocated per-product stock budget**: `stock_allocations` tracks bounded terminal stock leases with `expires_at_ms` and atomic `BEGIN IMMEDIATE` consumption ordered by earliest expiry. Explicitly marks `isGlobalAuthority: false` — local stock budget is never treated as global store authority.
- **Cash-only offline boundary**: Rejects offline electronic or mixed tenders (`CARD`, `TRANSFER`, `MIXED`, `paymentIds`, `tenders`, `cardToken`, etc.) with `OFFLINE_ELECTRONIC_PAYMENT_REJECTED`.
- **Persistent immutable intent & idempotent replay**: Core fields of `checkout_intents`, `checkout_intent_lines`, and `intent_events` are protected by SQLite `BEFORE UPDATE` / `BEFORE DELETE` triggers. Exact request replays return the persisted intent without re-consuming stock; same `requestId` with modified payload fails with `IDEMPOTENCY_CONFLICT`.
- **Status lifecycle & uncertain replay**: Supports `pending`, `uncertain`, `conflict` (`quarantined: true`), and `acknowledged`. `prepareReplay` / `markUncertain` allows safe retries after `uncertain` results (including across close/reopen restarts) using the exact same `requestId` and `payloadHash` without double stock consumption.
- **Conflict quarantine & authoritative reconciliation**: Quarantined `conflict` intents do **not** release local stock budget automatically. Clearing quarantine or restoring budget requires `reconcileConflict` with explicit `authority: "SERVER_RECONCILIATION"` and a `reconciliationId`.
- **Shift/terminal close guard**: `closeShift` rejects closing (`UNRESOLVED_OFFLINE_INTENTS`) while any `pending`, `uncertain`, or unreconciled `conflict` intent exists.
- **Bounded inputs**: Enforces UUID format, canonical integer strings/BigInt bounds, line count (`1..100`), duplicate-product rejection, bounded text lengths, strict object keys, and configurable `maxUnresolvedIntents`.

## Verification

```bash
node --test services/offline-terminal/queue.test.mjs
```

All tests use synthetic data and isolated temporary SQLite databases that are removed after each test completes.

## Experimental Status and Limitations (B14 remains PARTIAL)

1. **Node.js `node:sqlite` experimental status**: Built on Node `v22.22.2` `node:sqlite` (`DatabaseSync` with `readBigInts: true`), which currently emits `ExperimentalWarning: SQLite is an experimental feature and might change at any time`. API and stability guarantees are subject to upstream Node.js changes.
2. **Server-side lease issuance and batch import**: authenticated API reserves known cash quotes in PostgreSQL; `importQuoteBatch` stores all quotes and their allocation bindings transactionally in SQLite. It assumes an authenticated trusted transport, does not enroll or authenticate hardware, and is not an arbitrary flexible stock lease. Flexible central budget, late-sale exceptions, trusted enrollment/revocation and physical acceptance remain open.
3. **No network sync or retry daemon**: `prepareReplay`, `acknowledgeIntent`, `quarantineConflict`, and `reconcileConflict` model the local state machine only; there is no HTTP/socket sync client, authentication token handling, or backoff scheduler.
4. **No real device acceptance**: Verified only in a synthetic local Node.js test harness (including close/reopen restart and `node:worker_threads` WAL concurrency), not on physical POS terminals or power-loss hardware tests. Real isolated HTTP/PostgreSQL replay is tested in the API laboratory.

### Centrally reserved flexible grants (B14)
Use the authenticated online budget response with importBudgetGrant. Supply budgetId to enqueueCashCheckout; the immutable payload then binds the grant. Only matching grant allocations, cashier, shift, price and expiry are eligible. Repeat import is idempotent and persists through restart. General local allocations and fixed quote allocations cannot be used as that grant. See ADR-0024 for the authority boundary; trusted device provisioning and physical acceptance remain open.
