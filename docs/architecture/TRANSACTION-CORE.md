# Transaction core — implemented F01 slice

Historical F01-DIRECT-001 scope. A later authenticated NestJS/Prisma API now exposes part of this kernel; see [ADR-0002](ADR-0002-authenticated-api.md). The historical boundary notes below remain evidence of the original slice.

## Modules and dependency direction

```mermaid
flowchart LR
  API["Future authenticated NestJS API"] --> DOMAIN["Exact TypeScript domain"]
  API --> PORT["Future Prisma adapter"]
  PORT --> PG["PostgreSQL transaction functions"]
  PG --> BAL["Stock balance + append-only Kardex"]
  PG --> SALE["Immutable cash sale + price snapshots"]
  PG --> CASH["Cash shift + cash ledger"]
  CASH --> OUTBOX["Durable close outbox"]
  OUTBOX --> WORKER["Future PDF / WhatsApp worker"]
```

Solid arrows describe target dependencies; only the TypeScript domain, PostgreSQL functions and outbox insertion are implemented in this slice. No NestJS routes or delivery worker exist yet.

```mermaid
erDiagram
    TENANT ||--o{ STORE : owns
    TENANT ||--o{ STAFF : employs
    TENANT ||--o{ PRODUCT : owns
    STAFF ||--o{ STAFF_STORE : assigned
    STORE ||--o{ STAFF_STORE : permits
    PRODUCT ||--o{ PRODUCT_CODE : identifies
    PRODUCT ||--o{ PRODUCT_PRICE : priced
    STORE ||--o{ PRODUCT_PRICE : prices
    PRODUCT_PRICE ||--o| CURRENT_PRICE : selects
    STORE ||--o{ STOCK_BALANCE : contains
    PRODUCT ||--o{ STOCK_BALANCE : tracks
    STOCK_BALANCE ||--o{ STOCK_MOVEMENT : records
    STORE ||--o{ REGISTER : operates
    REGISTER ||--o{ CASH_SHIFT : opens
    CASH_SHIFT ||--o{ SALE : receives
    SALE ||--o{ SALE_LINE : snapshots
    STOCK_MOVEMENT ||--o| SALE_LINE : supports
    CASH_SHIFT ||--o{ CASH_MOVEMENT : records
    STORE ||--o{ OUTBOX : emits
```

## Implemented command contracts

| Command | Inputs | Atomic result |
| --- | --- | --- |
| apply_stock_movement | trusted tenant, store, product, request UUID, actor, kind, quantity, reason | stock balance/version and immutable movement |
| open_cash_shift | trusted tenant/store, register, actor, request UUID, initial cash | one open shift per register and actor |
| checkout_cash | trusted tenant/store, shift, actor, request UUID, product/quantity/price-version lines, received cash | immutable sale and lines, stock debits and cash ledger entry |
| record_cash_movement | trusted tenant/store, shift, admin actor, request UUID, kind, amount, reason | one immutable cash entry/withdrawal/expense |
| close_cash_shift | trusted tenant/store, shift, actor, request UUID, blind counted cash | expected/counted/difference snapshot and exactly one close outbox event |

Prices are read from the authoritative current-price reference; clients supply only expected versions, never line totals. The price history and sale snapshots are immutable. Replaying a cash sale after closing the shift returns the original sale, while a new sale is denied. Conflicting replay inputs fail. Concurrent checkout versus close serializes; closure includes committed sales or denies later checkout. Only the cashier who opened a shift may sell on it; an authorized administrator may close it. Manual cash movements are administrator-only in this slice.

## Error semantics

Database errors are stable symbolic messages with SQLSTATE classes; the future API must translate them into typed RFC 9457-style problem responses without leaking internal database details. Validation: INVALID_STOCK_COMMAND, INVALID_CHECKOUT_LINE; authorization: STOCK_ACTOR_FORBIDDEN, STOCK_ROLE_FORBIDDEN, SHIFT_FORBIDDEN; conflicts: IDEMPOTENCY_CONFLICT, STALE_PRICE, SHIFT_CLOSED; integrity: INSUFFICIENT_AVAILABLE_STOCK. Never retry a conflicting payload as if it were a successful replay.

## Remaining contracts

No full B01-B23 acceptance is declared. There is no HTTP/OpenAPI implementation, external payment confirmation, fiscal validation, cost calculation, purchase orders, physical hardware acceptance, per-terminal reservation ownership, full refunds or WhatsApp delivery. The outbox only persists a close event. The application adapter must enforce authenticated session identity and use parameterized commands; do not grant the low-level stock function to a public client or general cashier API. This slice is an implementation foundation, not a deployable POS.
