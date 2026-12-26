import test from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { randomUUID } from "node:crypto";

import {
  BASE_UNIT,
  INTENT_STATUS,
  OfflineQueueError,
  OfflineTerminalQueue,
} from "../offline-terminal/queue.mjs";
import { OfflineSyncCoordinator, OfflineSyncError, SYNC_OUTCOME } from "./sync.mjs";

const IDENTITY = Object.freeze({
  tenantId: "11111111-1111-4111-8111-111111111111",
  storeId: "22222222-2222-4222-8222-222222222222",
  terminalId: "33333333-3333-4333-8333-333333333333",
});

const SHIFT_ID = "44444444-4444-4444-8444-444444444444";
const CASHIER_ID = "55555555-5555-4555-8555-555555555555";
const PRODUCT_A = "aaaaaaa1-aaaa-4aaa-8aaa-aaaaaaaaaaa1";

async function withTempDb(fn) {
  const dir = mkdtempSync(join(tmpdir(), "minimarket-offline-sync-"));
  const dbPath = join(dir, "terminal.sqlite");
  try {
    return await fn(dbPath);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

function seedAndEnqueue(queue, { nowMs = 1000n } = {}) {
  queue.upsertCatalogPrice({
    productId: PRODUCT_A,
    priceVersion: 1n,
    baseUnit: BASE_UNIT.EACH,
    priceMinor: 2500n,
    effectiveAtMs: nowMs,
    nowMs,
  });
  queue.grantStockAllocation({
    allocationId: randomUUID(),
    productId: PRODUCT_A,
    allocatedQty: 5n,
    expiresAtMs: nowMs + 1000000n,
    nowMs,
  });
  const requestId = randomUUID();
  const intent = queue.enqueueCashCheckout({
    storeId: IDENTITY.storeId,
    shiftId: SHIFT_ID,
    cashierId: CASHIER_ID,
    requestId,
    receivedMinor: 3000n,
    lines: [{ productId: PRODUCT_A, quantity: 1n, priceVersion: 1n }],
    nowMs,
  });
  return intent;
}

function makeAckReceipt(payload, saleId = randomUUID()) {
  return {
    outcome: SYNC_OUTCOME.ACKNOWLEDGED,
    tenantId: payload.tenantId,
    storeId: payload.storeId,
    terminalId: payload.terminalId,
    requestId: payload.requestId,
    payloadHash: payload.payloadHash,
    totalMinor: payload.totalMinor,
    receivedMinor: payload.receivedMinor,
    changeMinor: payload.changeMinor,
    saleId,
  };
}

test("lost response, reopen, and replay with same requestId -> ACKNOWLEDGED", async () => {
  await withTempDb(async (dbPath) => {
    const q1 = OfflineTerminalQueue.open(dbPath, { ...IDENTITY, nowMs: 1000n });
    const intent = seedAndEnqueue(q1, { nowMs: 1000n });
    const seenRequestIds = [];

    const c1 = new OfflineSyncCoordinator({
      queue: q1,
      nowMs: () => 2000n,
      transport: async (payload) => {
        seenRequestIds.push(payload.requestId);
        // Verify prepareReplay was persisted BEFORE transport ran.
        const persisted = q1.getIntent(payload.requestId);
        assert.equal(persisted.status, INTENT_STATUS.UNCERTAIN);
        assert.equal(persisted.attemptCount, 1n);
        throw new Error("secret_token=abc123 connection dropped");
      },
    });

    const first = await c1.syncNext(SHIFT_ID);
    assert.equal(first.outcome, SYNC_OUTCOME.UNCERTAIN);
    assert.equal(first.status, INTENT_STATUS.UNCERTAIN);
    assert.equal(first.reason, "transport_error");

    const afterFail = q1.getIntent(intent.requestId);
    assert.equal(afterFail.status, INTENT_STATUS.UNCERTAIN);
    assert.equal(afterFail.lastErrorReason, "sync_dispatch_in_flight");
    q1.close();

    // Reopen DB and replay with same requestId.
    const q2 = OfflineTerminalQueue.open(dbPath, IDENTITY);
    const saleId = randomUUID();
    const c2 = new OfflineSyncCoordinator({
      queue: q2,
      nowMs: () => 3000n,
      transport: async (payload) => {
        seenRequestIds.push(payload.requestId);
        return makeAckReceipt(payload, saleId);
      },
    });

    const second = await c2.syncNext(SHIFT_ID);
    assert.equal(second.outcome, SYNC_OUTCOME.ACKNOWLEDGED);
    assert.equal(second.status, INTENT_STATUS.ACKNOWLEDGED);
    assert.equal(second.saleId, saleId);
    assert.deepEqual(seenRequestIds, [intent.requestId, intent.requestId]);

    const finalIntent = q2.getIntent(intent.requestId);
    assert.equal(finalIntent.attemptCount, 2n);
    assert.equal(finalIntent.serverSaleId, saleId);
    q2.close();
  });
});

test("receipt mismatch or malformed receipt stays UNCERTAIN and does not free budget", async () => {
  await withTempDb(async (dbPath) => {
    const q = OfflineTerminalQueue.open(dbPath, { ...IDENTITY, nowMs: 1000n });
    const intent = seedAndEnqueue(q, { nowMs: 1000n });

    const badReceipts = [
      (p) => ({ ...makeAckReceipt(p), tenantId: randomUUID() }),
      (p) => ({ ...makeAckReceipt(p), storeId: randomUUID() }),
      (p) => ({ ...makeAckReceipt(p), terminalId: randomUUID() }),
      (p) => ({ ...makeAckReceipt(p), requestId: randomUUID() }),
      (p) => ({ ...makeAckReceipt(p), payloadHash: "0".repeat(64) }),
      (p) => ({ ...makeAckReceipt(p), totalMinor: "9999" }),
      (p) => ({ ...makeAckReceipt(p), totalMinor: 2500 }),
      (p) => ({ ...makeAckReceipt(p), saleId: "not-a-uuid" }),
      () => "arbitrary-ok",
    ];

    for (const makeBad of badReceipts) {
      const c = new OfflineSyncCoordinator({
        queue: q,
        nowMs: () => 2000n,
        transport: async (payload) => makeBad(payload),
      });
      const res = await c.syncIntent(intent.requestId);
      assert.equal(res.outcome, SYNC_OUTCOME.UNCERTAIN);
      assert.equal(res.status, INTENT_STATUS.UNCERTAIN);
      assert.equal(q.getIntent(intent.requestId).status, INTENT_STATUS.UNCERTAIN);
      assert.equal(q.getProductBudget(PRODUCT_A, 2000n).activeRemainingQty, 4n);
    }
    q.close();
  });
});

test("explicit CONFLICT with matching scope/request/hash quarantines without freeing budget", async () => {
  await withTempDb(async (dbPath) => {
    const q = OfflineTerminalQueue.open(dbPath, { ...IDENTITY, nowMs: 1000n });
    const intent = seedAndEnqueue(q, { nowMs: 1000n });

    const c = new OfflineSyncCoordinator({
      queue: q,
      nowMs: () => 2000n,
      transport: async (payload) => ({
        outcome: SYNC_OUTCOME.CONFLICT,
        tenantId: payload.tenantId,
        storeId: payload.storeId,
        terminalId: payload.terminalId,
        requestId: payload.requestId,
        payloadHash: payload.payloadHash,
        errorCode: "PRICE_VERSION_STALE",
        reason: "stale_price_version",
      }),
    });

    const res = await c.syncIntent(intent.requestId);
    assert.equal(res.outcome, SYNC_OUTCOME.CONFLICT);
    assert.equal(res.status, INTENT_STATUS.CONFLICT);
    assert.equal(res.errorCode, "PRICE_VERSION_STALE");

    const quarantined = q.getIntent(intent.requestId);
    assert.equal(quarantined.quarantined, true);
    assert.equal(q.getProductBudget(PRODUCT_A, 2000n).activeRemainingQty, 4n);
    q.close();
  });
});

test("shift close is blocked while unresolved and succeeds after ACKNOWLEDGED", async () => {
  await withTempDb(async (dbPath) => {
    const q = OfflineTerminalQueue.open(dbPath, { ...IDENTITY, nowMs: 1000n });
    const intent = seedAndEnqueue(q, { nowMs: 1000n });

    assert.throws(
      () => q.closeShift({ closeRequestId: randomUUID(), shiftId: SHIFT_ID, nowMs: 1500n }),
      (err) => err instanceof OfflineQueueError && err.code === "UNRESOLVED_OFFLINE_INTENTS",
    );

    const c = new OfflineSyncCoordinator({
      queue: q,
      nowMs: () => 2000n,
      transport: async (payload) => makeAckReceipt(payload),
    });
    const res = await c.syncIntent(intent.requestId);
    assert.equal(res.outcome, SYNC_OUTCOME.ACKNOWLEDGED);

    const closed = q.closeShift({ closeRequestId: randomUUID(), shiftId: SHIFT_ID, nowMs: 2500n });
    assert.equal(closed.shiftId, SHIFT_ID);
    q.close();
  });
});

test("one in-flight operation bound and no replay after timeout while transport still running", async () => {
  await withTempDb(async (dbPath) => {
    const q = OfflineTerminalQueue.open(dbPath, { ...IDENTITY, nowMs: 1000n });
    const intent = seedAndEnqueue(q, { nowMs: 1000n });

    let releaseHungTransport;
    let observedAborted = false;
    const hungPromise = new Promise((resolve) => {
      releaseHungTransport = resolve;
    });

    const c = new OfflineSyncCoordinator({
      queue: q,
      timeoutMs: 25,
      nowMs: () => 2000n,
      transport: async (_payload, { signal }) => {
        signal.addEventListener("abort", () => {
          observedAborted = true;
        });
        await hungPromise;
        return { outcome: "IGNORED_AFTER_TIMEOUT" };
      },
    });

    const firstPromise = c.syncIntent(intent.requestId);
    // Concurrent call while in-flight must be rejected immediately.
    await assert.rejects(
      () => c.syncIntent(intent.requestId),
      (err) => err instanceof OfflineSyncError && err.code === "SYNC_IN_FLIGHT",
    );

    const timedOut = await firstPromise;
    assert.equal(timedOut.outcome, SYNC_OUTCOME.UNCERTAIN);
    assert.equal(timedOut.reason, "transport_timeout");
    assert.equal(observedAborted, true);

    // Underlying transport is still running -> replay must remain blocked.
    await assert.rejects(
      () => c.syncIntent(intent.requestId),
      (err) => err instanceof OfflineSyncError && err.code === "TRANSPORT_STILL_RUNNING",
    );

    releaseHungTransport();
    await new Promise((r) => setTimeout(r, 10));
    assert.equal(c.isBusy, false);
    q.close();
  });
});

test("automatic retries are fair, persist review reasons and backoff through reopen",async()=>{
 await withTempDb(async dbPath=>{
  let q=OfflineTerminalQueue.open(dbPath,{...IDENTITY,nowMs:1000n}),clock=1000n,approve=false;
  const first=seedAndEnqueue(q,{nowMs:clock}),second=seedAndEnqueue(q,{nowMs:clock}),seen=[];
  const transport=async payload=>{
   seen.push([payload.requestId,payload.payloadHash]);
   if(payload.requestId===first.requestId&&!approve)return {...makeAckReceipt(payload),outcome:"PENDING_REVIEW",reason:"STALE_PRICE"};
   return makeAckReceipt(payload);
  };
  const configured=()=>new OfflineSyncCoordinator({queue:q,transport,timeoutMs:100,nowMs:()=>clock});
  const opts={shiftId:SHIFT_ID,baseDelayMs:2000,maxDelayMs:4000};
  try{
   let c=configured();
   assert.equal((await c.syncDue(opts)).reason,"STALE_PRICE");
   assert.equal(q.getIntent(first.requestId).lastErrorReason,"STALE_PRICE");
   assert.equal((await c.syncDue(opts)).requestId,second.requestId);
   assert.equal(q.getIntent(second.requestId).status,INTENT_STATUS.ACKNOWLEDGED);
   assert.equal(await c.syncDue(opts),null);
   q.close();q=OfflineTerminalQueue.open(dbPath,{...IDENTITY,nowMs:clock});c=configured();
   clock=2999n;assert.equal(await c.syncDue(opts),null);
   clock=3000n;assert.equal((await c.syncDue(opts)).reason,"STALE_PRICE");
   assert.equal(q.getIntent(first.requestId).attemptCount,2n);
   clock=6999n;assert.equal(await c.syncDue(opts),null);
   approve=true;clock=7000n;assert.equal((await c.syncDue(opts)).outcome,SYNC_OUTCOME.ACKNOWLEDGED);
   assert.equal(q.getIntent(first.requestId).attemptCount,3n);
   assert.deepEqual(seen.filter(x=>x[0]===first.requestId).map(x=>x[1]),Array(3).fill(first.payloadHash));
   assert.equal(q.getIntentEvents(first.requestId).filter(e=>e.eventType==="RETRY_UNCERTAIN").length,2);
   assert.equal(await c.syncDue(opts),null);
  }finally{q.close();}
 });
});
test("two automatic coordinators atomically claim one due intent; stale results and clock rollback do not alter it",async()=>{
 await withTempDb(async dbPath=>{
  let clock=1000n;
  const q1=OfflineTerminalQueue.open(dbPath,{...IDENTITY,nowMs:clock}),q2=OfflineTerminalQueue.open(dbPath,{...IDENTITY,nowMs:clock});
  const intent=seedAndEnqueue(q1,{nowMs:clock});
  let release,entered;
  const gate=new Promise(resolve=>release=resolve),started=new Promise(resolve=>entered=resolve);
  const opts={baseDelayMs:3000,maxDelayMs:3000};
  const c1=new OfflineSyncCoordinator({queue:q1,timeoutMs:1000,nowMs:()=>clock,transport:async()=>{entered();await gate;throw new Error("disconnected");}});
  const c2=new OfflineSyncCoordinator({queue:q2,timeoutMs:1000,nowMs:()=>clock,transport:async p=>makeAckReceipt(p)});
  try{
   const inFlight=c1.syncDue(opts);await started;
   assert.equal(await c2.syncDue(opts),null);
   clock=1n;assert.equal(await c2.syncDue(opts),null);
   clock=1000n;release();assert.equal((await inFlight).outcome,SYNC_OUTCOME.UNCERTAIN);
   clock=4000n;assert.equal((await c2.syncDue(opts)).outcome,SYNC_OUTCOME.ACKNOWLEDGED);
   assert.equal(q1.recordRetryUncertainty(intent.requestId,{attemptCount:1n,reason:"stale",nowMs:clock}),false);
   assert.equal(q1.getIntent(intent.requestId).lastErrorReason,null);
   assert.equal(q1.getProductBudget(PRODUCT_A,clock).activeRemainingQty,4n);
   await assert.rejects(c2.syncDue({baseDelayMs:1000,maxDelayMs:1000}),/INVALID_RETRY_POLICY/);
  }finally{release();q1.close();q2.close();}
 });
});
test("unattended loop reattempts automatically and stops on abort; quarantined work never dispatches",async()=>{
 const {runOfflineRetryLoop}=await import("./retry-loop.mjs");
 await withTempDb(async dbPath=>{
  let clock=1000n,attempts=0;
  const queue=OfflineTerminalQueue.open(dbPath,{...IDENTITY,nowMs:clock});
  const intent=seedAndEnqueue(queue,{nowMs:clock}),quarantine=seedAndEnqueue(queue,{nowMs:clock});
  queue.quarantineConflict(quarantine.requestId,{errorCode:"REJECTED",reason:"fixture",nowMs:clock});
  const abort=new AbortController();
  const c=new OfflineSyncCoordinator({queue,nowMs:()=>clock,timeoutMs:100,transport:async p=>{
   attempts++;assert.equal(p.requestId,intent.requestId);
   if(attempts===1){setTimeout(()=>{clock=4000n;},50);throw new Error("offline");}
   abort.abort();return makeAckReceipt(p);
  }});
  try{
   const result=await runOfflineRetryLoop({coordinator:c,signal:AbortSignal.any([abort.signal,AbortSignal.timeout(3000)]),baseDelayMs:2000,maxDelayMs:2000,pollMs:100,maxAttemptsPerCycle:1});
   assert.deepEqual(result,{attempted:2,acknowledged:1,uncertain:1,conflict:0});
   assert.equal(queue.getIntent(intent.requestId).status,INTENT_STATUS.ACKNOWLEDGED);
   assert.equal(queue.getIntent(quarantine.requestId).status,INTENT_STATUS.CONFLICT);
   assert.equal(queue.getIntent(quarantine.requestId).attemptCount,0n);
  }finally{queue.close();}
 });
});
