# PostgreSQL laboratory

Two forward-only SQL migrations create the retail transaction kernel. They are canonical initial history, not an alternative to Prisma; the future Prisma adapter must adopt them. Do not apply them to any existing product database.

Run `pnpm test:database` (or `python3 database/tests/test_stock.py`). The harness starts one disposable PostgreSQL container by immutable image digest, with no published ports and no network, applies migrations in lexical order, creates synthetic fixtures and exercises actual SQL including concurrent sessions. Trust authentication is permitted solely inside this isolated test container. Container cleanup targets its randomly generated name. No production credentials or data are used.

Run `pnpm typecheck` and `pnpm test:domain` for exact TypeScript arithmetic. See [ADR-0001](../docs/architecture/ADR-0001-transaction-boundaries.md) and [transaction contracts](../docs/architecture/TRANSACTION-CORE.md). Production PostgreSQL roles, TLS, backups, migrations through Prisma, RLS/read isolation and staging remain required. Do not expose the database functions until the authentication/application boundary is implemented and verified.

## Additive identity and Prisma adoption
The third SQL migration creates the authenticated API boundary without changing the original migrations. `database/migrate.py` preserves canonical ordering and SHA-256 journal entries under a database advisory lock. The API laboratory verifies upgrade of a historical sale, replay, divergent histories and checksum rejection, then runs actual HTTP requests using a non-login schema owner and a restricted runtime login. See [API laboratory](../apps/api/README.md). Do not run Prisma migrations or db push against the authoritative SQL schema.

## Fourth migration
Adds purchase orders/receipts, stock lots, immutable allocations and valuation. Existing SQL history remains unchanged; Prisma maps 28 tables. See [ADR-0003](../docs/architecture/ADR-0003-supply-valuation.md). The same stock and sale transaction remains authoritative.

## Fifth migration
Adds immutable sale refunds, inventory counts and supplier payments, and extends the existing valuation and closing functions additively. Prisma maps 31 tables. See [ADR-0004](../docs/architecture/ADR-0004-reconciliation.md).

## Sixth migration
Adds five suspended-cart and reservation journal tables, lot reserved quantities, a bounded expiry primitive and daily cash aggregation. Prisma maps 36 tables. See [ADR-0005](../docs/architecture/ADR-0005-suspended-cart.md).

## Seventh migration
Adds payment confirmations, unapplied reversals and sale-payment links; generalizes cash arithmetic while preserving historical sales. The separate verifier grant script is not part of POS runtime grants. Prisma maps 39 tables. See [ADR-0006](../docs/architecture/ADR-0006-mixed-tenders.md).
