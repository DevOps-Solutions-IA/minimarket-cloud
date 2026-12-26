import { INTENT_STATUS, OfflineQueueError } from "../offline-terminal/queue.mjs";

const UUID_REGEX = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const SHA256_HEX_REGEX = /^[0-9a-f]{64}$/;
const INTEGER_STRING_REGEX = /^(?:0|-?[1-9][0-9]{0,18})$/;
const SAFE_CODE_REGEX = /^[A-Za-z0-9_.:-]{1,100}$/;

export const SYNC_OUTCOME = Object.freeze({
  ACKNOWLEDGED: "ACKNOWLEDGED",
  CONFLICT: "CONFLICT",
  UNCERTAIN: "UNCERTAIN",
});

export class OfflineSyncError extends Error {
  /**
   * @param {string} code
   * @param {string} [message]
   */
  constructor(code, message = code) {
    super(message);
    this.name = "OfflineSyncError";
    this.code = code;
  }
}

function isPlainObject(value) {
  return (
    value !== null &&
    typeof value === "object" &&
    !Array.isArray(value) &&
    Object.getPrototypeOf(value) === Object.prototype
  );
}

function isUuid(value) {
  return typeof value === "string" && UUID_REGEX.test(value);
}

function isSha256Hex(value) {
  return typeof value === "string" && SHA256_HEX_REGEX.test(value);
}

function isCanonicalIntString(value) {
  return typeof value === "string" && value.length <= 20 && INTEGER_STRING_REGEX.test(value);
}

function sanitizeConflictCode(value) {
  if (typeof value === "string" && SAFE_CODE_REGEX.test(value)) {
    return value;
  }
  return "AUTHORITATIVE_CONFLICT";
}

function sanitizeConflictReason(value) {
  if (typeof value === "string" && SAFE_CODE_REGEX.test(value)) {
    return value;
  }
  return "authoritative_conflict";
}

function validateBinding(receipt, intent) {
  if (!isPlainObject(receipt)) {
    return { ok: false, reason: "malformed_receipt" };
  }
  if (
    !isUuid(receipt.tenantId) ||
    !isUuid(receipt.storeId) ||
    !isUuid(receipt.terminalId) ||
    !isUuid(receipt.requestId) ||
    !isSha256Hex(receipt.payloadHash)
  ) {
    return { ok: false, reason: "malformed_receipt" };
  }
  if (
    receipt.tenantId !== intent.tenantId ||
    receipt.storeId !== intent.storeId ||
    receipt.terminalId !== intent.terminalId ||
    receipt.requestId !== intent.requestId ||
    receipt.payloadHash !== intent.payloadHash
  ) {
    return { ok: false, reason: "receipt_mismatch" };
  }
  return { ok: true };
}

function validateAuthoritativeAck(receipt, intent) {
  const binding = validateBinding(receipt, intent);
  if (!binding.ok) {
    return binding;
  }
  if (
    !isUuid(receipt.saleId) ||
    !isCanonicalIntString(receipt.totalMinor) ||
    !isCanonicalIntString(receipt.receivedMinor) ||
    !isCanonicalIntString(receipt.changeMinor)
  ) {
    return { ok: false, reason: "malformed_receipt" };
  }
  if (
    receipt.totalMinor !== intent.totalMinor.toString() ||
    receipt.receivedMinor !== intent.receivedMinor.toString() ||
    receipt.changeMinor !== intent.changeMinor.toString()
  ) {
    return { ok: false, reason: "receipt_mismatch" };
  }
  return { ok: true, saleId: receipt.saleId };
}

function buildTransportPayload(intent) {
  return {
    tenantId: intent.tenantId,
    storeId: intent.storeId,
    terminalId: intent.terminalId,
    shiftId: intent.shiftId,
    cashierId: intent.cashierId,
    requestId: intent.requestId,
    payloadHash: intent.payloadHash,
    totalMinor: intent.totalMinor.toString(),
    receivedMinor: intent.receivedMinor.toString(),
    changeMinor: intent.changeMinor.toString(),
    attemptCount: intent.attemptCount.toString(),
    canonicalPayload: intent.canonicalPayload,
    ...(intent.budgetId?{budgetId:intent.budgetId}:{}),
  };
}

/**
 * Offline sync coordinator; injected authenticated transport and durable replay.
 * Coordinates replay of queued offline intents against an injected trusted transport.
 */
