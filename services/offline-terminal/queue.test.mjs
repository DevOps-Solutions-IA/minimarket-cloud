import test from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { join, dirname } from "node:path";
import { tmpdir } from "node:os";
import { randomUUID } from "node:crypto";
import { fileURLToPath, pathToFileURL } from "node:url";
import { Worker } from "node:worker_threads";
import { DatabaseSync } from "node:sqlite";

import {
  BASE_UNIT,
  INTENT_STATUS,
  MAX_I64,
  OfflineQueueError,
  OfflineTerminalQueue,
  RECONCILIATION_DECISION,
  computeLineTotalMinor,
  roundRatio,
} from "./queue.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const QUEUE_MODULE_URL = pathToFileURL(join(HERE, "queue.mjs")).href;

const IDENTITY = Object.freeze({
  tenantId: "11111111-1111-4111-8111-111111111111",
  storeId: "22222222-2222-4222-8222-222222222222",
  terminalId: "33333333-3333-4333-8333-333333333333",
});

const SHIFT_ID = "44444444-4444-4444-8444-444444444444";
const CASHIER_ID = "55555555-5555-4555-8555-555555555555";
const ADMIN_ID = "66666666-6666-4666-8666-666666666666";
const PRODUCT_A = "aaaaaaa1-aaaa-4aaa-8aaa-aaaaaaaaaaa1";
const PRODUCT_B = "bbbbbbb2-bbbb-4bbb-8bbb-bbbbbbbbbbb2";

