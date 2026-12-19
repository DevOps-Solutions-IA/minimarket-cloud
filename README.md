<div align="center">

# MINIMARKET CLOUD
### Enterprise Retail & Fresh Produce Management

**DevOps Solutions IA**

[![Governance](https://github.com/DevOps-Solutions-IA/minimarket-cloud/actions/workflows/governance.yml/badge.svg?branch=main)](https://github.com/DevOps-Solutions-IA/minimarket-cloud/actions/workflows/governance.yml)
![Architecture](https://img.shields.io/badge/architecture-modular%20monolith-0f766e)
![Delivery](https://img.shields.io/badge/delivery-backend%20first-2563eb)
![Status](https://img.shields.io/badge/product-in%20development-amber)

**Una sola plataforma para vender, controlar inventario y dirigir el negocio desde cualquier lugar.**

[Arquitectura](governance/PRODUCT.md) · [Ingeniería](governance/ENGINEERING.md) · [Gobernanza](governance/WORKFLOW.md) · [Continuidad](memory/ACTUAL.json)

</div>

---

## Visión

Plataforma cloud especializada en minimarkets y fruver: POS por unidad y peso, inventario transaccional, compras, caja, rentabilidad y cierre diario PDF por WhatsApp. Dos roles humanos: administrador y cajero. Diseño responsive, operación offline controlada y hardware comercial.

| Operación | Administración | Integraciones |
| --- | --- | --- |
| POS y pagos mixtos | Kardex, lotes, mermas | Lector de códigos |
| Caja y arqueo ciego | Compras y proveedores | Báscula y tara |
| Ventas por peso | Finanzas y reposición | Impresión térmica |
| Contingencia offline | Alertas y auditoría | WhatsApp y PDF |

## Arquitectura objetivo

```mermaid
flowchart TB
    A[Administrador / Cajero] --> W[Web responsive y terminal POS]
    W --> API[API modular NestJS]
    W <--> H[Hardware Bridge Rust / SQLite]
    H --> D[Escáner / Báscula / Impresora]
    API --> DB[(PostgreSQL)]
    API --> O[Outbox transaccional]
    O --> Q[Redis / Workers]
    Q --> P[PDF / WhatsApp / Fiscal]
    API --> M[Observabilidad / AWS]
```

## Implemented transaction core

The first F01 laboratory slice provides exact monetary and weight arithmetic, PostgreSQL stock ledger and reservations, atomic cash checkout, immutable sale snapshots, shift opening/closing and a durable close event. The API, authentication, fiscal rules, external payments, full inventory costing, and production deployment are not yet complete.

[Transaction contracts and ER diagram](docs/architecture/TRANSACTION-CORE.md) · [Architecture decision](docs/architecture/ADR-0001-transaction-boundaries.md) · [PostgreSQL laboratory](database/README.md)

```bash
pnpm install --frozen-lockfile --ignore-scripts
pnpm typecheck
pnpm test:domain
pnpm test:database
```

## Authenticated backend API

The first NestJS API slice now exposes authenticated identity, paginated catalog, cash opening, cash checkout, administrative cash movements and blind closing. Prisma maps 18 actual PostgreSQL models; SQL remains the authoritative migration and transaction layer. Passwords use Argon2id, administrators require TOTP, sessions are opaque and revocable. The generated OpenAPI 3.1 contract and typed SDK are checked for drift.

[API laboratory](apps/api/README.md) · [OpenAPI v1](docs/api/openapi.v1.json) · [SDK](packages/api-client/src/client.ts) · [Identity and migration ADR](docs/architecture/ADR-0002-authenticated-api.md)

No production deployment, default credentials, external payment confirmation or fiscal acceptance is claimed. Identity provisioning, distributed throttling and remaining product contracts are pending.

## Supply, inventory and historical cost

The fourth canonical migration adds supplier orders, partial receipts, tracked lots, FEFO sale allocation and exact moving weighted average valuation. Authenticated administrators manage products, price versions, suppliers and purchase receipts. Cash checkout retains its original atomic boundary and records immutable historical COGS where valuation is known. Legacy unvalued stock remains explicitly unknown. No fictitious historical costs.

[Supply and valuation ADR](docs/architecture/ADR-0003-supply-valuation.md) · [OpenAPI v1](docs/api/openapi.v1.json)

## Commercial reconciliation

The fifth canonical migration adds cash refunds linked to the original sale and lot, physical count adjustments with stock-version checks, supplier liabilities and recorded payments, and date-filtered financial aggregates. Refunds preserve historical cost and reduce current cash-shift expected totals. Unknown legacy margin stays unknown.

[Reconciliation ADR](docs/architecture/ADR-0004-reconciliation.md) · [OpenAPI v1](docs/api/openapi.v1.json)

## Suspended carts and daily cash

Tracked lots can be reserved by the authenticated shift owner. Suspended carts support recovery, transactional cash checkout, expiry and release while preserving valuation. Closed shifts can be consolidated by business day. Mixed payment confirmation and final daily closure remain pending.

[Reservations and daily cash ADR](docs/architecture/ADR-0005-suspended-cart.md)

## Mixed tenders and payment reconciliation

The seventh canonical migration supports cash plus independently attested card and transfer tenders, single-use confirmations and exact cash change. Unapplied funds are retained and require resolution before closing an open shift. The laboratory uses a separate synthetic issuer; actual provider verification and completed-sale electronic refunds are still external and functional gates.

[Payment architecture ADR](docs/architecture/ADR-0006-mixed-tenders.md)

## Operational closure and identity lifecycle

Migration 0008 adds full-sale cancellation with tender-aware refunds, mixed suspended checkout, immutable elapsed-day snapshots, scoped staff management, administrator emergency recovery and PostgreSQL-backed net sales analytics. Laboratory payment attestations are synthetic, not real bank settlement; partial electronic refunds and persistent alert transitions remain pending.

[Operational architecture ADR](docs/architecture/ADR-0007-operational-closure.md)

## Financial continuity, alerts and recovery

Partial mixed refunds use independent attestation and original tender caps. Late financial facts are versioned without overwriting immutable daily closures. Gross margin ranking and persistent stock/expiry alert transitions are available. The isolated recovery laboratory verifies PostgreSQL backup and restore, ownership/permissions, TLS 1.3 and negative authentication controls.

[Financial continuity ADR](docs/architecture/ADR-0008-financial-continuity.md)

## Replenishment and WhatsApp transport

Versioned per-product replenishment policies use net sales, free unexpired stock, outstanding receipts and shelf-life limits. Suggestions do not automatically create orders. The owner selected the Baileys-based WhatsApp provisioner; its actual adapter and authorized delivery acceptance remain pending.

[Replenishment ADR](docs/architecture/ADR-0010-replenishment.md) · [WhatsApp transport decision](docs/architecture/ADR-0009-whatsapp-transport.md)

## Closure documents

New closures capture immutable financial and inventory facts and support private, deterministic PDF downloads with a SHA-256 header. Daily capture emits a durable outbox event for future Baileys delivery. Actual transport and operational document storage remain pending.

[Closure report ADR](docs/architecture/ADR-0011-closure-reports.md)

## Document delivery and offline terminal

The daily closure delivery queue has explicit versioned targets, scoped worker claims, retry limits and uncertain-outcome quarantine. Actual Baileys connection and authorized delivery are still pending.

The terminal-local SQLite journal supports exact cash-only intents, stock budgets, immutable versioned pricing, restart, idempotent replay and conflict quarantine. It is not yet connected to authoritative server leases or a synchronization service.

[Delivery architecture](docs/architecture/ADR-0012-document-delivery.md) · [Offline terminal](services/offline-terminal/README.md)

## Isolated API runtime and local hardware service

The backend has a pinned-base non-root Docker runtime with isolated connectivity/recovery tests and bounded readiness. The Rust local hardware executable offers a private Unix-domain socket, version handshake and disconnected-device status; physical adapters and browser authentication are not yet accepted.

[Runtime lab](infra/api/README.md) · [Hardware IPC](services/hardware-service/README.md)

## Authoritative offline reconciliation, Baileys and cloud blueprint

One preplanned offline cash intent can be reserved by PostgreSQL, queued in SQLite and reconciled with an exact idempotent receipt. Expired uncertain stock is retained pending verified resolution. The Baileys PDF adapter distinguishes server acknowledgement from delivery and never automatically resends an uncertain result. A disabled-by-default AWS Terraform blueprint has static and mock-plan acceptance; real provider/session/cloud activation is not certified.

[Offline authority](docs/architecture/ADR-0014-offline-authority.md) · [Baileys adapter](docs/architecture/ADR-0015-baileys-transport.md) · [AWS blueprint](infra/aws/README.md)

## Commercial completion

Catalog import creates a bounded atomic batch with explicit prices, code uniqueness and zero tracked starting stock. Pending purchase quantities can be cancelled immutably without erasing receipts or supplier liabilities; replenishment excludes them.

[Commercial ADR](docs/architecture/ADR-0016-commercial-completion.md)

## Supplier return and purchase conversion

Original-lot returns against outstanding supplier debt are immutable and bounded by free stock, receipt quantity and unpaid balance. Credits and moving-average carrying value are separated in financial reports. Receipts support exact rational conversion to canonical quantity with retained input factors.

[Supplier return ADR](docs/architecture/ADR-0017-supplier-return-conversion.md)

## Commercial contracts and measured performance

Online discounts require an exact, expiring administrator approval. New sales retain immutable commercial non-fiscal receipt snapshots and deterministic PDFs. Supplier packaging conversions are versioned; an explicitly configured weighted-label format resolves PLU and grams. Supplier credits against paid orders are recoverable balances, not fictional cash. Recorded operating result separates external expenses and supplier recoveries. An isolated real HTTP benchmark measures latency and reconciliation without changing production thresholds.

[Commercial contracts ADR](docs/architecture/ADR-0018-commercial-contracts.md) · [Performance capture](tools/performance/README.md)

## Commercial reconciliation

Online suspended carts support exact approved discounts. Historical commercial receipts distinguish reconstructed immutable monetary facts from missing descriptive metadata. External expense reversals and same-supplier credit offsets are append-only, bounded and separately reconciled without inventing cash movements.

[Reconciliation ADR](docs/architecture/ADR-0019-commercial-reconciliation.md)

## Inventory, operations and offline

Historical stock may be adopted only from a reconciled, documented homogeneous lot. Confirmed same-tenant transfers carry exact source value and preserve lot provenance. Scoped operational status and bounded process telemetry expose durable queue failures without recipient data. Multiple exact offline cash quotes can be reserved atomically. Application SBOM tooling inventories installed production packages from the built image.

[Architecture](docs/architecture/ADR-0021-inventory-operations-offline.md) · [Operations runbook](docs/operations/OPERATIONS-RUNBOOK.md) · [Supply chain](tools/supply-chain/README.md)

## Delivery roadmap

| Fase | Alcance | Puerta de salida |
| --- | --- | --- |
| F01 | Backend & Infrastructure — 23 contratos | API, datos, hardware, integraciones y staging certificados |
| F02 | Frontend & Premium UI/UX — 20 contratos | Experiencia real y regresión integral; entrega autorizada |

El producto está en desarrollo. El badge de gobernanza acredita únicamente el control inicial, no la disponibilidad comercial.

## Adaptive AI execution

[Resource and model routing policy](governance/AI-EXECUTION.md) · deterministic local tools first, risk-based reasoning, compact evidence-driven context. The selector recommends a model without making an inference request. [Adaptive Model Orchestrator](governance/ORCHESTRATOR.md) handles sequential Codex work packages, private token accounting and resumable local checkpoints. Run the dry plan with `python3 scripts/orchestrator.py`; real model calls require `--run`.

## Engineering cockpit

- [Master Prompt](governance/MASTER-PROMPT.md) · [Especificación comercial](governance/PRODUCT.md) · [Perfil de aceptación](governance/ACCEPTANCE.md)
- [Contratos JSON](governance/phase-contracts.json) · [Estado](memory/ACTUAL.json) · [Decisiones](memory/OPEN-DECISIONS.json)
- [Codex](AGENTS.md) · [Claude Code](CLAUDE.md) · [Gemini CLI](GEMINI.md)
- [Inicio F01](prompts/F01.md) · [Inicio F02](prompts/F02.md) · [Recuperación](prompts/RESUME-CHAT.md)

```bash
python3 scripts/preflight.py
python3 scripts/verify_governance.py
python3 -m unittest discover -s tests -v
```

**BACKEND FIRST · FORWARD ONLY · NADA SE PIERDE · EVIDENCE FIRST**

© DevOps Solutions IA. Visibilidad pública temporal; no implica una licencia de uso o redistribución. No publicar secretos ni datos comerciales.

## Multi-provider execution

[Governed delegation](governance/MULTIAGENT.md) extends the existing Python orchestrator with scoped worktrees and independent provider holds. Antigravity CLI has a verified headless read-only smoke; code-writing acceptance remains task-specific. No automatic phase certification.

### Delegated backend slices

Antigravity delivered the pure TypeScript analytics kernel (B10 partial) and the dependency-free Rust hardware protocol kernel (B13 partial). Both were collected through the existing controller. API integration, persisted alerts, authenticated hardware service, durable queue and physical device acceptance remain pending. Rust formatting, Clippy and tests are included in CI.