export class OfflineSyncCoordinator {
  #queue;
  #transport;
  #timeoutMs;
  #nowMs;
  #inFlight = false;
  #transportStillRunning = false;

  /**
   * @param {object} options
   * @param {import("../offline-terminal/queue.mjs").OfflineTerminalQueue} options.queue
   * @param {(payload: object, context: { signal: AbortSignal }) => Promise<object>} options.transport
   * @param {number} [options.timeoutMs=5000]
   * @param {() => bigint} [options.nowMs]
   */
  constructor({ queue, transport, timeoutMs = 5000, nowMs = () => BigInt(Date.now()) }) {
    if (!queue || typeof queue.prepareReplay !== "function") {
      throw new OfflineSyncError("INVALID_CONFIG", "queue must be an OfflineTerminalQueue");
    }
    if (typeof transport !== "function") {
      throw new OfflineSyncError("INVALID_CONFIG", "transport must be a function");
    }
    if (!Number.isInteger(timeoutMs) || timeoutMs <= 0) {
      throw new OfflineSyncError("INVALID_CONFIG", "timeoutMs must be a positive integer");
    }
    if (typeof nowMs !== "function") {
      throw new OfflineSyncError("INVALID_CONFIG", "nowMs must be a function");
    }
    this.#queue = queue;
    this.#transport = transport;
    this.#timeoutMs = timeoutMs;
    this.#nowMs = nowMs;
  }

  get isBusy() {
    return this.#inFlight || this.#transportStillRunning;
  }