function withTempDb(fn) {
  const dir = mkdtempSync(join(tmpdir(), "minimarket-offline-queue-"));
  const dbPath = join(dir, "terminal.sqlite");
  try {
    return fn(dbPath, dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

async function withTempDbAsync(fn) {
  const dir = mkdtempSync(join(tmpdir(), "minimarket-offline-queue-"));
  const dbPath = join(dir, "terminal.sqlite");
  try {
    return await fn(dbPath, dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

function assertQueueError(fn, expectedCode) {
  assert.throws(fn, (err) => {
    assert.ok(err instanceof OfflineQueueError, `Expected OfflineQueueError, got ${err?.name}: ${err?.message}`);
    assert.equal(err.code, expectedCode);
    return true;
  });
}

function seedProduct(queue, {
  productId = PRODUCT_A,
  priceVersion = 1n,
  baseUnit = BASE_UNIT.EACH,
  priceMinor = 2500n,
  allocatedQty = 10n,
  expiresAtMs = 2000000n,
  nowMs = 1000000n,
} = {}) {
  queue.upsertCatalogPrice({
    productId,
    priceVersion,
    baseUnit,
    priceMinor,
    effectiveAtMs: nowMs,
    nowMs,
  });
  queue.grantStockAllocation({
    allocationId: randomUUID(),
    productId,
    allocatedQty,
    expiresAtMs,
    nowMs,
  });
}

test("explicit store/terminal identity is persisted and verified across reopen", () => {
  withTempDb((dbPath) => {
    const q1 = OfflineTerminalQueue.open(dbPath, { ...IDENTITY, nowMs: 1000n });
    assert.deepEqual(q1.identity, IDENTITY);
    seedProduct(q1, { nowMs: 1000n });
    const budget = q1.getProductBudget(PRODUCT_A, 1000n);
    assert.equal(budget.isGlobalAuthority, false);
    assert.equal(budget.storeId, IDENTITY.storeId);
    assert.equal(budget.terminalId, IDENTITY.terminalId);
    q1.close();

    // Mismatched storeId or terminalId must fail closed.
    assertQueueError(
      () => OfflineTerminalQueue.open(dbPath, {
        ...IDENTITY,
        storeId: "99999999-9999-4999-8999-999999999999",
      }),
      "IDENTITY_MISMATCH",
    );
    assertQueueError(
      () => OfflineTerminalQueue.open(dbPath, {
        ...IDENTITY,
        terminalId: "99999999-9999-4999-8999-999999999999",
      }),
      "IDENTITY_MISMATCH",
    );

    const q2 = OfflineTerminalQueue.open(dbPath, IDENTITY);
    assertQueueError(
      () =>
        q2.enqueueCashCheckout({
          storeId: "99999999-9999-4999-8999-999999999999",
          shiftId: SHIFT_ID,
          cashierId: CASHIER_ID,
          requestId: randomUUID(),
          receivedMinor: 5000n,
          lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }],
          nowMs: 1500n,
        }),
      "IDENTITY_MISMATCH",
    );
    q2.close();
  });
});

test("exact integer arithmetic, GRAM half-up rounding, 64-bit bounds, and versioned prices", () => {
  assert.equal(roundRatio(5n, 2n), 3n);
  assert.equal(roundRatio(-5n, 2n), -3n);
  assert.equal(computeLineTotalMinor(BASE_UNIT.GRAM, 3333n, 1250n), 4166n);
  assert.equal(computeLineTotalMinor(BASE_UNIT.GRAM, 1n, 500n), 1n);
  assert.equal(computeLineTotalMinor(BASE_UNIT.GRAM, MAX_I64, 1000n), MAX_I64);
  assertQueueError(() => computeLineTotalMinor(BASE_UNIT.GRAM, MAX_I64, 1001n), "INTEGER_OVERFLOW");

  withTempDb((dbPath) => {
    const q = OfflineTerminalQueue.open(dbPath, { ...IDENTITY, nowMs: 1000n });
    seedProduct(q, {
      productId: PRODUCT_A,
      priceVersion: 1n,
      baseUnit: BASE_UNIT.GRAM,
      priceMinor: 3333n,
      allocatedQty: 5000n,
      expiresAtMs: 50000n,
      nowMs: 1000n,
    });
    seedProduct(q, {
      productId: PRODUCT_B,
      priceVersion: 1n,
      baseUnit: BASE_UNIT.EACH,
      priceMinor: 9000000000000000000n,
      allocatedQty: 5n,
      expiresAtMs: 50000n,
      nowMs: 1000n,
    });

    // Weighted line with canonical string inputs.
    const req1 = randomUUID();
    const sale1 = q.enqueueCashCheckout({
      shiftId: SHIFT_ID,
      cashierId: CASHIER_ID,
      requestId: req1,
      receivedMinor: "5000",
      lines: [{ productId: PRODUCT_A, quantity: "1250", priceVersion: "1" }],
      nowMs: "2000",
    });
    assert.equal(sale1.totalMinor, 4166n);
    assert.equal(sale1.receivedMinor, 5000n);
    assert.equal(sale1.changeMinor, 834n);

    // Large 64-bit integer amount near MAX_I64 without precision loss.
    const sale2 = q.enqueueCashCheckout({
      shiftId: SHIFT_ID,
      cashierId: CASHIER_ID,
      requestId: randomUUID(),
      receivedMinor: "9000000000000000005",
      lines: [{ productId: PRODUCT_B, quantity: 1n, priceVersion: 1n }],
      nowMs: 2100n,
    });
    assert.equal(sale2.totalMinor, 9000000000000000000n);
    assert.equal(sale2.changeMinor, 5n);

    // Combined overflow across two lines (each < MAX_I64, sum > MAX_I64) must fail atomically.
    const productC = randomUUID();
    seedProduct(q, {
      productId: productC,
      priceVersion: 1n,
      baseUnit: BASE_UNIT.EACH,
      priceMinor: 5000000000000000000n,
      allocatedQty: 2n,
      expiresAtMs: 50000n,
      nowMs: 1000n,
    });
    assertQueueError(
      () =>
        q.enqueueCashCheckout({
          shiftId: SHIFT_ID,
          cashierId: CASHIER_ID,
          requestId: randomUUID(),
          receivedMinor: MAX_I64,
          lines: [
            { productId: PRODUCT_B, quantity: 1n, priceVersion: 1n },
            { productId: productC, quantity: 1n, priceVersion: 1n },
          ],
          nowMs: 2200n,
        }),
      "INTEGER_OVERFLOW",
    );
    assert.equal(q.getProductBudget(PRODUCT_B, 2200n).activeRemainingQty, 4n);
    assert.equal(q.getProductBudget(productC, 2200n).activeRemainingQty, 2n);

    // Stale price rejection after newer priceVersion loaded; existing priceVersion immutable.
    assertQueueError(
      () =>
        q.upsertCatalogPrice({
          productId: PRODUCT_A,
          priceVersion: 1n,
          baseUnit: BASE_UNIT.GRAM,
          priceMinor: 4000n,
          nowMs: 2300n,
        }),
      "PRICE_VERSION_CONFLICT",
    );
    q.upsertCatalogPrice({
      productId: PRODUCT_A,
      priceVersion: 2n,
      baseUnit: BASE_UNIT.GRAM,
      priceMinor: 4000n,
      nowMs: 2400n,
    });
    assertQueueError(
      () =>
        q.enqueueCashCheckout({
          shiftId: SHIFT_ID,
          cashierId: CASHIER_ID,
          requestId: randomUUID(),
          receivedMinor: 5000n,
          lines: [{ productId: PRODUCT_A, quantity: 1000n, priceVersion: 1n }],
          nowMs: 2500n,
        }),
      "STALE_PRICE",
    );
    assertQueueError(
      () =>
        q.enqueueCashCheckout({
          shiftId: SHIFT_ID,
          cashierId: CASHIER_ID,
          requestId: randomUUID(),
          receivedMinor: 5000n,
          lines: [{ productId: PRODUCT_A, quantity: 1000n, priceVersion: 99n }],
          nowMs: 2500n,
        }),
      "PRICE_UNAVAILABLE",
    );

    q.close();
  });
});

test("restart durability via close/reopen preserves intents, stock budgets, events, and SQLite immutability", () => {
  withTempDb((dbPath) => {
    const reqPending = randomUUID();
    const reqUncertain = randomUUID();
    const reqConflict = randomUUID();

    const q1 = OfflineTerminalQueue.open(dbPath, { ...IDENTITY, nowMs: 1000n });
    seedProduct(q1, { allocatedQty: 10n, expiresAtMs: 50000n, nowMs: 1000n });

    q1.enqueueCashCheckout({
      shiftId: SHIFT_ID,
      cashierId: CASHIER_ID,
      requestId: reqPending,
      receivedMinor: 3000n,
      lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }],
      nowMs: 2000n,
    });
    q1.enqueueCashCheckout({
      shiftId: SHIFT_ID,
      cashierId: CASHIER_ID,
      requestId: reqUncertain,
      receivedMinor: 5000n,
      lines: [{ productId: PRODUCT_A, quantity: 2n, priceVersion: 1n }],
      nowMs: 2100n,
    });
    q1.markUncertain(reqUncertain, { reason: "network_timeout", nowMs: 2200n });

    q1.enqueueCashCheckout({
      shiftId: SHIFT_ID,
      cashierId: CASHIER_ID,
      requestId: reqConflict,
      receivedMinor: 8000n,
      lines: [{ productId: PRODUCT_A, quantity: 3n, priceVersion: 1n }],
      nowMs: 2300n,
    });
    q1.quarantineConflict(reqConflict, {
      errorCode: "STALE_PRICE",
      reason: "Server price updated to v2",
      nowMs: 2400n,
    });
    q1.close();

    // Reopen and verify all persistent state survived.
    const q2 = OfflineTerminalQueue.open(dbPath, IDENTITY);
    assert.equal(q2.getProductBudget(PRODUCT_A, 2500n).activeRemainingQty, 4n);
    assert.equal(q2.getIntent(reqPending).status, INTENT_STATUS.PENDING);
    assert.equal(q2.getIntent(reqUncertain).status, INTENT_STATUS.UNCERTAIN);
    const conflict = q2.getIntent(reqConflict);
    assert.equal(conflict.status, INTENT_STATUS.CONFLICT);
    assert.equal(conflict.quarantined, true);
    assert.equal(q2.listIntents({ status: "quarantined" }).length, 1);
    assert.equal(q2.listUnresolved(SHIFT_ID).length, 3);
    assert.equal(q2.getIntentEvents(reqUncertain).length, 2);
    q2.close();

    // Direct SQLite tampering must be blocked by immutability triggers.
    const raw = new DatabaseSync(dbPath);
    assert.throws(
      () => raw.prepare("UPDATE checkout_intents SET total_minor = 0 WHERE request_id = ?").run(reqPending),
      /IMMUTABLE_CHECKOUT_INTENT/,
    );
    assert.throws(
      () => raw.prepare("DELETE FROM checkout_intents WHERE request_id = ?").run(reqPending),
      /IMMUTABLE_CHECKOUT_INTENT/,
    );
    assert.throws(
      () => raw.prepare("UPDATE checkout_intents SET quarantined = 0 WHERE request_id = ?").run(reqConflict),
      /RECONCILIATION_REQUIRED_TO_CLEAR_QUARANTINE/,
    );
    raw.close();
  });
});

test("idempotent exact replay and conflicting duplicate detection", () => {
  withTempDb((dbPath) => {
    const q = OfflineTerminalQueue.open(dbPath, { ...IDENTITY, nowMs: 1000n });
    seedProduct(q, { allocatedQty: 2n, expiresAtMs: 5000n, nowMs: 1000n });

    const requestId = randomUUID();
    const first = q.enqueueCashCheckout({
      shiftId: SHIFT_ID,
      cashierId: CASHIER_ID,
      requestId,
      receivedMinor: 5000n,
      lines: [{ productId: PRODUCT_A, quantity: 2n, priceVersion: 1n }],
      nowMs: 2000n,
    });
    assert.equal(first.replayed, false);
    assert.equal(q.getProductBudget(PRODUCT_A, 2000n).activeRemainingQty, 0n);

    // Exact replay succeeds even after stock is 0, price updated, and allocation expired!
    q.upsertCatalogPrice({
      productId: PRODUCT_A,
      priceVersion: 2n,
      baseUnit: BASE_UNIT.EACH,
      priceMinor: 3000n,
      nowMs: 3000n,
    });
    const replay = q.enqueueCashCheckout({
      shiftId: SHIFT_ID,
      cashierId: CASHIER_ID,
      requestId,
      receivedMinor: "5000",
      lines: [{ productId: PRODUCT_A, quantity: "2", priceVersion: "1" }],
      nowMs: 9999n,
    });
    assert.equal(replay.replayed, true);
    assert.equal(replay.intentId, first.intentId);
    assert.equal(replay.payloadHash, first.payloadHash);

    // Conflicting duplicate payloads with same requestId must be rejected.
    const variants = [
      { receivedMinor: 6000n },
      { lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }] },
      { cashierId: ADMIN_ID },
      { shiftId: randomUUID() },
    ];
    for (const override of variants) {
      assertQueueError(
        () =>
          q.enqueueCashCheckout({
            shiftId: SHIFT_ID,
            cashierId: CASHIER_ID,
            requestId,
            receivedMinor: 5000n,
            lines: [{ productId: PRODUCT_A, quantity: 2n, priceVersion: 1n }],
            nowMs: 2000n,
            ...override,
          }),
        "IDEMPOTENCY_CONFLICT",
      );
    }
    q.close();
  });
});

