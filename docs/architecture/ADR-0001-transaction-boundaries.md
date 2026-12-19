# ADR-0001 — Retail transaction boundaries

Status: accepted for the isolated F01 implementation; production acceptance pending.
Date: 2026-12-17.

## Decision

Use a modular NestJS/TypeScript monolith with PostgreSQL as the authoritative commercial data store. Preserve database-enforced invariants in versioned SQL migrations, including functions, constraints, append-only ledgers and a transactional outbox. Prisma will map the relational models and call the functions through parameterized queries; it must adopt this migration history rather than create a competing schema. No application server, authentication service, Prisma client or HTTP endpoint is claimed complete by this ADR.

All amounts are signed 64-bit smallest currency units, with arbitrary-precision intermediate arithmetic and explicit overflow checks. Initial laboratory currency: COP, scale 2; fiscal and physical cash denomination policies await D03. All stock quantities use integral each or grams; a weighted line is priced per kilogram and rounded once using half-away-from-zero. Unit conversions must be exact. API serialization uses decimal strings, never floating-point JSON numbers for financial or inventory fields.

## Alternatives

- Application-only constraints: rejected because multiple workers, direct database access and concurrent requests can violate invariants.
- Microservices and distributed checkout: deferred because the first deployment needs one atomic boundary for stock, sale and cash, not cross-service compensation.
- Floating-point money or weight: rejected for nondeterministic rounding and reconciliation errors.
- Mutable inventory history: rejected; a compensating movement preserves auditability.

## Consequences

A successful cash checkout creates sale, line snapshots, stock movements and cash ledger entries in one PostgreSQL transaction. A failed line or insufficient cash leaves none of them committed. A close serializes with checkout on the shift row and records one outbox event. Idempotency uses a scoped request UUID and exact immutable input comparison. Concurrent requests serialize on scoped request locks and balance rows; multiple products are processed in stable order. The database returns prior results on identical replay, not current balance.

Tenant/store composite keys prevent cross-tenant references. Staff membership is validated in the database, but it does not authenticate the actor: the future API must derive actor/tenant/store from authenticated sessions and grant only narrowly scoped functions to a dedicated runtime role. The stock function is not an external cashier endpoint. All tests use synthetic data in a networkless disposable PostgreSQL container.

## Forward work

The implemented cash kernel is deliberately tax-neutral laboratory scope. B02 requires real identity, password hashing, MFA, revocation, application authorization, database runtime roles/read isolation. B03 requires complete catalog and price administration. B04/B05 require lots/FEFO, cost accounting, dedicated reservations by terminal and full inventory policies. B06 requires real purchase order/receipt accounting. B07/B08 require fiscal rules, discounts authorization, suspended sales, refunds, external/mixed payment confirmation, blind close UI/API and daily consolidation. B09 needs cost and financial reporting. B16 needs Prisma adoption, migration/restore certification and operational DB hardening. Do not expose the kernel as a production API until these boundaries are fulfilled.
