# ADR-0016 — Atomic catalog import and cancellation of outstanding purchases

Status: scoped B03/B06/B10 laboratory acceptance; remaining contract criteria unchanged.

The existing authenticated ADMIN supply command now accepts an atomic batch of 1–50 new products. Each row has its explicit UUID, SKU, category, base unit, current price in integer minor units, minimum/maximum and up to five codes. Product/code uniqueness, foreign keys and valuation constraints apply; an invalid row rolls back the whole batch. Initial price version is 1 and stock starts at zero. Import is create-only, not an overwrite, migration of legacy stock or fiscal classification. Replay with identical command ID/payload returns the original result; mismatched replay is rejected.

Purchase cancellation applies only to quantities still pending receipt, not to existing received goods or accrued liabilities. It locks all order lines in stable product order and records a single immutable cancellation with administrator identity, request and reason. The receive path checks cancellation under its line lock. A fully received or already cancelled order cannot be cancelled again under a new command. The purchase report distinguishes received, cancelled and outstanding quantities. Replenishment excludes cancelled outstanding units. Cancellation never posts a fictitious supplier refund, inventory movement or payable reduction. Actual supplier returns, credit terms and invoicing remain separate residual requirements.

The original 14 migrations remain byte-identical. Migration 0015 is additive; only the affected canonical SQL functions are replaced. HTTP contract/SDK regenerated. Tests cover role denial, atomic duplicate-code rollback, exact price/zero stock, replay, cancellation of partial receipts, liability and stock preservation, forecast correction, immutable audit and concurrent cancellation/receipt. No fiscal or provider acceptance is inferred.

B03 still requires applicable tax policy (D03) and final acceptance. B06 still requires actual supplier returns and credit/invoice scope. B10 still requires operational load/notifications. No contract is declared CLOSED_PASS.