test("preallocated stock exhaustion, expired allocation, and multi-line atomic rollback", () => {
  withTempDb((dbPath) => {
    const q = OfflineTerminalQueue.open(dbPath, { ...IDENTITY, nowMs: 1000n });
    seedProduct(q, {
      productId: PRODUCT_A,
      allocatedQty: 3n,
      expiresAtMs: 5000n,
      nowMs: 1000n,
    });
    // Add a second allocation with later expiry to test deterministic consumption order.
    q.grantStockAllocation({
      allocationId: randomUUID(),
      productId: PRODUCT_A,
      allocatedQty: 2n,
      expiresAtMs: 9000n,
      nowMs: 1000n,
    });
    seedProduct(q, {
      productId: PRODUCT_B,
      allocatedQty: 2n,
      expiresAtMs: 4000n,
      nowMs: 1000n,
    });

    // Multi-line failure (PRODUCT_B exhausted) must NOT deduct PRODUCT_A.
    assertQueueError(
      () =>
        q.enqueueCashCheckout({
          shiftId: SHIFT_ID,
          cashierId: CASHIER_ID,
          requestId: randomUUID(),
          receivedMinor: 50000n,
          lines: [
            { productId: PRODUCT_A, quantity: 4n, priceVersion: 1n },
            { productId: PRODUCT_B, quantity: 3n, priceVersion: 1n },
          ],
          nowMs: 2000n,
        }),
      "STOCK_BUDGET_EXHAUSTED",
    );
    assert.equal(q.getProductBudget(PRODUCT_A, 2000n).activeRemainingQty, 5n);
    assert.equal(q.getProductBudget(PRODUCT_B, 2000n).activeRemainingQty, 2n);

    // At nowMs = 4000n, PRODUCT_B allocation (expiresAtMs=4000n) is expired.
    assertQueueError(
      () =>
        q.enqueueCashCheckout({
          shiftId: SHIFT_ID,
          cashierId: CASHIER_ID,
          requestId: randomUUID(),
          receivedMinor: 50000n,
          lines: [
            { productId: PRODUCT_A, quantity: 2n, priceVersion: 1n },
            { productId: PRODUCT_B, quantity: 1n, priceVersion: 1n },
          ],
          nowMs: 4000n,
        }),
      "ALLOCATION_EXPIRED",
    );
    assert.equal(q.getProductBudget(PRODUCT_A, 4000n).activeRemainingQty, 5n);

    // Consume 4 of PRODUCT_A across both allocations (3 from earlier expiry, 1 from later).
    const intent = q.enqueueCashCheckout({
      shiftId: SHIFT_ID,
      cashierId: CASHIER_ID,
      requestId: randomUUID(),
      receivedMinor: 10000n,
      lines: [{ productId: PRODUCT_A, quantity: 4n, priceVersion: 1n }],
      nowMs: 3000n,
    });
    assert.equal(intent.allocations.length, 2);
    assert.equal(q.getProductBudget(PRODUCT_A, 3000n).activeRemainingQty, 1n);

    // At nowMs = 9000n, the remaining 1 unit also expired.
    assertQueueError(
      () =>
        q.enqueueCashCheckout({
          shiftId: SHIFT_ID,
          cashierId: CASHIER_ID,
          requestId: randomUUID(),
          receivedMinor: 2500n,
          lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }],
          nowMs: 9000n,
        }),
      "ALLOCATION_EXPIRED",
    );
    q.close();
  });
});