  #acquireLock() {
    if (this.#inFlight) {
      throw new OfflineSyncError("SYNC_IN_FLIGHT", "Sync operation already in flight");
    }
    if (this.#transportStillRunning) {
      throw new OfflineSyncError(
        "TRANSPORT_STILL_RUNNING",
        "Previous timed-out transport is still running; replay blocked",
      );
    }
    this.#inFlight = true;
  }

  async syncIntent(requestId) {
    this.#acquireLock();
    try {
      const prepared = this.#queue.prepareReplay(requestId, {
        reason: "sync_dispatch_in_flight",
        nowMs: this.#nowMs(),
      });

      return await this.#dispatchPrepared(prepared);
    } finally {
      this.#inFlight = false;
    }
  }

  /**
   * A durable, atomic due claim shared by all automatic coordinators on one journal.
   * The delay is longer than the transport timeout, and grows after each attempt.
   */
  async syncDue({shiftId,baseDelayMs=15000,maxDelayMs=300000}={}) {
    if(!Number.isSafeInteger(baseDelayMs)||!Number.isSafeInteger(maxDelayMs)||
       baseDelayMs<Math.max(1000,this.#timeoutMs+1000)||maxDelayMs<baseDelayMs||maxDelayMs>300000)
      throw new OfflineSyncError("INVALID_RETRY_POLICY");
    this.#acquireLock();
    try{
      const prepared=this.#queue.claimDueReplay({shiftId,nowMs:this.#nowMs(),baseDelayMs:BigInt(baseDelayMs),maxDelayMs:BigInt(maxDelayMs)});
      return prepared?await this.#dispatchPrepared(prepared,true):null;
    }finally{this.#inFlight=false;}
  }

  async #dispatchPrepared(prepared,automatic=false){
    const payload=buildTransportPayload(prepared);
    const {settled,timedOut,value}=await this.#invokeTransportWithTimeout(payload);
    let outcome;
    if(timedOut||!settled){
      outcome={requestId:prepared.requestId,outcome:SYNC_OUTCOME.UNCERTAIN,status:INTENT_STATUS.UNCERTAIN,reason:timedOut?"transport_timeout":"transport_error"};
    }else outcome=this.#applyReceipt(prepared,value);
    if(automatic&&outcome.outcome===SYNC_OUTCOME.UNCERTAIN)
      this.#queue.recordRetryUncertainty(prepared.requestId,{attemptCount:prepared.attemptCount,reason:outcome.reason,nowMs:this.#nowMs()});
    return outcome;
  }

  async syncNext(shiftId = undefined) {
    if (this.isBusy) {
      this.#acquireLock();
    }
    const unresolved = this.#queue
      .listUnresolved(shiftId)
      .filter(
        (intent) =>
          intent.status === INTENT_STATUS.PENDING || intent.status === INTENT_STATUS.UNCERTAIN,
      );
    if (unresolved.length === 0) {
      return null;
    }
    return this.syncIntent(unresolved[0].requestId);
  }

  async #invokeTransportWithTimeout(payload) {
    const controller = new AbortController();
    let timerId = undefined;
    let settled = false;

    this.#transportStillRunning = true;
    const transportPromise = Promise.resolve()
      .then(() => this.#transport(payload, { signal: controller.signal }))
      .then(
        (res) => {
          settled = true;
          this.#transportStillRunning = false;
          return { settled: true, timedOut: false, value: res };
        },
        () => {
          settled = true;
          this.#transportStillRunning = false;
          return { settled: false, timedOut: false, value: undefined };
        },
      );

    const timeoutPromise = new Promise((resolve) => {
      timerId = setTimeout(() => {
        if (!settled) {
          controller.abort();
          resolve({ settled: false, timedOut: true, value: undefined });
        }
      }, this.#timeoutMs);
    });

    try {
      return await Promise.race([transportPromise, timeoutPromise]);
    } finally {
      if (timerId !== undefined) {
        clearTimeout(timerId);
      }
    }
  }

  #applyReceipt(intent, receipt) {
    if (!isPlainObject(receipt)) {
      return {
        requestId: intent.requestId,
        outcome: SYNC_OUTCOME.UNCERTAIN,
        status: INTENT_STATUS.UNCERTAIN,
        reason: "malformed_receipt",
      };
    }

    if (receipt.outcome === SYNC_OUTCOME.ACKNOWLEDGED) {
      const check = validateAuthoritativeAck(receipt, intent);
      if (!check.ok) {
        return {
          requestId: intent.requestId,
          outcome: SYNC_OUTCOME.UNCERTAIN,
          status: INTENT_STATUS.UNCERTAIN,
          reason: check.reason,
        };
      }
      const updated = this.#queue.acknowledgeIntent(intent.requestId, {
        serverSaleId: check.saleId,
        nowMs: this.#nowMs(),
      });
      return {
        requestId: updated.requestId,
        outcome: SYNC_OUTCOME.ACKNOWLEDGED,
        status: updated.status,
        saleId: updated.serverSaleId,
      };
    }

    if(receipt.outcome==="PENDING_REVIEW"){
      const binding=validateBinding(receipt,intent);
      return {requestId:intent.requestId,outcome:SYNC_OUTCOME.UNCERTAIN,status:INTENT_STATUS.UNCERTAIN,reason:binding.ok?sanitizeConflictCode(receipt.reason):binding.reason};
    }
    if(receipt.outcome==="NO_PHYSICAL_SALE"){
      const binding=validateBinding(receipt,intent);
      if(!binding.ok)return {requestId:intent.requestId,outcome:SYNC_OUTCOME.UNCERTAIN,status:INTENT_STATUS.UNCERTAIN,reason:binding.reason};
      const updated=this.#queue.quarantineConflict(intent.requestId,{errorCode:"VERIFIED_NO_PHYSICAL_SALE",reason:"authoritative_review_requires_local_reconciliation",nowMs:this.#nowMs()});
      return {requestId:updated.requestId,outcome:SYNC_OUTCOME.CONFLICT,status:updated.status,errorCode:updated.lastErrorCode};
    }
    if (receipt.outcome === SYNC_OUTCOME.CONFLICT) {
      const binding = validateBinding(receipt, intent);
      if (!binding.ok) {
        return {
          requestId: intent.requestId,
          outcome: SYNC_OUTCOME.UNCERTAIN,
          status: INTENT_STATUS.UNCERTAIN,
          reason: binding.reason,
        };
      }
      const updated = this.#queue.quarantineConflict(intent.requestId, {
        errorCode: sanitizeConflictCode(receipt.errorCode),
        reason: sanitizeConflictReason(receipt.reason),
        nowMs: this.#nowMs(),
      });
      return {
        requestId: updated.requestId,
        outcome: SYNC_OUTCOME.CONFLICT,
        status: updated.status,
        errorCode: updated.lastErrorCode,
      };
    }

    return {
      requestId: intent.requestId,
      outcome: SYNC_OUTCOME.UNCERTAIN,
      status: INTENT_STATUS.UNCERTAIN,
      reason: "malformed_receipt",
    };
  }
}

export { OfflineQueueError };
