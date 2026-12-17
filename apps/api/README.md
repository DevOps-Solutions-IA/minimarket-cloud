# Minimarket Cloud API — F01 laboratory
Actual NestJS + Prisma + PostgreSQL service. Scope: authentication, current identity and logout, paginated catalog, cash shift opening, cash checkout, administrative cash movement and blind shift close. All commercial writes call existing transactional SQL; no direct table mutations.

## Reproduce
From repository root:
```bash
pnpm install --frozen-lockfile --ignore-scripts
pnpm test:api
pnpm check:contract
pnpm check:sdk
```
The API laboratory starts an isolated disposable PostgreSQL 16 container on an ephemeral loopback port. It upgrades an existing synthetic sale from migration 0002 to 0003, verifies old data, checksum rejection and history divergence, creates non-login owner and restricted runtime roles, generates Prisma Client and runs real HTTP tests. It removes only its own container. No real credentials are printed.

[OpenAPI 3.1](../../docs/api/openapi.v1.json) · [ADR-0002](../../docs/architecture/ADR-0002-authenticated-api.md) · [Typed SDK](../../packages/api-client/src/client.ts)

## Runtime configuration
`DATABASE_URL` must refer to a separately provisioned, least-privilege runtime login. `MFA_ENCRYPTION_KEY` is a private 32-byte random key encoded as lowercase hex, supplied via secret management, never Git. No default credentials. The runtime binds to loopback, and `/v1/health` is a liveness endpoint only. No exposed production server has been started. Production provisioning, TLS, distributed rate limits, audit and recovery remain explicit gates.

The canonical migration runner is `python3 database/migrate.py` using an explicitly selected psql environment. Do not run it against any existing database without verified migration history and authorization. Prisma is a mapping/parameterized access layer, not a second migration authority. The initial identities in tests are synthetic fixtures only; production account enrollment is not implemented in this slice.

## Supply and valuation slice
Three authenticated administrator endpoints now support supply commands, product valuation/lot snapshots and purchase status. See [ADR-0003](../../docs/architecture/ADR-0003-supply-valuation.md). The laboratory upgrades through migration 0004 and validates the complete purchase-to-sale cost cycle. Historical unknown cost stays NULL. Tracked reservations, returns and adjustments remain blocked until cost-aware contracts are implemented.

## Reconciliation slice
Three administrator endpoints support identified-lot cash refunds, version-checked physical counts, recorded external supplier payments, order liability and period finance. See [ADR-0004](../../docs/architecture/ADR-0004-reconciliation.md). Mixed payments, terminal reservations, complete returns and identity recovery remain pending.

## Suspended carts and daily cash
The cart command and held-cart endpoints support terminal-owned reservations and cash recovery. A bounded API worker releases due carts; the daily cash endpoint aggregates closed shifts. See [ADR-0005](../../docs/architecture/ADR-0005-suspended-cart.md) for limits and operational requirements.

## Mixed tenders
POST /v1/cash/checkout-mixed uses independent confirmation IDs; GET /v1/payments/daily separates confirmation disposition and sale-date amounts. See [ADR-0006](../../docs/architecture/ADR-0006-mixed-tenders.md). Synthetic issuer only; no real provider integration or external payment execution.