test("replay same requestId after uncertain result, conflict quarantine without auto-release, and authoritative reconciliation", () => {
  withTempDb((dbPath) => {
    const q = OfflineTerminalQueue.open(dbPath, { ...IDENTITY, nowMs: 1000n });
    seedProduct(q, { allocatedQty: 10n, expiresAtMs: 50000n, nowMs: 1000n });

    // 1. Uncertain flow: enqueue -> markUncertain -> close/reopen -> replay same requestId -> ack.
    const uncertainReq = randomUUID();
    const created = q.enqueueCashCheckout({
      shiftId: SHIFT_ID,
      cashierId: CASHIER_ID,
      requestId: uncertainReq,
      receivedMinor: 5000n,
      lines: [{ productId: PRODUCT_A, quantity: 2n, priceVersion: 1n }],
      nowMs: 2000n,
    });
    const uncertain = q.markUncertain(uncertainReq, { reason: "socket_drop", nowMs: 2100n });
    assert.equal(uncertain.status, INTENT_STATUS.UNCERTAIN);
    assert.equal(uncertain.attemptCount, 1n);
    q.close();

    const reopened = OfflineTerminalQueue.open(dbPath, IDENTITY);
    const replayedEnvelope = reopened.prepareReplay(uncertainReq, {
      reason: "retry_after_restart",
      nowMs: 2200n,
    });
    assert.equal(replayedEnvelope.requestId, uncertainReq);
    assert.equal(replayedEnvelope.intentId, created.intentId);
    assert.equal(replayedEnvelope.payloadHash, created.payloadHash);
    assert.equal(replayedEnvelope.attemptCount, 2n);
    assert.equal(reopened.getProductBudget(PRODUCT_A, 2200n).activeRemainingQty, 8n);

    // Calling enqueueCashCheckout with the same requestId while uncertain also replays idempotently.
    const idempotentDuringUncertain = reopened.enqueueCashCheckout({
      shiftId: SHIFT_ID,
      cashierId: CASHIER_ID,
      requestId: uncertainReq,
      receivedMinor: 5000n,
      lines: [{ productId: PRODUCT_A, quantity: 2n, priceVersion: 1n }],
      nowMs: 2250n,
    });
    assert.equal(idempotentDuringUncertain.replayed, true);
    assert.equal(idempotentDuringUncertain.status, INTENT_STATUS.UNCERTAIN);
    assert.equal(reopened.getProductBudget(PRODUCT_A, 2250n).activeRemainingQty, 8n);

    const serverSaleId = randomUUID();
    const acked = reopened.acknowledgeIntent(uncertainReq, { serverSaleId, nowMs: 2300n });
    assert.equal(acked.status, INTENT_STATUS.ACKNOWLEDGED);
    assert.equal(acked.serverSaleId, serverSaleId);

    // 2. Conflict quarantine flow: budget MUST NOT be released automatically.
    const conflictReq = randomUUID();
    reopened.enqueueCashCheckout({
      shiftId: SHIFT_ID,
      cashierId: CASHIER_ID,
      requestId: conflictReq,
      receivedMinor: 10000n,
      lines: [{ productId: PRODUCT_A, quantity: 3n, priceVersion: 1n }],
      nowMs: 2400n,
    });
    assert.equal(reopened.getProductBudget(PRODUCT_A, 2400n).activeRemainingQty, 5n);

    const uncertainForConflict = reopened.prepareReplay(conflictReq, { nowMs: 2500n });
    assert.equal(uncertainForConflict.status, INTENT_STATUS.UNCERTAIN);

    const quarantined = reopened.quarantineConflict(conflictReq, {
      errorCode: "INSUFFICIENT_SERVER_STOCK",
      reason: "Server store inventory exhausted",
      nowMs: 2600n,
    });
    assert.equal(quarantined.status, INTENT_STATUS.CONFLICT);
    assert.equal(quarantined.quarantined, true);
    assert.equal(reopened.getProductBudget(PRODUCT_A, 2600n).activeRemainingQty, 5n);

    // Cannot dispatch or acknowledge quarantined intent directly.
    assertQueueError(() => reopened.prepareReplay(conflictReq), "INTENT_QUARANTINED");
    assertQueueError(
      () => reopened.acknowledgeIntent(conflictReq, { serverSaleId: randomUUID() }),
      "INTENT_QUARANTINED",
    );

    // Cannot reconcile without authoritative SERVER_RECONCILIATION attestation.
    assertQueueError(
      () =>
        reopened.reconcileConflict(conflictReq, {
          reconciliationId: randomUUID(),
          actorId: ADMIN_ID,
          authority: "LOCAL_TERMINAL",
          decision: RECONCILIATION_DECISION.VOID_AND_RELEASE_BUDGET,
          nowMs: 2700n,
        }),
      "AUTHORITATIVE_RECONCILIATION_REQUIRED",
    );
    assert.equal(reopened.getProductBudget(PRODUCT_A, 2700n).activeRemainingQty, 5n);

    // Authoritative reconciliation releases the 3 units back to local budget.
    const reconciliationId = randomUUID();
    const reconciled = reopened.reconcileConflict(conflictReq, {
      reconciliationId,
      actorId: ADMIN_ID,
      authority: "SERVER_RECONCILIATION",
      decision: RECONCILIATION_DECISION.VOID_AND_RELEASE_BUDGET,
      nowMs: 2800n,
    });
    assert.equal(reconciled.quarantined, false);
    assert.equal(reconciled.reconciled, true);
    assert.equal(reopened.getProductBudget(PRODUCT_A, 2800n).activeRemainingQty, 8n);

    // Idempotent replay of reconciliation succeeds; conflicting reconciliation fails.
    const reconciledReplay = reopened.reconcileConflict(conflictReq, {
      reconciliationId,
      actorId: ADMIN_ID,
      authority: "SERVER_RECONCILIATION",
      decision: RECONCILIATION_DECISION.VOID_AND_RELEASE_BUDGET,
      nowMs: 2850n,
    });
    assert.equal(reconciledReplay.reconciledAtMs, 2800n);
    assertQueueError(
      () =>
        reopened.reconcileConflict(conflictReq, {
          reconciliationId: randomUUID(),
          actorId: ADMIN_ID,
          authority: "SERVER_RECONCILIATION",
          decision: RECONCILIATION_DECISION.VOID_KEEP_BUDGET_CONSUMED,
          nowMs: 2900n,
        }),
      "IDEMPOTENCY_CONFLICT",
    );

    // 3. Reconcile a conflict via ACCEPT_ON_SERVER: transitions to acknowledged and keeps budget consumed.
    const acceptReq = randomUUID();
    reopened.enqueueCashCheckout({
      shiftId: SHIFT_ID,
      cashierId: CASHIER_ID,
      requestId: acceptReq,
      receivedMinor: 2500n,
      lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }],
      nowMs: 2950n,
    });
    reopened.quarantineConflict(acceptReq, {
      errorCode: "AMBIGUOUS_ACK",
      reason: "Needs server reconciliation check",
      nowMs: 2960n,
    });
    const acceptedSaleId = randomUUID();
    const accepted = reopened.reconcileConflict(acceptReq, {
      reconciliationId: randomUUID(),
      actorId: ADMIN_ID,
      authority: "SERVER_RECONCILIATION",
      decision: RECONCILIATION_DECISION.ACCEPT_ON_SERVER,
      serverSaleId: acceptedSaleId,
      nowMs: 2970n,
    });
    assert.equal(accepted.status, INTENT_STATUS.ACKNOWLEDGED);
    assert.equal(accepted.quarantined, false);
    assert.equal(accepted.serverSaleId, acceptedSaleId);
    assert.equal(reopened.getProductBudget(PRODUCT_A, 2970n).activeRemainingQty, 7n);

    reopened.close();
  });
});

