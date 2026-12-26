# ADR-0004 — Historical returns, physical counts, supplier liabilities and period finance
Status: laboratory implementation. No full B05/B06/B07/B08/B09/B16 closure.

The fifth canonical migration preserves migrations 0001–0004 byte-for-byte. Three additional immutable tables record cash refunds, physical lot counts and recorded supplier payments. Existing stock, lot and cash transaction boundaries remain authoritative. ADMIN permission, store/tenant scope and shared durable command idempotency are enforced in the database.

## Cash refunds
One request identifies an original sale line, original physical lot, quantity, current open cash shift and explicit resellable attestation. The operator must verify the returned item and lot physically. The original line is locked; aggregate refunded quantity, amount and historical cost cannot exceed that line or its original lot allocation. Cumulative exact rounding eliminates partial-refund drift. Reinstatement restores the original lot and historical cost, not a new purchase or current cost. Expired lots, unknown historical cost, unavailable cash, wrong lot and excess quantities fail closed. The current cash shift locks serialize refunds with checkout and closing. The close formula subtracts refunds once; original closed shifts and sales remain immutable. Full line reversal is obtained by refunding all its quantities, possibly across multiple lot requests; no atomic entire-sale cancellation or damaged/no-restock refund is claimed. Physical cash handover requires operator execution; no electronic refund was sent.

## Counts
The administrator submits the observed stock version, existing lot, counted quantity and reason. Stale versions fail. Negative adjustments remove proportional weighted average value; positive adjustments require explicitly documented added cost (not inferred). No-change counts are audited without an artificial stock movement. Changes and valuation are atomic. New or unidentified lots and opening legacy reconciliation remain separate contracts.

## Supplier liabilities
Recognized liability in this slice equals received purchase cost minus recorded external payments. Payments are immutable, positive, reference-unique per store and serialized per order; no overpayment. This is a bookkeeping record of a payment already made externally, not payment initiation, bank confirmation, invoice acceptance or tax accounting. No till debit is created. Purchase cancellation, returns to supplier, credit notes, due dates and verified bank reconciliation remain outstanding.

## Finance
Date interval inclusive, maximum 366 days, provisional Colombia timezone America/Bogota. A single aggregate statement reports gross sales, refunds booked in period, net sales, known net historical cost, unknown cost-line count, gross margin only when all sale-line costs are known, waste, signed adjustment, cash expenses, received purchase cost and recorded external supplier payments. Refunds use their event date, not the original sale date. Purchases/payments are not counted as expenses by default. Gross margin is not net profit. Lifetime product report retains existing gross-sales fields and separately exposes refunds, returned cost and stock version. Net margin across unknown-cost legacy sales remains NULL.

## HTTP
POST /v1/reconciliation/commands (refund, count, supplier-payment); GET /v1/reconciliation/liability?orderId=...; GET /v1/finance/period?from=...&to=.... OpenAPI and typed SDK remain generated from the contracts. Prisma maps 31 real models.

## Residual work
Per-terminal owned reservations and tracked-stock consumption, mixed/externally confirmed payment tenders, damaged or unidentified returns and full cancellation, opening reconciliation, accounts payable invoice/credit workflows, complete operating profit reports and identity provisioning/recovery. All remaining product, fiscal, hardware and production gates remain required. No production activation or use of real financial/customer data.