test("rejects offline electronic payments and closing with unresolved intents", () => {
  withTempDb((dbPath) => {
    const q = OfflineTerminalQueue.open(dbPath, { ...IDENTITY, nowMs: 1000n });
    seedProduct(q, { allocatedQty: 10n, expiresAtMs: 50000n, nowMs: 1000n });

    // Electronic / mixed payment variants must all be rejected.
    const badPayments = [
      { tenderMethod: "CARD" },
      { tenderMethod: "TRANSFER" },
      { paymentMethod: "MIXED" },
      { paymentIds: [randomUUID()] },
      { tenders: [{ method: "TRANSFER", appliedMinor: "2500" }] },
      { cardToken: "tok_test_synthetic" },
    ];
    for (const bad of badPayments) {
      assertQueueError(
        () =>
          q.enqueueCashCheckout({
            shiftId: SHIFT_ID,
            cashierId: CASHIER_ID,
            requestId: randomUUID(),
            receivedMinor: 2500n,
            lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }],
            nowMs: 1500n,
            ...bad,
          }),
        "OFFLINE_ELECTRONIC_PAYMENT_REJECTED",
      );
    }

    const req1 = randomUUID();
    const req2 = randomUUID();
    const req3 = randomUUID();
    q.enqueueCashCheckout({
      shiftId: SHIFT_ID,
      cashierId: CASHIER_ID,
      requestId: req1,
      receivedMinor: 2500n,
      lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }],
      nowMs: 2000n,
    });
    q.enqueueCashCheckout({
      shiftId: SHIFT_ID,
      cashierId: CASHIER_ID,
      requestId: req2,
      receivedMinor: 2500n,
      lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }],
      nowMs: 2010n,
    });
    q.markUncertain(req2, { nowMs: 2020n });
    q.enqueueCashCheckout({
      shiftId: SHIFT_ID,
      cashierId: CASHIER_ID,
      requestId: req3,
      receivedMinor: 2500n,
      lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }],
      nowMs: 2030n,
    });
    q.quarantineConflict(req3, {
      errorCode: "SHIFT_CLOSED_REMOTE",
      reason: "Shift closed remotely",
      nowMs: 2040n,
    });

    // Reject close while pending/uncertain/conflict exist.
    assertQueueError(
      () => q.closeShift({ shiftId: SHIFT_ID, closeRequestId: randomUUID(), nowMs: 3000n }),
      "UNRESOLVED_OFFLINE_INTENTS",
    );

    // Resolve req1 & req2 -> still blocked by req3 conflict.
    q.acknowledgeIntent(req1, { serverSaleId: randomUUID(), nowMs: 3100n });
    q.acknowledgeIntent(req2, { serverSaleId: randomUUID(), nowMs: 3100n });
    assertQueueError(
      () => q.closeShift({ shiftId: SHIFT_ID, closeRequestId: randomUUID(), nowMs: 3200n }),
      "UNRESOLVED_OFFLINE_INTENTS",
    );

    // Reconcile req3 (VOID_KEEP_BUDGET_CONSUMED keeps stock consumed, clears quarantine).
    q.reconcileConflict(req3, {
      reconciliationId: randomUUID(),
      actorId: ADMIN_ID,
      authority: "SERVER_RECONCILIATION",
      decision: RECONCILIATION_DECISION.VOID_KEEP_BUDGET_CONSUMED,
      nowMs: 3300n,
    });
    assert.equal(q.getProductBudget(PRODUCT_A, 3300n).activeRemainingQty, 7n);

    // Now closing succeeds and blocks new checkouts on closed shift.
    const closeReq = randomUUID();
    const closed = q.closeShift({ shiftId: SHIFT_ID, closeRequestId: closeReq, nowMs: 3400n });
    assert.equal(closed.replayed, false);
    assert.equal(q.closeShift({ shiftId: SHIFT_ID, closeRequestId: closeReq, nowMs: 3500n }).replayed, true);

    assertQueueError(
      () =>
        q.enqueueCashCheckout({
          shiftId: SHIFT_ID,
          cashierId: CASHIER_ID,
          requestId: randomUUID(),
          receivedMinor: 2500n,
          lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }],
          nowMs: 3600n,
        }),
      "SHIFT_CLOSED",
    );

    // Exact replay of an existing intent from before close still returns the persisted intent.
    const replayExisting = q.enqueueCashCheckout({
      shiftId: SHIFT_ID,
      cashierId: CASHIER_ID,
      requestId: req1,
      receivedMinor: 2500n,
      lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }],
      nowMs: 3700n,
    });
    assert.equal(replayExisting.replayed, true);
    assert.equal(replayExisting.status, INTENT_STATUS.ACKNOWLEDGED);

    // Terminal-wide close guard rejects closing another shift when any shift has unresolved intents.
    const otherShift = randomUUID();
    const blockingReq = randomUUID();
    q.enqueueCashCheckout({
      shiftId: otherShift,
      cashierId: CASHIER_ID,
      requestId: blockingReq,
      receivedMinor: 2500n,
      lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }],
      nowMs: 3800n,
    });
    assertQueueError(
      () =>
        q.closeShift({
          shiftId: randomUUID(),
          closeRequestId: randomUUID(),
          scope: "TERMINAL",
          nowMs: 3850n,
        }),
      "UNRESOLVED_OFFLINE_INTENTS",
    );

    q.close();
  });
});

test("invalid and bounded inputs are rejected", () => {
  withTempDb((dbPath) => {
    assertQueueError(() => OfflineTerminalQueue.open("", IDENTITY), "INVALID_INPUT");
    assertQueueError(
      () => OfflineTerminalQueue.open(dbPath, { ...IDENTITY, tenantId: "not-a-uuid" }),
      "INVALID_INPUT",
    );

    const q = OfflineTerminalQueue.open(dbPath, {
      ...IDENTITY,
      maxUnresolvedIntents: 2n,
      nowMs: 1000n,
    });
    seedProduct(q, { allocatedQty: 100n, expiresAtMs: 50000n, nowMs: 1000n });

    // Reject JS Number (floats and plain numbers) for monetary/quantity/version fields.
    assertQueueError(
      () =>
        q.enqueueCashCheckout({
          shiftId: SHIFT_ID,
          cashierId: CASHIER_ID,
          requestId: randomUUID(),
          receivedMinor: 2500.5,
          lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }],
          nowMs: 1500n,
        }),
      "INVALID_INPUT",
    );
    assertQueueError(
      () =>
        q.enqueueCashCheckout({
          shiftId: SHIFT_ID,
          cashierId: CASHIER_ID,
          requestId: randomUUID(),
          receivedMinor: 2500n,
          lines: [{ productId: PRODUCT_A, quantity: 1, priceVersion: 1n }],
          nowMs: 1500n,
        }),
      "INVALID_INPUT",
    );

    // Zero / negative / leading-zero / scientific notation rejected.
    for (const badQty of [0n, -1n, "0", "01", "1e2", "1.0", "-5"]) {
      assertQueueError(
        () =>
          q.enqueueCashCheckout({
            shiftId: SHIFT_ID,
            cashierId: CASHIER_ID,
            requestId: randomUUID(),
            receivedMinor: 2500n,
            lines: [{ productId: PRODUCT_A, quantity: badQty, priceVersion: 1n }],
            nowMs: 1500n,
          }),
        "INVALID_INPUT",
      );
    }

    // Empty lines, >100 lines, duplicate product, unknown field, insufficient cash.
    assertQueueError(
      () =>
        q.enqueueCashCheckout({
          shiftId: SHIFT_ID,
          cashierId: CASHIER_ID,
          requestId: randomUUID(),
          receivedMinor: 2500n,
          lines: [],
          nowMs: 1500n,
        }),
      "INVALID_INPUT",
    );
    assertQueueError(
      () =>
        q.enqueueCashCheckout({
          shiftId: SHIFT_ID,
          cashierId: CASHIER_ID,
          requestId: randomUUID(),
          receivedMinor: 2500n,
          lines: Array.from({ length: 101 }, () => ({
            productId: randomUUID(),
            quantity: 1n,
            priceVersion: 1n,
          })),
          nowMs: 1500n,
        }),
      "INVALID_INPUT",
    );
    assertQueueError(
      () =>
        q.enqueueCashCheckout({
          shiftId: SHIFT_ID,
          cashierId: CASHIER_ID,
          requestId: randomUUID(),
          receivedMinor: 5000n,
          lines: [
            { productId: PRODUCT_A, quantity: 1n, priceVersion: 1n },
            { productId: PRODUCT_A, quantity: 1n, priceVersion: 1n },
          ],
          nowMs: 1500n,
        }),
      "DUPLICATE_CHECKOUT_PRODUCT",
    );
    assertQueueError(
      () =>
        q.enqueueCashCheckout({
          shiftId: SHIFT_ID,
          cashierId: CASHIER_ID,
          requestId: randomUUID(),
          receivedMinor: 2499n,
          lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }],
          nowMs: 1500n,
        }),
      "INSUFFICIENT_CASH",
    );
    assertQueueError(
      () =>
        q.enqueueCashCheckout({
          shiftId: SHIFT_ID,
          cashierId: CASHIER_ID,
          requestId: randomUUID(),
          receivedMinor: 2500n,
          extraField: "unexpected",
          lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }],
          nowMs: 1500n,
        }),
      "INVALID_INPUT",
    );

    // Bounded queue capacity enforced.
    const r1 = randomUUID();
    q.enqueueCashCheckout({
      shiftId: SHIFT_ID,
      cashierId: CASHIER_ID,
      requestId: r1,
      receivedMinor: 2500n,
      lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }],
      nowMs: 1600n,
    });
    q.enqueueCashCheckout({
      shiftId: SHIFT_ID,
      cashierId: CASHIER_ID,
      requestId: randomUUID(),
      receivedMinor: 2500n,
      lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }],
      nowMs: 1610n,
    });
    assertQueueError(
      () =>
        q.enqueueCashCheckout({
          shiftId: SHIFT_ID,
          cashierId: CASHIER_ID,
          requestId: randomUUID(),
          receivedMinor: 2500n,
          lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }],
          nowMs: 1620n,
        }),
      "QUEUE_CAPACITY_EXCEEDED",
    );

    // Overlong error reason rejected.
    assertQueueError(
      () =>
        q.quarantineConflict(r1, {
          errorCode: "ERR",
          reason: "x".repeat(501),
          nowMs: 1700n,
        }),
      "INVALID_INPUT",
    );

    q.close();
    assertQueueError(() => q.listUnresolved(), "QUEUE_CLOSED");
  });
});

function runWorkerCheckout(workerPayload) {
  const workerScript = `
    import { parentPort, workerData } from "node:worker_threads";
    import { OfflineTerminalQueue } from ${JSON.stringify(QUEUE_MODULE_URL)};
    const q = OfflineTerminalQueue.open(workerData.dbPath, workerData.identity);
    try {
      const res = q.enqueueCashCheckout(workerData.checkout);
      parentPort.postMessage({ ok: true, replayed: res.replayed, intentId: res.intentId });
    } catch (err) {
      parentPort.postMessage({ ok: false, code: err.code || "ERR", message: err.message });
    } finally {
      q.close();
    }
  `;
  return new Promise((resolve, reject) => {
    const worker = new Worker(workerScript, { eval: true, workerData: workerPayload });
    worker.once("message", resolve);
    worker.once("error", reject);
  });
}

test("multi-connection and worker_threads concurrency serialize budget consumption and idempotency atomically", async () => {
  await withTempDbAsync(async (dbPath) => {
    const q = OfflineTerminalQueue.open(dbPath, { ...IDENTITY, nowMs: 1000n });
    seedProduct(q, { allocatedQty: 1n, expiresAtMs: 50000n, nowMs: 1000n });
    q.close();

    // 1. Four worker threads race for the single remaining unit with distinct requestIds.
    const raceResults = await Promise.all(
      Array.from({ length: 4 }, () =>
        runWorkerCheckout({
          dbPath,
          identity: IDENTITY,
          checkout: {
            shiftId: SHIFT_ID,
            cashierId: CASHIER_ID,
            requestId: randomUUID(),
            receivedMinor: "2500",
            lines: [{ productId: PRODUCT_A, quantity: "1", priceVersion: "1" }],
            nowMs: "2000",
          },
        }),
      ),
    );
    const successes = raceResults.filter((r) => r.ok);
    const exhausted = raceResults.filter((r) => !r.ok && r.code === "STOCK_BUDGET_EXHAUSTED");
    assert.equal(successes.length, 1);
    assert.equal(exhausted.length, 3);

    // 2. Grant 5 more units and race 4 workers with the SAME requestId & identical payload.
    const q2 = OfflineTerminalQueue.open(dbPath, IDENTITY);
    q2.grantStockAllocation({
      allocationId: randomUUID(),
      productId: PRODUCT_A,
      allocatedQty: 5n,
      expiresAtMs: 50000n,
      nowMs: 2500n,
    });
    q2.close();

    const sharedRequestId = randomUUID();
    const idempotentRace = await Promise.all(
      Array.from({ length: 4 }, () =>
        runWorkerCheckout({
          dbPath,
          identity: IDENTITY,
          checkout: {
            shiftId: SHIFT_ID,
            cashierId: CASHIER_ID,
            requestId: sharedRequestId,
            receivedMinor: "5000",
            lines: [{ productId: PRODUCT_A, quantity: "2", priceVersion: "1" }],
            nowMs: "3000",
          },
        }),
      ),
    );
    assert.ok(idempotentRace.every((r) => r.ok));
    assert.equal(new Set(idempotentRace.map((r) => r.intentId)).size, 1);
    assert.equal(idempotentRace.filter((r) => !r.replayed).length, 1);
    assert.equal(idempotentRace.filter((r) => r.replayed).length, 3);

    // Remaining budget must be exactly 5 - 2 = 3 (no double deduction).
    const q3 = OfflineTerminalQueue.open(dbPath, IDENTITY);
    assert.equal(q3.getProductBudget(PRODUCT_A, 3100n).activeRemainingQty, 3n);
    q3.close();

    // 3. Conflicting payloads racing on the same requestId: 1 succeeds, others get IDEMPOTENCY_CONFLICT.
    const conflictRaceId = randomUUID();
    const conflictRace = await Promise.all([
      runWorkerCheckout({
        dbPath,
        identity: IDENTITY,
        checkout: {
          shiftId: SHIFT_ID,
          cashierId: CASHIER_ID,
          requestId: conflictRaceId,
          receivedMinor: "2500",
          lines: [{ productId: PRODUCT_A, quantity: "1", priceVersion: "1" }],
          nowMs: "3200",
        },
      }),
      runWorkerCheckout({
        dbPath,
        identity: IDENTITY,
        checkout: {
          shiftId: SHIFT_ID,
          cashierId: CASHIER_ID,
          requestId: conflictRaceId,
          receivedMinor: "5000",
          lines: [{ productId: PRODUCT_A, quantity: "2", priceVersion: "1" }],
          nowMs: "3200",
        },
      }),
    ]);
    assert.equal(conflictRace.filter((r) => r.ok).length, 1);
    assert.equal(conflictRace.filter((r) => !r.ok && r.code === "IDEMPOTENCY_CONFLICT").length, 1);
  });
});
test("authenticated batch snapshot imports atomically and consumes only its bound quote, including restart",()=>{
 withTempDb(dbPath=>{
  const now=1000n;
  let queue=OfflineTerminalQueue.open(dbPath,{...IDENTITY,nowMs:now});
  const quote=(quantity)=>({requestId:randomUUID(),...IDENTITY,shiftId:SHIFT_ID,cashierId:CASHIER_ID,issuedAtMs:"1000",expiresAtMs:"31000",ttlSeconds:30,totalMinor:String(quantity*2),allocations:[{allocationId:randomUUID(),productId:PRODUCT_A,quantity:String(quantity),priceVersion:"1",priceMinor:"2",baseUnit:"EACH"}]});
  const first=quote(3),second=quote(5),batch={batchId:randomUUID(),quotes:[first,second]};
  try{
   const broken={...batch,quotes:[first,{...second,expiresAtMs:"1000",issuedAtMs:"999"}]};
   assertQueueError(()=>queue.importQuoteBatch(broken,now),"ALLOCATION_EXPIRED");
   assert.equal(queue.getProductBudget(PRODUCT_A,now).totalAllocatedQty,0n);
   assert.equal(queue.importQuoteBatch(batch,now).replayed,false);
   assert.equal(queue.importQuoteBatch(batch,now).replayed,true);
   assert.equal(queue.getProductBudget(PRODUCT_A,now).totalAllocatedQty,8n);
   assertQueueError(()=>queue.importQuoteBatch({...batch,quotes:[second,first]},now),"IDEMPOTENCY_CONFLICT");
   const enqueue=(q,overrides={})=>queue.enqueueCashCheckout({requestId:q.requestId,shiftId:q.shiftId,cashierId:q.cashierId,receivedMinor:BigInt(q.totalMinor),lines:q.allocations.map(a=>({productId:a.productId,quantity:BigInt(a.quantity),priceVersion:BigInt(a.priceVersion)})),nowMs:now,...overrides});
   assertQueueError(()=>enqueue(first,{requestId:randomUUID()}),"STOCK_BUDGET_EXHAUSTED");
   assertQueueError(()=>enqueue(first,{cashierId:ADMIN_ID}),"IDEMPOTENCY_CONFLICT");
   assertQueueError(()=>enqueue(first,{lines:[{productId:PRODUCT_A,quantity:1n,priceVersion:1n}]}),"IDEMPOTENCY_CONFLICT");
   assert.deepEqual(enqueue(second).allocations.map(a=>a.allocationId),[second.allocations[0].allocationId]);
   queue.close();queue=OfflineTerminalQueue.open(dbPath,{...IDENTITY,nowMs:now});
   assert.equal(queue.importQuoteBatch(batch,40000n).replayed,true);
   assert.equal(enqueue(second).replayed,true);
   assert.deepEqual(enqueue(first).allocations.map(a=>a.allocationId),[first.allocations[0].allocationId]);
   assert.equal(queue.getProductBudget(PRODUCT_A,now).activeRemainingQty,0n);
  }finally{queue.close();}
 });
});
test("flexible grants bind multiple products to one shift and budget across durable restart",()=>{
 withTempDb(dbPath=>{
  const now=1000n;
  let queue=OfflineTerminalQueue.open(dbPath,{...IDENTITY,nowMs:now});
  const grant=(n)=>{const allocations=[PRODUCT_A,PRODUCT_B].map(productId=>({allocationId:randomUUID(),productId,quantity:String(n),priceVersion:"1",priceMinor:"2",baseUnit:"EACH"}));return {budgetId:randomUUID(),...IDENTITY,shiftId:SHIFT_ID,cashierId:CASHIER_ID,issuedAtMs:"1000",expiresAtMs:"31000",ttlSeconds:30,allocations,lines:allocations.map(a=>({product_id:a.productId,quantity:a.quantity,price_version:a.priceVersion}))};};
  const a=grant(4),b=grant(8);
  const enqueue=(budget,product,quantity,overrides={})=>queue.enqueueCashCheckout({budgetId:budget,shiftId:SHIFT_ID,cashierId:CASHIER_ID,requestId:randomUUID(),receivedMinor:BigInt(quantity)*2n,lines:[{productId:product,quantity:BigInt(quantity),priceVersion:1n}],nowMs:now,...overrides});
  try{
   const invalid={...a,lines:[a.lines[0],{...a.lines[1],quantity:"9"}]};
   assertQueueError(()=>queue.importBudgetGrant(invalid,now),"INVALID_INPUT");
   assert.equal(queue.getProductBudget(PRODUCT_A,now).totalAllocatedQty,0n);
   assert.equal(queue.importBudgetGrant(a,now).replayed,false);assert.equal(queue.importBudgetGrant(b,now).replayed,false);
   assertQueueError(()=>enqueue(a.budgetId,PRODUCT_A,5),"STOCK_BUDGET_EXHAUSTED");
   assertQueueError(()=>enqueue(a.budgetId,PRODUCT_A,1,{cashierId:ADMIN_ID}),"INVALID_INPUT");
   assertQueueError(()=>enqueue(undefined,PRODUCT_B,1),"STOCK_BUDGET_EXHAUSTED");
   const first=enqueue(a.budgetId,PRODUCT_A,3);
   assert.equal(JSON.parse(first.canonicalPayload).budgetId,a.budgetId);
   assert.deepEqual(first.allocations.map(x=>x.allocationId),[a.allocations[0].allocationId]);
   queue.close();queue=OfflineTerminalQueue.open(dbPath,{...IDENTITY,nowMs:now});
   assert.equal(queue.importBudgetGrant(a,40000n).replayed,true);
   assert.equal(queue.getIntent(first.requestId).budgetId,a.budgetId);
   assertQueueError(()=>enqueue(a.budgetId,PRODUCT_A,2),"STOCK_BUDGET_EXHAUSTED");
   assert.deepEqual(enqueue(b.budgetId,PRODUCT_A,8).allocations.map(x=>x.allocationId),[b.allocations[0].allocationId]);
   assert.deepEqual(enqueue(a.budgetId,PRODUCT_B,4).allocations.map(x=>x.allocationId),[a.allocations[1].allocationId]);
   assertQueueError(()=>enqueue(b.budgetId,PRODUCT_B,1,{nowMs:40000n}),"ALLOCATION_EXPIRED");
  }finally{queue.close();}
 });
});

test("terminal credential material stays in private non-overwritable storage and is scope-bound",async()=>{
 const {createTerminalEnrollment,terminalProofHeader}=await import("./terminal-credential.mjs");
 const {chmodSync,statSync,symlinkSync}=await import("node:fs");
 const {createHash}=await import("node:crypto");
 withTempDb((dbPath,dir)=>{
  chmodSync(dir,0o700);
  const path=join(dir,"terminal-credential.json"),enrollment=createTerminalEnrollment(path,IDENTITY.terminalId);
  assert.deepEqual(Object.keys(enrollment).sort(),["credentialHash","enrollmentId","terminalId"]);
  assert.equal(statSync(path).mode&0o777,0o600);
  const proof=terminalProofHeader(path,enrollment)["x-terminal-proof"];
  assert.match(proof,/^[A-Za-z0-9_-]{43}$/);
  assert.equal(enrollment.credentialHash,createHash("sha256").update("minimarket-terminal-v1:"+proof,"ascii").digest("hex"));
  assert.throws(()=>createTerminalEnrollment(path,IDENTITY.terminalId),/EEXIST/);
  assert.throws(()=>terminalProofHeader(path,{...enrollment,enrollmentId:randomUUID()}),/TERMINAL_SCOPE_INVALID/);
  const link=join(dir,"link.json");symlinkSync(path,link);
  assert.throws(()=>terminalProofHeader(link,enrollment),/ELOOP/);
  chmodSync(path,0o644);
  assert.throws(()=>terminalProofHeader(path,enrollment),/TERMINAL_PRIVATE_FILE_REQUIRED/);
  chmodSync(path,0o600);chmodSync(dir,0o755);
  assert.throws(()=>terminalProofHeader(path,enrollment),/TERMINAL_PRIVATE_DIRECTORY_REQUIRED/);
  chmodSync(dir,0o700);
 });
});

test("actual terminal process SIGKILL after durable dispatch preserves intent and stock across restart",async()=>{
 await withTempDbAsync(async(dbPath)=>{
  const {spawn}=await import("node:child_process");
  const req=randomUUID(),q=OfflineTerminalQueue.open(dbPath,{...IDENTITY,nowMs:1000n});
  seedProduct(q,{allocatedQty:10n,nowMs:1000n});q.close();
  const context={dbPath,identity:IDENTITY,shiftId:SHIFT_ID,cashierId:CASHIER_ID,requestId:req,productId:PRODUCT_A};
  const script=[
   "import {OfflineTerminalQueue} from "+JSON.stringify(QUEUE_MODULE_URL)+";",
   "const c=JSON.parse(process.argv[1]),q=OfflineTerminalQueue.open(c.dbPath,c.identity);",
   "const i=q.enqueueCashCheckout({shiftId:c.shiftId,cashierId:c.cashierId,requestId:c.requestId,receivedMinor:5000n,lines:[{productId:c.productId,quantity:2n,priceVersion:1n}],nowMs:1100n});",
   "q.prepareReplay(c.requestId,{nowMs:1200n});process.send({hash:i.payloadHash});setInterval(()=>{},1000);"
  ].join("\n");
  const child=spawn(process.execPath,["--input-type=module","-e",script,JSON.stringify(context)],{stdio:["ignore","ignore","ignore","ipc"]});
  let sent;
  try{
   const exit=new Promise((resolve,reject)=>{
    const timer=setTimeout(()=>{child.kill("SIGKILL");reject(new Error("child process timed out"));},5000);
    child.on("message",msg=>{sent=msg;child.kill("SIGKILL");});
    child.once("error",err=>{clearTimeout(timer);reject(err);});
    child.once("exit",(code,signal)=>{clearTimeout(timer);resolve({code,signal});});
   });
   assert.deepEqual(await exit,{code:null,signal:"SIGKILL"});assert.match(sent?.hash,/^[a-f0-9]{64}$/);
   const reopened=OfflineTerminalQueue.open(dbPath,{...IDENTITY,nowMs:1300n});
   try{
    const intent=reopened.getIntent(req);assert.equal(intent.status,INTENT_STATUS.UNCERTAIN);assert.equal(intent.payloadHash,sent.hash);
    assert.equal(reopened.getProductBudget(PRODUCT_A,1300n).activeRemainingQty,8n);
    assertQueueError(()=>reopened.closeShift({shiftId:SHIFT_ID,closeRequestId:randomUUID(),nowMs:1300n}),"UNRESOLVED_OFFLINE_INTENTS");
    const replay=reopened.prepareReplay(req,{nowMs:1400n});assert.equal(replay.payloadHash,sent.hash);
    assert.equal(reopened.getProductBudget(PRODUCT_A,1400n).activeRemainingQty,8n);
   }finally{reopened.close();}
  }finally{if(child.exitCode===null&&child.signalCode===null)child.kill("SIGKILL");}
 });
});
