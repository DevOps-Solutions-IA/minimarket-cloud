import { createHash, randomUUID } from "node:crypto";
import { DatabaseSync } from "node:sqlite";

export const MAX_I64 = 9223372036854775807n;
export const MIN_I64 = -9223372036854775808n;
export const MAX_LINES_PER_CHECKOUT = 100;
export const DEFAULT_MAX_UNRESOLVED_INTENTS = 1000;
export const MAX_UNRESOLVED_INTENTS_LIMIT = 100000;
export const MAX_REASON_LENGTH = 500;
export const MAX_CODE_LENGTH = 100;

export const INTENT_STATUS = Object.freeze({
  PENDING: "pending",
  ACKNOWLEDGED: "acknowledged",
  CONFLICT: "conflict",
  UNCERTAIN: "uncertain",
});

export const RECONCILIATION_DECISION = Object.freeze({
  ACCEPT_ON_SERVER: "ACCEPT_ON_SERVER",
  VOID_AND_RELEASE_BUDGET: "VOID_AND_RELEASE_BUDGET",
  VOID_KEEP_BUDGET_CONSUMED: "VOID_KEEP_BUDGET_CONSUMED",
});

export const BASE_UNIT = Object.freeze({
  EACH: "EACH",
  GRAM: "GRAM",
});

const UUID_REGEX = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const INTEGER_STRING_REGEX = /^(?:0|-?[1-9][0-9]{0,18})$/;
const ELECTRONIC_PAYMENT_KEYS = new Set([
  "paymentIds",
  "tenders",
  "cardToken",
  "cardReference",
  "transferReference",
  "providerReference",
  "externalPaymentId",
]);

/**
 * Typed error raised by the offline terminal queue for validation, conflict,
 * budget, and state-transition failures.
 */
export class OfflineQueueError extends Error {
  /**
   * @param {string} code
   * @param {string} [message]
   * @param {Record<string, unknown>} [details]
   */
  constructor(code, message = code, details = undefined) {
    super(message);
    this.name = "OfflineQueueError";
    this.code = code;
    if (details !== undefined) {
      this.details = details;
    }
  }
}

function assertPlainObject(value, label = "input") {
  if (
    value === null ||
    typeof value !== "object" ||
    Array.isArray(value) ||
    Object.getPrototypeOf(value) !== Object.prototype
  ) {
    throw new OfflineQueueError("INVALID_INPUT", `${label} must be a plain object`);
  }
}

function assertAllowedKeys(obj, allowedKeys, label = "input") {
  for (const key of Object.keys(obj)) {
    if (!allowedKeys.has(key)) {
      throw new OfflineQueueError("INVALID_INPUT", `Unexpected field ${key} in ${label}`);
    }
  }
}

function parseUuid(value, label = "id") {
  if (typeof value !== "string" || !UUID_REGEX.test(value)) {
    throw new OfflineQueueError("INVALID_INPUT", `${label} must be a lowercase canonical UUID`);
  }
  return value;
}

function assertInt64(value) {
  if (value < MIN_I64 || value > MAX_I64) {
    throw new OfflineQueueError("INTEGER_OVERFLOW", "Integer exceeds signed 64-bit range");
  }
  return value;
}

/**
 * Parse an exact 64-bit integer from a BigInt or canonical decimal string.
 * JS Numbers are explicitly rejected to avoid floating-point or safe-integer ambiguity.
 */
export function parseExactInt64(value, label = "integer") {
  let parsed;
  if (typeof value === "bigint") {
    parsed = value;
  } else if (typeof value === "string") {
    if (value.length > 20 || !INTEGER_STRING_REGEX.test(value)) {
      throw new OfflineQueueError("INVALID_INPUT", `${label} must be a canonical integer string`);
    }
    parsed = BigInt(value);
  } else {
    throw new OfflineQueueError(
      "INVALID_INPUT",
      `${label} must be a bigint or canonical integer string`,
    );
  }
  return assertInt64(parsed);
}

export function parseNonNegativeInt64(value, label = "integer") {
  const parsed = parseExactInt64(value, label);
  if (parsed < 0n) {
    throw new OfflineQueueError("INVALID_INPUT", `${label} must be non-negative`);
  }
  return parsed;
}

export function parsePositiveInt64(value, label = "integer") {
  const parsed = parseExactInt64(value, label);
  if (parsed <= 0n) {
    throw new OfflineQueueError("INVALID_INPUT", `${label} must be positive`);
  }
  return parsed;
}

function parseBoundedText(value, maxLength, label = "text") {
  if (typeof value !== "string") {
    throw new OfflineQueueError("INVALID_INPUT", `${label} must be a string`);
  }
  if (value.includes("\u0000")) {
    throw new OfflineQueueError("INVALID_INPUT", `${label} must not contain null bytes`);
  }
  const trimmed = value.trim();
  if (trimmed.length === 0 || trimmed.length > maxLength) {
    throw new OfflineQueueError(
      "INVALID_INPUT",
      `${label} length must be between 1 and ${maxLength}`,
    );
  }
  return trimmed;
}

function parseTimestampMs(value, label = "nowMs") {
  if (value === undefined) {
    return BigInt(Date.now());
  }
  return parseNonNegativeInt64(value, label);
}

/**
 * Exact ratio rounding with ties away from zero using arbitrary-precision BigInt
 * intermediates and signed 64-bit output bounds, matching packages/domain/src/exact.ts.
 */
export function roundRatio(numerator, denominator) {
  if (typeof numerator !== "bigint" || typeof denominator !== "bigint" || denominator <= 0n) {
    throw new OfflineQueueError("INVALID_INPUT", "roundRatio requires bigint with positive denominator");
  }
  const sign = numerator < 0n ? -1n : 1n;
  const abs = numerator * sign;
  const quotient = abs / denominator;
  const remainder = abs % denominator;
  const rounded = quotient + (remainder * 2n >= denominator ? 1n : 0n);
  return assertInt64(sign * rounded);
}

export function computeLineTotalMinor(baseUnit, unitPriceMinor, quantity) {
  const price = parseNonNegativeInt64(unitPriceMinor, "unitPriceMinor");
  const qty = parsePositiveInt64(quantity, "quantity");
  if (baseUnit !== BASE_UNIT.EACH && baseUnit !== BASE_UNIT.GRAM) {
    throw new OfflineQueueError("INVALID_INPUT", "baseUnit must be EACH or GRAM");
  }
  return roundRatio(price * qty, baseUnit === BASE_UNIT.GRAM ? 1000n : 1n);
}

function sha256Hex(text) {
  return createHash("sha256").update(text, "utf8").digest("hex");
}

function validateIdentityInput(input) {
  assertPlainObject(input, "identity");
  return {
    tenantId: parseUuid(input.tenantId, "tenantId"),
    storeId: parseUuid(input.storeId, "storeId"),
    terminalId: parseUuid(input.terminalId, "terminalId"),
  };
}

function validateOptionalIdentityMatch(input, expected) {
  if (input.tenantId !== undefined && parseUuid(input.tenantId, "tenantId") !== expected.tenantId) {
    throw new OfflineQueueError("IDENTITY_MISMATCH", "tenantId does not match terminal identity");
  }
  if (input.storeId !== undefined && parseUuid(input.storeId, "storeId") !== expected.storeId) {
    throw new OfflineQueueError("IDENTITY_MISMATCH", "storeId does not match terminal identity");
  }
  if (input.terminalId !== undefined && parseUuid(input.terminalId, "terminalId") !== expected.terminalId) {
    throw new OfflineQueueError("IDENTITY_MISMATCH", "terminalId does not match terminal identity");
  }
}

const SCHEMA_SQL = `
PRAGMA busy_timeout = 5000;
PRAGMA journal_mode = WAL;
PRAGMA synchronous = FULL;
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS terminal_identity (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  tenant_id TEXT NOT NULL,
  store_id TEXT NOT NULL,
  terminal_id TEXT NOT NULL,
  authority_mode TEXT NOT NULL CHECK (authority_mode = 'LOCAL_PREALLOCATED_NOT_GLOBAL_AUTHORITY'),
  created_at_ms INTEGER NOT NULL CHECK (created_at_ms >= 0)
);

CREATE TRIGGER IF NOT EXISTS trg_terminal_identity_no_update
BEFORE UPDATE ON terminal_identity
BEGIN
  SELECT RAISE(ABORT, 'IMMUTABLE_TERMINAL_IDENTITY');
END;

CREATE TRIGGER IF NOT EXISTS trg_terminal_identity_no_delete
BEFORE DELETE ON terminal_identity
BEGIN
  SELECT RAISE(ABORT, 'IMMUTABLE_TERMINAL_IDENTITY');
END;

CREATE TABLE IF NOT EXISTS catalog_prices (
  product_id TEXT NOT NULL,
  price_version INTEGER NOT NULL CHECK (price_version > 0),
  base_unit TEXT NOT NULL CHECK (base_unit IN ('EACH', 'GRAM')),
  price_minor INTEGER NOT NULL CHECK (price_minor >= 0),
  effective_at_ms INTEGER NOT NULL CHECK (effective_at_ms >= 0),
  expires_at_ms INTEGER CHECK (expires_at_ms IS NULL OR expires_at_ms > effective_at_ms),
  synced_at_ms INTEGER NOT NULL CHECK (synced_at_ms >= 0),
  PRIMARY KEY (product_id, price_version)
);

CREATE TRIGGER IF NOT EXISTS trg_catalog_prices_no_update
BEFORE UPDATE ON catalog_prices
BEGIN
  SELECT RAISE(ABORT, 'IMMUTABLE_PRICE_VERSION');
END;

CREATE TRIGGER IF NOT EXISTS trg_catalog_prices_no_delete
BEFORE DELETE ON catalog_prices
BEGIN
  SELECT RAISE(ABORT, 'IMMUTABLE_PRICE_VERSION');
END;

CREATE TABLE IF NOT EXISTS stock_allocations (
  allocation_id TEXT PRIMARY KEY,
  tenant_id TEXT NOT NULL,
  store_id TEXT NOT NULL,
  terminal_id TEXT NOT NULL,
  product_id TEXT NOT NULL,
  lease_version INTEGER NOT NULL CHECK (lease_version > 0),
  allocated_qty INTEGER NOT NULL CHECK (allocated_qty > 0),
  remaining_qty INTEGER NOT NULL CHECK (remaining_qty >= 0 AND remaining_qty <= allocated_qty),
  expires_at_ms INTEGER NOT NULL CHECK (expires_at_ms > 0),
  authority_scope TEXT NOT NULL CHECK (authority_scope = 'PREALLOCATED_TERMINAL_BUDGET'),
  created_at_ms INTEGER NOT NULL CHECK (created_at_ms >= 0)
);

CREATE INDEX IF NOT EXISTS idx_stock_allocations_lookup
  ON stock_allocations (tenant_id, store_id, terminal_id, product_id, expires_at_ms, allocation_id);

CREATE TRIGGER IF NOT EXISTS trg_stock_allocations_immutable_meta
BEFORE UPDATE ON stock_allocations
WHEN
  NEW.allocation_id <> OLD.allocation_id OR
  NEW.tenant_id <> OLD.tenant_id OR
  NEW.store_id <> OLD.store_id OR
  NEW.terminal_id <> OLD.terminal_id OR
  NEW.product_id <> OLD.product_id OR
  NEW.lease_version <> OLD.lease_version OR
  NEW.allocated_qty <> OLD.allocated_qty OR
  NEW.expires_at_ms <> OLD.expires_at_ms OR
  NEW.authority_scope <> OLD.authority_scope OR
  NEW.created_at_ms <> OLD.created_at_ms
BEGIN
  SELECT RAISE(ABORT, 'IMMUTABLE_ALLOCATION_METADATA');
END;

CREATE TRIGGER IF NOT EXISTS trg_stock_allocations_no_delete
BEFORE DELETE ON stock_allocations
BEGIN
  SELECT RAISE(ABORT, 'IMMUTABLE_ALLOCATION');
END;

CREATE TABLE IF NOT EXISTS imported_quote_batches (
  batch_id TEXT PRIMARY KEY, payload TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS imported_quotes (
  request_id TEXT PRIMARY KEY, batch_id TEXT NOT NULL REFERENCES imported_quote_batches(batch_id),
  shift_id TEXT NOT NULL, cashier_id TEXT NOT NULL, total_minor INTEGER NOT NULL CHECK(total_minor>=0),
  expires_at_ms INTEGER NOT NULL CHECK(expires_at_ms>0), lines TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS imported_quote_allocations (
  allocation_id TEXT PRIMARY KEY REFERENCES stock_allocations(allocation_id),
  request_id TEXT NOT NULL REFERENCES imported_quotes(request_id)
);
CREATE TRIGGER IF NOT EXISTS trg_imported_quote_batches_no_update BEFORE UPDATE ON imported_quote_batches BEGIN SELECT RAISE(ABORT,'IMMUTABLE_QUOTE'); END;
CREATE TRIGGER IF NOT EXISTS trg_imported_quote_batches_no_delete BEFORE DELETE ON imported_quote_batches BEGIN SELECT RAISE(ABORT,'IMMUTABLE_QUOTE'); END;
CREATE TRIGGER IF NOT EXISTS trg_imported_quotes_no_update BEFORE UPDATE ON imported_quotes BEGIN SELECT RAISE(ABORT,'IMMUTABLE_QUOTE'); END;
CREATE TRIGGER IF NOT EXISTS trg_imported_quotes_no_delete BEFORE DELETE ON imported_quotes BEGIN SELECT RAISE(ABORT,'IMMUTABLE_QUOTE'); END;
CREATE TRIGGER IF NOT EXISTS trg_imported_quote_allocations_no_update BEFORE UPDATE ON imported_quote_allocations BEGIN SELECT RAISE(ABORT,'IMMUTABLE_QUOTE'); END;
CREATE TRIGGER IF NOT EXISTS trg_imported_quote_allocations_no_delete BEFORE DELETE ON imported_quote_allocations BEGIN SELECT RAISE(ABORT,'IMMUTABLE_QUOTE'); END;

CREATE TABLE IF NOT EXISTS imported_budgets (
 budget_id TEXT PRIMARY KEY,shift_id TEXT NOT NULL,cashier_id TEXT NOT NULL,expires_at_ms INTEGER NOT NULL,payload TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS imported_budget_allocations (
 allocation_id TEXT PRIMARY KEY REFERENCES stock_allocations(allocation_id),
 budget_id TEXT NOT NULL REFERENCES imported_budgets(budget_id),price_version INTEGER NOT NULL CHECK(price_version>0)
);
CREATE TRIGGER IF NOT EXISTS trg_imported_budgets_no_update BEFORE UPDATE ON imported_budgets BEGIN SELECT RAISE(ABORT,'IMMUTABLE_BUDGET'); END;
CREATE TRIGGER IF NOT EXISTS trg_imported_budgets_no_delete BEFORE DELETE ON imported_budgets BEGIN SELECT RAISE(ABORT,'IMMUTABLE_BUDGET'); END;
CREATE TRIGGER IF NOT EXISTS trg_imported_budget_allocations_no_update BEFORE UPDATE ON imported_budget_allocations BEGIN SELECT RAISE(ABORT,'IMMUTABLE_BUDGET'); END;
CREATE TRIGGER IF NOT EXISTS trg_imported_budget_allocations_no_delete BEFORE DELETE ON imported_budget_allocations BEGIN SELECT RAISE(ABORT,'IMMUTABLE_BUDGET'); END;

CREATE TABLE IF NOT EXISTS checkout_intents (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  intent_id TEXT NOT NULL UNIQUE,
  request_id TEXT NOT NULL UNIQUE,
  tenant_id TEXT NOT NULL,
  store_id TEXT NOT NULL,
  terminal_id TEXT NOT NULL,
  shift_id TEXT NOT NULL,
  cashier_id TEXT NOT NULL,
  tender_method TEXT NOT NULL CHECK (tender_method = 'CASH'),
  canonical_payload TEXT NOT NULL,
  payload_hash TEXT NOT NULL,
  total_minor INTEGER NOT NULL CHECK (total_minor >= 0),
  received_minor INTEGER NOT NULL CHECK (received_minor >= total_minor),
  change_minor INTEGER NOT NULL CHECK (change_minor = received_minor - total_minor),
  status TEXT NOT NULL CHECK (status IN ('pending', 'uncertain', 'acknowledged', 'conflict')),
  quarantined INTEGER NOT NULL DEFAULT 0 CHECK (quarantined IN (0, 1)),
  attempt_count INTEGER NOT NULL DEFAULT 0 CHECK (attempt_count >= 0),
  last_error_code TEXT,
  last_error_reason TEXT,
  server_sale_id TEXT,
  reconciliation_id TEXT,
  reconciliation_decision TEXT CHECK (
    reconciliation_decision IS NULL OR
    reconciliation_decision IN ('ACCEPT_ON_SERVER', 'VOID_AND_RELEASE_BUDGET', 'VOID_KEEP_BUDGET_CONSUMED')
  ),
  reconciled_at_ms INTEGER,
  created_at_ms INTEGER NOT NULL CHECK (created_at_ms >= 0),
  updated_at_ms INTEGER NOT NULL CHECK (updated_at_ms >= created_at_ms)
);

CREATE INDEX IF NOT EXISTS idx_checkout_intents_shift_status
  ON checkout_intents (shift_id, status, quarantined, reconciled_at_ms);
CREATE INDEX IF NOT EXISTS idx_checkout_intents_retry ON checkout_intents (status,quarantined,updated_at_ms,seq);

CREATE TRIGGER IF NOT EXISTS trg_checkout_intents_no_delete
BEFORE DELETE ON checkout_intents
BEGIN
  SELECT RAISE(ABORT, 'IMMUTABLE_CHECKOUT_INTENT');
END;

CREATE TRIGGER IF NOT EXISTS trg_checkout_intents_immutable_core
BEFORE UPDATE ON checkout_intents
WHEN
  NEW.seq <> OLD.seq OR
  NEW.intent_id <> OLD.intent_id OR
  NEW.request_id <> OLD.request_id OR
  NEW.tenant_id <> OLD.tenant_id OR
  NEW.store_id <> OLD.store_id OR
  NEW.terminal_id <> OLD.terminal_id OR
  NEW.shift_id <> OLD.shift_id OR
  NEW.cashier_id <> OLD.cashier_id OR
  NEW.tender_method <> OLD.tender_method OR
  NEW.canonical_payload <> OLD.canonical_payload OR
  NEW.payload_hash <> OLD.payload_hash OR
  NEW.total_minor <> OLD.total_minor OR
  NEW.received_minor <> OLD.received_minor OR
  NEW.change_minor <> OLD.change_minor OR
  NEW.created_at_ms <> OLD.created_at_ms
BEGIN
  SELECT RAISE(ABORT, 'IMMUTABLE_CHECKOUT_INTENT');
END;

CREATE TRIGGER IF NOT EXISTS trg_checkout_intents_quarantine_guard
BEFORE UPDATE ON checkout_intents
WHEN OLD.quarantined = 1 AND NEW.quarantined = 0 AND (NEW.reconciliation_id IS NULL OR NEW.reconciled_at_ms IS NULL)
BEGIN
  SELECT RAISE(ABORT, 'RECONCILIATION_REQUIRED_TO_CLEAR_QUARANTINE');
END;

CREATE TABLE IF NOT EXISTS checkout_intent_lines (
  intent_id TEXT NOT NULL REFERENCES checkout_intents(intent_id),
  line_index INTEGER NOT NULL CHECK (line_index >= 0),
  product_id TEXT NOT NULL,
  price_version INTEGER NOT NULL CHECK (price_version > 0),
  base_unit TEXT NOT NULL CHECK (base_unit IN ('EACH', 'GRAM')),
  unit_price_minor INTEGER NOT NULL CHECK (unit_price_minor >= 0),
  quantity INTEGER NOT NULL CHECK (quantity > 0),
  line_total_minor INTEGER NOT NULL CHECK (line_total_minor >= 0),
  PRIMARY KEY (intent_id, line_index)
);

CREATE TRIGGER IF NOT EXISTS trg_checkout_intent_lines_no_update
BEFORE UPDATE ON checkout_intent_lines
BEGIN
  SELECT RAISE(ABORT, 'IMMUTABLE_CHECKOUT_INTENT_LINE');
END;

CREATE TRIGGER IF NOT EXISTS trg_checkout_intent_lines_no_delete
BEFORE DELETE ON checkout_intent_lines
BEGIN
  SELECT RAISE(ABORT, 'IMMUTABLE_CHECKOUT_INTENT_LINE');
END;

CREATE TABLE IF NOT EXISTS intent_allocation_consumptions (
  intent_id TEXT NOT NULL REFERENCES checkout_intents(intent_id),
  allocation_id TEXT NOT NULL REFERENCES stock_allocations(allocation_id),
  product_id TEXT NOT NULL,
  consumed_qty INTEGER NOT NULL CHECK (consumed_qty > 0),
  released_qty INTEGER NOT NULL DEFAULT 0 CHECK (released_qty >= 0 AND released_qty <= consumed_qty),
  PRIMARY KEY (intent_id, allocation_id)
);

CREATE TRIGGER IF NOT EXISTS trg_intent_alloc_immutable_core
BEFORE UPDATE ON intent_allocation_consumptions
WHEN
  NEW.intent_id <> OLD.intent_id OR
  NEW.allocation_id <> OLD.allocation_id OR
  NEW.product_id <> OLD.product_id OR
  NEW.consumed_qty <> OLD.consumed_qty
BEGIN
  SELECT RAISE(ABORT, 'IMMUTABLE_ALLOCATION_CONSUMPTION');
END;

CREATE TRIGGER IF NOT EXISTS trg_intent_alloc_no_delete
BEFORE DELETE ON intent_allocation_consumptions
BEGIN
  SELECT RAISE(ABORT, 'IMMUTABLE_ALLOCATION_CONSUMPTION');
END;

CREATE TABLE IF NOT EXISTS intent_events (
  event_id INTEGER PRIMARY KEY AUTOINCREMENT,
  intent_id TEXT NOT NULL REFERENCES checkout_intents(intent_id),
  request_id TEXT NOT NULL,
  from_status TEXT,
  to_status TEXT NOT NULL,
  event_type TEXT NOT NULL,
  detail_json TEXT NOT NULL,
  created_at_ms INTEGER NOT NULL CHECK (created_at_ms >= 0)
);

CREATE TRIGGER IF NOT EXISTS trg_intent_events_no_update
BEFORE UPDATE ON intent_events
BEGIN
  SELECT RAISE(ABORT, 'IMMUTABLE_INTENT_EVENT');
END;

CREATE TRIGGER IF NOT EXISTS trg_intent_events_no_delete
BEFORE DELETE ON intent_events
BEGIN
  SELECT RAISE(ABORT, 'IMMUTABLE_INTENT_EVENT');
END;

CREATE TABLE IF NOT EXISTS shift_closures (
  shift_id TEXT PRIMARY KEY,
  close_request_id TEXT NOT NULL UNIQUE,
  tenant_id TEXT NOT NULL,
  store_id TEXT NOT NULL,
  terminal_id TEXT NOT NULL,
  closed_at_ms INTEGER NOT NULL CHECK (closed_at_ms >= 0)
);

CREATE TRIGGER IF NOT EXISTS trg_shift_closures_no_update
BEFORE UPDATE ON shift_closures
BEGIN
  SELECT RAISE(ABORT, 'IMMUTABLE_SHIFT_CLOSURE');
END;

CREATE TRIGGER IF NOT EXISTS trg_shift_closures_no_delete
BEFORE DELETE ON shift_closures
BEGIN
  SELECT RAISE(ABORT, 'IMMUTABLE_SHIFT_CLOSURE');
END;
`;

/**
 * Durable terminal-local SQLite journal for synthetic cash-only offline checkout intents.
 * Local price snapshots and preallocated stock budgets are bounded terminal caches, NOT
 * global store authority.
 */
export class OfflineTerminalQueue {
  #db;
  #identity;
  #maxUnresolvedIntents;
  #closed = false;
  #transactionActive = false;

  /**
   * @param {DatabaseSync} db
   * @param {{ tenantId: string, storeId: string, terminalId: string }} identity
   * @param {number} maxUnresolvedIntents
   */
  constructor(db, identity, maxUnresolvedIntents) {
    this.#db = db;
    this.#identity = Object.freeze({ ...identity });
    this.#maxUnresolvedIntents = maxUnresolvedIntents;
  }

  /**
   * Open or initialize a terminal-local SQLite journal at `dbPath`.
   * Rejects opening an existing journal with a mismatched store/terminal identity.
   */
  static open(dbPath, options) {
    if (typeof dbPath !== "string" || dbPath.trim().length === 0) {
      throw new OfflineQueueError("INVALID_INPUT", "dbPath must be a non-empty string");
    }
    assertPlainObject(options, "open options");
    assertAllowedKeys(
      options,
      new Set(["tenantId", "storeId", "terminalId", "maxUnresolvedIntents", "nowMs"]),
      "open options",
    );
    const identity = validateIdentityInput(options);
    const maxUnresolvedIntents =
      options.maxUnresolvedIntents === undefined
        ? DEFAULT_MAX_UNRESOLVED_INTENTS
        : Number(parsePositiveInt64(options.maxUnresolvedIntents, "maxUnresolvedIntents"));
    if (maxUnresolvedIntents > MAX_UNRESOLVED_INTENTS_LIMIT) {
      throw new OfflineQueueError(
        "INVALID_INPUT",
        `maxUnresolvedIntents cannot exceed ${MAX_UNRESOLVED_INTENTS_LIMIT}`,
      );
    }
    const nowMs = parseTimestampMs(options.nowMs, "nowMs");

    const db = new DatabaseSync(dbPath, { readBigInts: true });
    try {
      db.exec(SCHEMA_SQL);
      db.exec("BEGIN IMMEDIATE");
      try {
        const existing = db
          .prepare("SELECT tenant_id, store_id, terminal_id FROM terminal_identity WHERE id = 1")
          .get();
        if (existing) {
          if (
            existing.tenant_id !== identity.tenantId ||
            existing.store_id !== identity.storeId ||
            existing.terminal_id !== identity.terminalId
          ) {
            throw new OfflineQueueError(
              "IDENTITY_MISMATCH",
              "Existing journal identity does not match requested tenantId/storeId/terminalId",
              {
                expected: {
                  tenantId: existing.tenant_id,
                  storeId: existing.store_id,
                  terminalId: existing.terminal_id,
                },
                received: identity,
              },
            );
          }
        } else {
          db.prepare(
            `INSERT INTO terminal_identity (id, tenant_id, store_id, terminal_id, authority_mode, created_at_ms)
             VALUES (1, ?, ?, ?, 'LOCAL_PREALLOCATED_NOT_GLOBAL_AUTHORITY', ?)`,
          ).run(identity.tenantId, identity.storeId, identity.terminalId, nowMs);
        }
        db.exec("COMMIT");
      } catch (err) {
        db.exec("ROLLBACK");
        throw err;
      }
      return new OfflineTerminalQueue(db, identity, maxUnresolvedIntents);
    } catch (err) {
      db.close();
      throw err;
    }
  }

  get identity() {
    return this.#identity;
  }

  get isOpen() {
    return !this.#closed;
  }

  close() {
    if (!this.#closed) {
      this.#closed = true;
      this.#db.close();
    }
  }

  #ensureOpen() {
    if (this.#closed) {
      throw new OfflineQueueError("QUEUE_CLOSED", "OfflineTerminalQueue is closed");
    }
  }

  #withImmediateTx(fn) {
    this.#ensureOpen();
    if (this.#transactionActive) return fn(); // Internal synchronous calls participate in outer transaction.
    this.#db.exec("BEGIN IMMEDIATE");
    this.#transactionActive = true;
    try {
      const result = fn();
      this.#db.exec("COMMIT");
      return result;
    } catch (err) {
      try {
        this.#db.exec("ROLLBACK");
      } catch {
        // Preserve the original failure if SQLite already rolled back.
      }
      throw err;
    } finally {
      this.#transactionActive = false;
    }
  }

  #recordEvent(intentId, requestId, fromStatus, toStatus, eventType, detail, nowMs) {
    this.#db
      .prepare(
        `INSERT INTO intent_events (intent_id, request_id, from_status, to_status, event_type, detail_json, created_at_ms)
         VALUES (?, ?, ?, ?, ?, ?, ?)`,
      )
      .run(intentId, requestId, fromStatus, toStatus, eventType, JSON.stringify(detail), nowMs);
  }

  #loadIntentByRequestId(requestId) {
    const row = this.#db
      .prepare("SELECT * FROM checkout_intents WHERE request_id = ?")
      .get(requestId);
    if (!row) {
      return null;
    }
    const lines = this.#db
      .prepare(
        `SELECT line_index, product_id, price_version, base_unit, unit_price_minor, quantity, line_total_minor
         FROM checkout_intent_lines
         WHERE intent_id = ?
         ORDER BY line_index ASC`,
      )
      .all(row.intent_id);
    const consumptions = this.#db
      .prepare(
        `SELECT allocation_id, product_id, consumed_qty, released_qty
         FROM intent_allocation_consumptions
         WHERE intent_id = ?
         ORDER BY allocation_id ASC`,
      )
      .all(row.intent_id);

    return {
      seq: row.seq,
      intentId: row.intent_id,
      requestId: row.request_id,
      tenantId: row.tenant_id,
      storeId: row.store_id,
      terminalId: row.terminal_id,
      shiftId: row.shift_id,
      cashierId: row.cashier_id,
      tenderMethod: row.tender_method,
      canonicalPayload: row.canonical_payload,
      ...(JSON.parse(row.canonical_payload).budgetId?{budgetId:JSON.parse(row.canonical_payload).budgetId}:{}),
      payloadHash: row.payload_hash,
      totalMinor: row.total_minor,
      receivedMinor: row.received_minor,
      changeMinor: row.change_minor,
      status: row.status,
      quarantined: row.quarantined === 1n,
      reconciled: row.reconciled_at_ms !== null,
      attemptCount: row.attempt_count,
      lastErrorCode: row.last_error_code,
      lastErrorReason: row.last_error_reason,
      serverSaleId: row.server_sale_id,
      reconciliationId: row.reconciliation_id,
      reconciliationDecision: row.reconciliation_decision,
      reconciledAtMs: row.reconciled_at_ms,
      createdAtMs: row.created_at_ms,
      updatedAtMs: row.updated_at_ms,
      lines: lines.map((l) => ({
        lineIndex: l.line_index,
        productId: l.product_id,
        priceVersion: l.price_version,
        baseUnit: l.base_unit,
        unitPriceMinor: l.unit_price_minor,
        quantity: l.quantity,
        lineTotalMinor: l.line_total_minor,
      })),
      allocations: consumptions.map((c) => ({
        allocationId: c.allocation_id,
        productId: c.product_id,
        consumedQty: c.consumed_qty,
        releasedQty: c.released_qty,
      })),
    };
  }

  /**
   * Load an immutable versioned price snapshot into the local catalog cache.
   */
  upsertCatalogPrice(input) {
    assertPlainObject(input, "catalog price");
    assertAllowedKeys(
      input,
      new Set([
        "productId",
        "priceVersion",
        "baseUnit",
        "priceMinor",
        "effectiveAtMs",
        "expiresAtMs",
        "nowMs",
      ]),
      "catalog price",
    );
    const productId = parseUuid(input.productId, "productId");
    const priceVersion = parsePositiveInt64(input.priceVersion, "priceVersion");
    if (input.baseUnit !== BASE_UNIT.EACH && input.baseUnit !== BASE_UNIT.GRAM) {
      throw new OfflineQueueError("INVALID_INPUT", "baseUnit must be EACH or GRAM");
    }
    const priceMinor = parseNonNegativeInt64(input.priceMinor, "priceMinor");
    const nowMs = parseTimestampMs(input.nowMs, "nowMs");
    const effectiveAtMs =
      input.effectiveAtMs === undefined
        ? nowMs
        : parseNonNegativeInt64(input.effectiveAtMs, "effectiveAtMs");
    const expiresAtMs =
      input.expiresAtMs === undefined || input.expiresAtMs === null
        ? null
        : parsePositiveInt64(input.expiresAtMs, "expiresAtMs");
    if (expiresAtMs !== null && expiresAtMs <= effectiveAtMs) {
      throw new OfflineQueueError("INVALID_INPUT", "expiresAtMs must exceed effectiveAtMs");
    }

    return this.#withImmediateTx(() => {
      const existing = this.#db
        .prepare(
          `SELECT base_unit, price_minor, effective_at_ms, expires_at_ms
           FROM catalog_prices WHERE product_id = ? AND price_version = ?`,
        )
        .get(productId, priceVersion);
      if (existing) {
        if (
          existing.base_unit !== input.baseUnit ||
          existing.price_minor !== priceMinor ||
          existing.effective_at_ms !== effectiveAtMs ||
          existing.expires_at_ms !== expiresAtMs
        ) {
          throw new OfflineQueueError(
            "PRICE_VERSION_CONFLICT",
            "Existing price version is immutable and differs from provided values",
          );
        }
        return { productId, priceVersion, baseUnit: input.baseUnit, priceMinor, inserted: false };
      }

      this.#db
        .prepare(
          `INSERT INTO catalog_prices
           (product_id, price_version, base_unit, price_minor, effective_at_ms, expires_at_ms, synced_at_ms)
           VALUES (?, ?, ?, ?, ?, ?, ?)`,
        )
        .run(productId, priceVersion, input.baseUnit, priceMinor, effectiveAtMs, expiresAtMs, nowMs);

      return { productId, priceVersion, baseUnit: input.baseUnit, priceMinor, inserted: true };
    });
  }

  /**
   * Import a preallocated per-product stock budget (synthetic/cached lease) for this terminal.
   * Local stock budgets do not represent authoritative global store inventory.
   */
  grantStockAllocation(input) {
    assertPlainObject(input, "stock allocation");
    assertAllowedKeys(
      input,
      new Set([
        "allocationId",
        "tenantId",
        "storeId",
        "terminalId",
        "productId",
        "leaseVersion",
        "allocatedQty",
        "expiresAtMs",
        "nowMs",
      ]),
      "stock allocation",
    );
    validateOptionalIdentityMatch(input, this.#identity);
    const allocationId = parseUuid(input.allocationId, "allocationId");
    const productId = parseUuid(input.productId, "productId");
    const leaseVersion =
      input.leaseVersion === undefined
        ? 1n
        : parsePositiveInt64(input.leaseVersion, "leaseVersion");
    const allocatedQty = parsePositiveInt64(input.allocatedQty, "allocatedQty");
    const expiresAtMs = parsePositiveInt64(input.expiresAtMs, "expiresAtMs");
    const nowMs = parseTimestampMs(input.nowMs, "nowMs");
    if (expiresAtMs <= nowMs) {
      throw new OfflineQueueError("INVALID_INPUT", "expiresAtMs must be in the future when granted");
    }

    return this.#withImmediateTx(() => {
      const existing = this.#db
        .prepare("SELECT * FROM stock_allocations WHERE allocation_id = ?")
        .get(allocationId);
      if (existing) {
        if (
          existing.tenant_id !== this.#identity.tenantId ||
          existing.store_id !== this.#identity.storeId ||
          existing.terminal_id !== this.#identity.terminalId ||
          existing.product_id !== productId ||
          existing.lease_version !== leaseVersion ||
          existing.allocated_qty !== allocatedQty ||
          existing.expires_at_ms !== expiresAtMs
        ) {
          throw new OfflineQueueError(
            "IDEMPOTENCY_CONFLICT",
            "allocationId already exists with different attributes",
          );
        }
        return {
          allocationId,
          productId,
          allocatedQty: existing.allocated_qty,
          remainingQty: existing.remaining_qty,
          expiresAtMs: existing.expires_at_ms,
          isGlobalAuthority: false,
          inserted: false,
        };
      }

      this.#db
        .prepare(
          `INSERT INTO stock_allocations
           (allocation_id, tenant_id, store_id, terminal_id, product_id, lease_version, allocated_qty, remaining_qty, expires_at_ms, authority_scope, created_at_ms)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'PREALLOCATED_TERMINAL_BUDGET', ?)`,
        )
        .run(
          allocationId,
          this.#identity.tenantId,
          this.#identity.storeId,
          this.#identity.terminalId,
          productId,
          leaseVersion,
          allocatedQty,
          allocatedQty,
          expiresAtMs,
          nowMs,
        );

      return {
        allocationId,
        productId,
        allocatedQty,
        remainingQty: allocatedQty,
        expiresAtMs,
        isGlobalAuthority: false,
        inserted: true,
      };
    });
  }

  /**
   * Import an authenticated online batch response, atomically. This local method
   * does NOT verify server transport authenticity or enroll a device.
   * Each imported allocation is bound to exactly one server quote/request ID.
   */
  importQuoteBatch(batch, nowMsInput=undefined) {
    assertPlainObject(batch,"quote batch");
    assertAllowedKeys(batch,new Set(["batchId","quotes"]),"quote batch");
    const batchId=parseUuid(batch.batchId,"batchId"),nowMs=parseTimestampMs(nowMsInput);
    if(!Array.isArray(batch.quotes)||batch.quotes.length<2||batch.quotes.length>10)throw new OfflineQueueError("INVALID_INPUT","2–10 quotes required");
    const requests=new Set(),allocationIds=new Set();let count=0;
    const quotes=batch.quotes.map(q=>{
      assertPlainObject(q,"quote");
      assertAllowedKeys(q,new Set(["requestId","tenantId","storeId","terminalId","shiftId","cashierId","issuedAtMs","expiresAtMs","ttlSeconds","totalMinor","allocations"]),"quote");
      const identity=validateIdentityInput(q);validateOptionalIdentityMatch(identity,this.#identity);
      const requestId=parseUuid(q.requestId),shiftId=parseUuid(q.shiftId),cashierId=parseUuid(q.cashierId);
      if(requestId===batchId||requests.has(requestId))throw new OfflineQueueError("INVALID_INPUT","duplicate request");
      requests.add(requestId);
      const issuedAtMs=parsePositiveInt64(q.issuedAtMs),expiresAtMs=parsePositiveInt64(q.expiresAtMs),totalMinor=parseNonNegativeInt64(q.totalMinor);
      if(expiresAtMs<=issuedAtMs||!Number.isInteger(q.ttlSeconds)||q.ttlSeconds<30||q.ttlSeconds>1800)throw new OfflineQueueError("INVALID_INPUT","invalid quote interval");
      if(!Array.isArray(q.allocations)||q.allocations.length<1||q.allocations.length>50)throw new OfflineQueueError("INVALID_INPUT","invalid allocations");
      const products=new Set();let computed=0n;
      const allocations=q.allocations.map(a=>{
        assertPlainObject(a,"allocation");assertAllowedKeys(a,new Set(["allocationId","productId","quantity","priceVersion","priceMinor","baseUnit"]),"allocation");
        const allocationId=parseUuid(a.allocationId),productId=parseUuid(a.productId);
        if(allocationIds.has(allocationId)||products.has(productId))throw new OfflineQueueError("INVALID_INPUT","duplicate allocation or product");
        allocationIds.add(allocationId);products.add(productId);count++;
        const quantity=parsePositiveInt64(a.quantity),priceVersion=parsePositiveInt64(a.priceVersion),priceMinor=parseNonNegativeInt64(a.priceMinor);
        computed=assertInt64(computed+computeLineTotalMinor(a.baseUnit,priceMinor,quantity));
        return {allocationId,productId,quantity:quantity.toString(),priceVersion:priceVersion.toString(),priceMinor:priceMinor.toString(),baseUnit:a.baseUnit};
      });
      if(computed!==totalMinor)throw new OfflineQueueError("INVALID_INPUT","quote total mismatch");
      return {requestId,...identity,shiftId,cashierId,issuedAtMs:issuedAtMs.toString(),expiresAtMs:expiresAtMs.toString(),ttlSeconds:q.ttlSeconds,totalMinor:totalMinor.toString(),allocations};
    });
    if(count>100||quotes.some(q=>q.shiftId!==quotes[0].shiftId||q.cashierId!==quotes[0].cashierId))throw new OfflineQueueError("INVALID_INPUT","invalid batch scope");
    const payload=JSON.stringify({batchId,quotes});
    return this.#withImmediateTx(()=>{
      const old=this.#db.prepare("SELECT payload FROM imported_quote_batches WHERE batch_id=?").get(batchId);
      if(old){if(old.payload!==payload)throw new OfflineQueueError("IDEMPOTENCY_CONFLICT","batch changed");return {batchId,quoteIds:quotes.map(q=>q.requestId),replayed:true};}
      this.#db.prepare("INSERT INTO imported_quote_batches VALUES (?,?)").run(batchId,payload);
      for(const q of quotes){
        const issued=BigInt(q.issuedAtMs),expiry=BigInt(q.expiresAtMs);
        if(issued>nowMs||expiry<=nowMs)throw new OfflineQueueError("ALLOCATION_EXPIRED","quote no longer valid");
        if(this.#loadIntentByRequestId(q.requestId)||this.#db.prepare("SELECT 1 FROM imported_quotes WHERE request_id=?").get(q.requestId))throw new OfflineQueueError("IDEMPOTENCY_CONFLICT","request already known");
        const lines=q.allocations.map(a=>({productId:a.productId,quantity:a.quantity,priceVersion:a.priceVersion})).sort((a,b)=>a.productId.localeCompare(b.productId));
        this.#db.prepare("INSERT INTO imported_quotes VALUES (?,?,?,?,?,?,?)").run(q.requestId,batchId,q.shiftId,q.cashierId,BigInt(q.totalMinor),expiry,JSON.stringify(lines));
        for(const a of q.allocations){
          const v=BigInt(a.priceVersion),price=BigInt(a.priceMinor);
          const cached=this.#db.prepare("SELECT * FROM catalog_prices WHERE product_id=? AND price_version=?").get(a.productId,v);
          if(cached){
            if(cached.base_unit!==a.baseUnit||cached.price_minor!==price||cached.effective_at_ms>nowMs||(cached.expires_at_ms!==null&&cached.expires_at_ms<=nowMs))throw new OfflineQueueError("PRICE_VERSION_CONFLICT","cached quote price differs");
          }else this.upsertCatalogPrice({productId:a.productId,priceVersion:v,baseUnit:a.baseUnit,priceMinor:price,effectiveAtMs:issued,nowMs});
          if(this.#db.prepare("SELECT 1 FROM stock_allocations WHERE allocation_id=?").get(a.allocationId))throw new OfflineQueueError("IDEMPOTENCY_CONFLICT","allocation already known");
          this.grantStockAllocation({allocationId:a.allocationId,productId:a.productId,allocatedQty:BigInt(a.quantity),expiresAtMs:expiry,nowMs});
          this.#db.prepare("INSERT INTO imported_quote_allocations VALUES (?,?)").run(a.allocationId,q.requestId);
        }
      }
      return {batchId,quoteIds:quotes.map(q=>q.requestId),replayed:false};
    });
  }

  // Atomically import the authenticated server response. Device enrollment and
  // authentic transport remain the responsibility of the caller.
  importBudgetGrant(grant,nowMsInput=undefined) {
    assertPlainObject(grant,"budget grant");
    assertAllowedKeys(grant,new Set(["budgetId","tenantId","storeId","terminalId","shiftId","cashierId","issuedAtMs","expiresAtMs","ttlSeconds","allocations","lines"]),"budget grant");
    const identity=validateIdentityInput(grant);validateOptionalIdentityMatch(identity,this.#identity);
    const budgetId=parseUuid(grant.budgetId),shiftId=parseUuid(grant.shiftId),cashierId=parseUuid(grant.cashierId),nowMs=parseTimestampMs(nowMsInput);
    const issued=parsePositiveInt64(grant.issuedAtMs),expiry=parsePositiveInt64(grant.expiresAtMs);
    if(expiry<=issued||!Number.isInteger(grant.ttlSeconds)||grant.ttlSeconds<30||grant.ttlSeconds>1800||!Array.isArray(grant.allocations)||grant.allocations.length<1||grant.allocations.length>50||!Array.isArray(grant.lines)||grant.lines.length!==grant.allocations.length)throw new OfflineQueueError("INVALID_INPUT","invalid budget grant");
    const products=new Set(),ids=new Set();
    const allocations=grant.allocations.map(a=>{
      assertPlainObject(a,"allocation");assertAllowedKeys(a,new Set(["allocationId","productId","quantity","priceVersion","priceMinor","baseUnit"]),"allocation");
      const allocationId=parseUuid(a.allocationId),productId=parseUuid(a.productId),quantity=parsePositiveInt64(a.quantity),priceVersion=parsePositiveInt64(a.priceVersion),priceMinor=parseNonNegativeInt64(a.priceMinor);
      if(ids.has(allocationId)||products.has(productId))throw new OfflineQueueError("INVALID_INPUT","duplicate budget product or allocation");
      ids.add(allocationId);products.add(productId);computeLineTotalMinor(a.baseUnit,priceMinor,quantity);
      return {allocationId,productId,quantity:quantity.toString(),priceVersion:priceVersion.toString(),priceMinor:priceMinor.toString(),baseUnit:a.baseUnit};
    }).sort((a,b)=>a.productId.localeCompare(b.productId));
    const lines=grant.lines.map(x=>{
      assertPlainObject(x,"budget line");assertAllowedKeys(x,new Set(["product_id","quantity","price_version"]),"budget line");
      return {productId:parseUuid(x.product_id),quantity:parsePositiveInt64(x.quantity).toString(),priceVersion:parsePositiveInt64(x.price_version).toString()};
    }).sort((a,b)=>a.productId.localeCompare(b.productId));
    if(JSON.stringify(lines)!==JSON.stringify(allocations.map(({productId,quantity,priceVersion})=>({productId,quantity,priceVersion}))))throw new OfflineQueueError("INVALID_INPUT","budget allocation mismatch");
    const payload=JSON.stringify({budgetId,...identity,shiftId,cashierId,issuedAtMs:issued.toString(),expiresAtMs:expiry.toString(),ttlSeconds:grant.ttlSeconds,allocations,lines});
    return this.#withImmediateTx(()=>{
      const old=this.#db.prepare("SELECT payload FROM imported_budgets WHERE budget_id=?").get(budgetId);
      if(old){if(old.payload!==payload)throw new OfflineQueueError("IDEMPOTENCY_CONFLICT","budget changed");return {budgetId,replayed:true};}
      if(issued>nowMs||expiry<=nowMs)throw new OfflineQueueError("ALLOCATION_EXPIRED","budget no longer valid");
      this.#db.prepare("INSERT INTO imported_budgets VALUES (?,?,?,?,?)").run(budgetId,shiftId,cashierId,expiry,payload);
      for(const a of allocations){
        const v=BigInt(a.priceVersion),price=BigInt(a.priceMinor);
        const cached=this.#db.prepare("SELECT * FROM catalog_prices WHERE product_id=? AND price_version=?").get(a.productId,v);
        if(cached){
          if(cached.base_unit!==a.baseUnit||cached.price_minor!==price||cached.effective_at_ms>nowMs||(cached.expires_at_ms!==null&&cached.expires_at_ms<=nowMs))throw new OfflineQueueError("PRICE_VERSION_CONFLICT","cached budget price differs");
        }else this.upsertCatalogPrice({productId:a.productId,priceVersion:v,baseUnit:a.baseUnit,priceMinor:price,effectiveAtMs:issued,nowMs});
        if(this.#db.prepare("SELECT 1 FROM stock_allocations WHERE allocation_id=?").get(a.allocationId))throw new OfflineQueueError("IDEMPOTENCY_CONFLICT","allocation already known");
        this.grantStockAllocation({allocationId:a.allocationId,productId:a.productId,allocatedQty:BigInt(a.quantity),expiresAtMs:expiry,nowMs});
        this.#db.prepare("INSERT INTO imported_budget_allocations VALUES (?,?,?)").run(a.allocationId,budgetId,v);
      }
      return {budgetId,replayed:false};
    });
  }

  /**
   * Inspect local preallocated stock budget for a product.
   * Explicitly reports `isGlobalAuthority: false`.
   */
  getProductBudget(productIdInput, nowMsInput = undefined) {
    this.#ensureOpen();
    const productId = parseUuid(productIdInput, "productId");
    const nowMs = parseTimestampMs(nowMsInput, "nowMs");
    const rows = this.#db
      .prepare(
        `SELECT allocation_id, lease_version, allocated_qty, remaining_qty, expires_at_ms
         FROM stock_allocations
         WHERE tenant_id = ? AND store_id = ? AND terminal_id = ? AND product_id = ?
         ORDER BY expires_at_ms ASC, allocation_id ASC`,
      )
      .all(this.#identity.tenantId, this.#identity.storeId, this.#identity.terminalId, productId);

    let activeRemainingQty = 0n;
    let expiredRemainingQty = 0n;
    let totalAllocatedQty = 0n;
    const activeAllocations = [];
    for (const row of rows) {
      totalAllocatedQty = assertInt64(totalAllocatedQty + row.allocated_qty);
      if (row.expires_at_ms > nowMs) {
        activeRemainingQty = assertInt64(activeRemainingQty + row.remaining_qty);
        activeAllocations.push({
          allocationId: row.allocation_id,
          leaseVersion: row.lease_version,
          allocatedQty: row.allocated_qty,
          remainingQty: row.remaining_qty,
          expiresAtMs: row.expires_at_ms,
        });
      } else {
        expiredRemainingQty = assertInt64(expiredRemainingQty + row.remaining_qty);
      }
    }

    return {
      ...this.#identity,
      productId,
      isGlobalAuthority: false,
      activeRemainingQty,
      expiredRemainingQty,
      totalAllocatedQty,
      activeAllocations,
    };
  }

  /**
   * Enqueue a durable cash-only offline checkout intent with atomic preallocated
   * stock consumption and idempotent exact request replay.
   */
  enqueueCashCheckout(input) {
    assertPlainObject(input, "checkout intent");

    for (const key of ELECTRONIC_PAYMENT_KEYS) {
      if (input[key] !== undefined) {
        throw new OfflineQueueError(
          "OFFLINE_ELECTRONIC_PAYMENT_REJECTED",
          `Offline electronic or mixed payment field '${key}' is forbidden; offline terminal is cash-only`,
        );
      }
    }
    if (input.tenderMethod !== undefined && input.tenderMethod !== "CASH") {
      throw new OfflineQueueError(
        "OFFLINE_ELECTRONIC_PAYMENT_REJECTED",
        `Offline tenderMethod '${String(input.tenderMethod)}' is forbidden; only CASH is allowed`,
      );
    }
    if (input.paymentMethod !== undefined && input.paymentMethod !== "CASH") {
      throw new OfflineQueueError(
        "OFFLINE_ELECTRONIC_PAYMENT_REJECTED",
        `Offline paymentMethod '${String(input.paymentMethod)}' is forbidden; only CASH is allowed`,
      );
    }

    assertAllowedKeys(
      input,
      new Set([
        "tenantId",
        "storeId",
        "terminalId",
        "shiftId",
        "cashierId",
        "requestId",
        "budgetId",
        "tenderMethod",
        "paymentMethod",
        "receivedMinor",
        "lines",
        "nowMs",
      ]),
      "checkout intent",
    );

    validateOptionalIdentityMatch(input, this.#identity);
    const shiftId = parseUuid(input.shiftId, "shiftId");
    const cashierId = parseUuid(input.cashierId, "cashierId");
    const requestId = parseUuid(input.requestId, "requestId");
    const budgetId=input.budgetId===undefined?null:parseUuid(input.budgetId,"budgetId");
    const receivedMinor = parseNonNegativeInt64(input.receivedMinor, "receivedMinor");
    const nowMs = parseTimestampMs(input.nowMs, "nowMs");

    if (!Array.isArray(input.lines) || input.lines.length < 1 || input.lines.length > MAX_LINES_PER_CHECKOUT) {
      throw new OfflineQueueError(
        "INVALID_INPUT",
        `lines must contain between 1 and ${MAX_LINES_PER_CHECKOUT} entries`,
      );
    }

    const seenProducts = new Set();
    const normalizedLines = input.lines.map((rawLine, idx) => {
      assertPlainObject(rawLine, `lines[${idx}]`);
      assertAllowedKeys(rawLine, new Set(["productId", "quantity", "priceVersion"]), `lines[${idx}]`);
      const productId = parseUuid(rawLine.productId, `lines[${idx}].productId`);
      if (seenProducts.has(productId)) {
        throw new OfflineQueueError("DUPLICATE_CHECKOUT_PRODUCT", `Duplicate productId ${productId}`);
      }
      seenProducts.add(productId);
      const quantity = parsePositiveInt64(rawLine.quantity, `lines[${idx}].quantity`);
      const priceVersion = parsePositiveInt64(rawLine.priceVersion, `lines[${idx}].priceVersion`);
      return { productId, quantity, priceVersion };
    });

    const canonicalPayload = JSON.stringify({
      tenantId: this.#identity.tenantId,
      storeId: this.#identity.storeId,
      terminalId: this.#identity.terminalId,
      shiftId,
      cashierId,
      requestId,
      ...(budgetId?{budgetId}:{}),
      tenderMethod: "CASH",
      receivedMinor: receivedMinor.toString(),
      lines: normalizedLines.map((l) => ({
        productId: l.productId,
        quantity: l.quantity.toString(),
        priceVersion: l.priceVersion.toString(),
      })),
    });
    const payloadHash = sha256Hex(canonicalPayload);

    return this.#withImmediateTx(() => {
      // Idempotency check always runs first so exact replays succeed even after
      // subsequent price bumps, stock exhaustion, allocation expiry, or shift close.
      const existing = this.#loadIntentByRequestId(requestId);
      if (existing) {
        if (existing.payloadHash !== payloadHash || existing.canonicalPayload !== canonicalPayload) {
          throw new OfflineQueueError(
            "IDEMPOTENCY_CONFLICT",
            `Request ${requestId} already exists with a different payload`,
          );
        }
        return { ...existing, replayed: true };
      }

      const boundQuote=this.#db.prepare("SELECT * FROM imported_quotes WHERE request_id=?").get(requestId);
      if(budgetId){
        const grant=this.#db.prepare("SELECT * FROM imported_budgets WHERE budget_id=?").get(budgetId);
        if(!grant||grant.shift_id!==shiftId||grant.cashier_id!==cashierId||boundQuote)throw new OfflineQueueError("INVALID_INPUT","budget identity mismatch");
        if(grant.expires_at_ms<=nowMs)throw new OfflineQueueError("ALLOCATION_EXPIRED","budget expired");
      }
      if(boundQuote){
        const lines=normalizedLines.map(a=>({productId:a.productId,quantity:a.quantity.toString(),priceVersion:a.priceVersion.toString()})).sort((a,b)=>a.productId.localeCompare(b.productId));
        if(boundQuote.shift_id!==shiftId||boundQuote.cashier_id!==cashierId||boundQuote.lines!==JSON.stringify(lines))throw new OfflineQueueError("IDEMPOTENCY_CONFLICT","checkout differs from imported quote");
        if(boundQuote.expires_at_ms<=nowMs)throw new OfflineQueueError("ALLOCATION_EXPIRED","quote expired");
      }

      const closedShift = this.#db
        .prepare("SELECT shift_id FROM shift_closures WHERE shift_id = ?")
        .get(shiftId);
      if (closedShift) {
        throw new OfflineQueueError("SHIFT_CLOSED", `Shift ${shiftId} is already closed locally`);
      }

      const unresolvedRow = this.#db
        .prepare(
          `SELECT COUNT(*) AS cnt FROM checkout_intents
           WHERE status IN ('pending', 'uncertain') OR (status = 'conflict' AND reconciled_at_ms IS NULL)`,
        )
        .get();
      if (Number(unresolvedRow.cnt) >= this.#maxUnresolvedIntents) {
        throw new OfflineQueueError(
          "QUEUE_CAPACITY_EXCEEDED",
          `Unresolved queue capacity (${this.#maxUnresolvedIntents}) reached`,
        );
      }

      // Lock/process products in deterministic order for pricing and budget consumption.
      const orderedLines = normalizedLines
        .map((line, originalIndex) => ({ ...line, originalIndex }))
        .sort((a, b) => (a.productId < b.productId ? -1 : a.productId > b.productId ? 1 : 0));

      let totalMinor = 0n;
      const resolvedByIndex = new Array(normalizedLines.length);
      const allocationUpdates = [];

      for (const line of orderedLines) {
        const latestPrice = this.#db
          .prepare(
            "SELECT MAX(price_version) AS max_version FROM catalog_prices WHERE product_id = ?",
          )
          .get(line.productId);
        if (!latestPrice || latestPrice.max_version === null) {
          throw new OfflineQueueError(
            "PRICE_UNAVAILABLE",
            `No cached price available for product ${line.productId}`,
          );
        }

        const priceRow = this.#db
          .prepare(
            `SELECT base_unit, price_minor, effective_at_ms, expires_at_ms
             FROM catalog_prices WHERE product_id = ? AND price_version = ?`,
          )
          .get(line.productId, line.priceVersion);

        if (!priceRow) {
          if (line.priceVersion < latestPrice.max_version) {
            throw new OfflineQueueError(
              "STALE_PRICE",
              `Requested price version ${line.priceVersion} is stale for product ${line.productId}`,
            );
          }
          throw new OfflineQueueError(
            "PRICE_UNAVAILABLE",
            `Price version ${line.priceVersion} unavailable for product ${line.productId}`,
          );
        }
        if (line.priceVersion < latestPrice.max_version) {
          throw new OfflineQueueError(
            "STALE_PRICE",
            `Requested price version ${line.priceVersion} is superseded by ${latestPrice.max_version}`,
          );
        }
        if (priceRow.effective_at_ms > nowMs) {
          throw new OfflineQueueError(
            "PRICE_UNAVAILABLE",
            `Price version ${line.priceVersion} is not yet effective`,
          );
        }
        if (priceRow.expires_at_ms !== null && priceRow.expires_at_ms <= nowMs) {
          throw new OfflineQueueError(
            "PRICE_UNAVAILABLE",
            `Price version ${line.priceVersion} has expired`,
          );
        }

        const lineTotalMinor = computeLineTotalMinor(
          priceRow.base_unit,
          priceRow.price_minor,
          line.quantity,
        );
        totalMinor = assertInt64(totalMinor + lineTotalMinor);
        resolvedByIndex[line.originalIndex] = {
          lineIndex: BigInt(line.originalIndex),
          productId: line.productId,
          priceVersion: line.priceVersion,
          baseUnit: priceRow.base_unit,
          unitPriceMinor: priceRow.price_minor,
          quantity: line.quantity,
          lineTotalMinor,
        };

        // Check preallocated stock budget for this terminal & product.
        const allocations = this.#db
          .prepare(
            `SELECT a.allocation_id, a.remaining_qty, a.expires_at_ms
             FROM stock_allocations a LEFT JOIN imported_quote_allocations b ON b.allocation_id=a.allocation_id LEFT JOIN imported_budget_allocations g ON g.allocation_id=a.allocation_id
             WHERE a.tenant_id = ? AND a.store_id = ? AND a.terminal_id = ? AND a.product_id = ?
             AND ((? IS NULL AND b.request_id IS NULL) OR b.request_id=?)
             AND ((? IS NULL AND g.budget_id IS NULL) OR (g.budget_id=? AND g.price_version=?))
             ORDER BY a.expires_at_ms ASC, a.allocation_id ASC`,
          )
          .all(
            this.#identity.tenantId,
            this.#identity.storeId,
            this.#identity.terminalId,
            line.productId,
            boundQuote?requestId:null,
            requestId,
            budgetId,budgetId,line.priceVersion,
          );

        let activeAvailable = 0n;
        let expiredAvailable = 0n;
        const activeRows = [];
        for (const alloc of allocations) {
          if (alloc.expires_at_ms > nowMs) {
            if (alloc.remaining_qty > 0n) {
              activeAvailable = assertInt64(activeAvailable + alloc.remaining_qty);
              activeRows.push(alloc);
            }
          } else if (alloc.remaining_qty > 0n) {
            expiredAvailable = assertInt64(expiredAvailable + alloc.remaining_qty);
          }
        }

        if (activeAvailable < line.quantity) {
          if (activeAvailable === 0n && expiredAvailable > 0n) {
            throw new OfflineQueueError(
              "ALLOCATION_EXPIRED",
              `Preallocated stock budget expired for product ${line.productId}`,
              { productId: line.productId, requested: line.quantity.toString() },
            );
          }
          throw new OfflineQueueError(
            "STOCK_BUDGET_EXHAUSTED",
            `Insufficient active preallocated stock budget for product ${line.productId}`,
            {
              productId: line.productId,
              requested: line.quantity.toString(),
              activeAvailable: activeAvailable.toString(),
              expiredAvailable: expiredAvailable.toString(),
            },
          );
        }

        let needed = line.quantity;
        for (const alloc of activeRows) {
          if (needed === 0n) break;
          const take = alloc.remaining_qty < needed ? alloc.remaining_qty : needed;
          allocationUpdates.push({
            allocationId: alloc.allocation_id,
            productId: line.productId,
            newRemaining: alloc.remaining_qty - take,
            consumedQty: take,
          });
          needed -= take;
        }
      }

      if(boundQuote&&boundQuote.total_minor!==totalMinor)throw new OfflineQueueError("PRICE_VERSION_CONFLICT","quote total differs");
      if (receivedMinor < totalMinor) {
        throw new OfflineQueueError(
          "INSUFFICIENT_CASH",
          `Cash received (${receivedMinor}) is less than total (${totalMinor})`,
        );
      }
      const changeMinor = receivedMinor - totalMinor;
      const intentId = randomUUID();

      this.#db
        .prepare(
          `INSERT INTO checkout_intents (
            intent_id, request_id, tenant_id, store_id, terminal_id, shift_id, cashier_id,
            tender_method, canonical_payload, payload_hash, total_minor, received_minor, change_minor,
            status, quarantined, attempt_count, created_at_ms, updated_at_ms
          ) VALUES (?, ?, ?, ?, ?, ?, ?, 'CASH', ?, ?, ?, ?, ?, 'pending', 0, 0, ?, ?)`,
        )
        .run(
          intentId,
          requestId,
          this.#identity.tenantId,
          this.#identity.storeId,
          this.#identity.terminalId,
          shiftId,
          cashierId,
          canonicalPayload,
          payloadHash,
          totalMinor,
          receivedMinor,
          changeMinor,
          nowMs,
          nowMs,
        );

      const insertLineStmt = this.#db.prepare(
        `INSERT INTO checkout_intent_lines
         (intent_id, line_index, product_id, price_version, base_unit, unit_price_minor, quantity, line_total_minor)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
      );
      for (const resolved of resolvedByIndex) {
        insertLineStmt.run(
          intentId,
          resolved.lineIndex,
          resolved.productId,
          resolved.priceVersion,
          resolved.baseUnit,
          resolved.unitPriceMinor,
          resolved.quantity,
          resolved.lineTotalMinor,
        );
      }

      const updateAllocStmt = this.#db.prepare(
        "UPDATE stock_allocations SET remaining_qty = ? WHERE allocation_id = ?",
      );
      const insertConsumptionStmt = this.#db.prepare(
        `INSERT INTO intent_allocation_consumptions (intent_id, allocation_id, product_id, consumed_qty, released_qty)
         VALUES (?, ?, ?, ?, 0)`,
      );
      for (const upd of allocationUpdates) {
        updateAllocStmt.run(upd.newRemaining, upd.allocationId);
        insertConsumptionStmt.run(intentId, upd.allocationId, upd.productId, upd.consumedQty);
      }

      this.#recordEvent(
        intentId,
        requestId,
        null,
        INTENT_STATUS.PENDING,
        "INTENT_ENQUEUED",
        { totalMinor: totalMinor.toString(), receivedMinor: receivedMinor.toString() },
        nowMs,
      );

      const created = this.#loadIntentByRequestId(requestId);
      return { ...created, replayed: false };
    });
  }

  /**
   * Mark a pending intent as `uncertain` (or record a replay attempt on an already
   * `uncertain` intent), returning the exact immutable payload with the SAME `requestId`
   * and without consuming additional stock budget.
   */
  prepareReplay(requestIdInput, options = {}) {
    const requestId = parseUuid(requestIdInput, "requestId");
    assertPlainObject(options, "prepareReplay options");
    assertAllowedKeys(options, new Set(["reason", "nowMs"]), "prepareReplay options");
    const reason =
      options.reason === undefined
        ? "dispatch_in_flight"
        : parseBoundedText(options.reason, MAX_REASON_LENGTH, "reason");
    const nowMs = parseTimestampMs(options.nowMs, "nowMs");

    return this.#withImmediateTx(() => {
      const existing = this.#loadIntentByRequestId(requestId);
      if (!existing) {
        throw new OfflineQueueError("INTENT_NOT_FOUND", `Intent ${requestId} not found`);
      }
      if (existing.status === INTENT_STATUS.ACKNOWLEDGED) {
        throw new OfflineQueueError(
          "INVALID_STATE_TRANSITION",
          `Intent ${requestId} is already acknowledged`,
        );
      }
      if (existing.status === INTENT_STATUS.CONFLICT || existing.quarantined) {
        throw new OfflineQueueError(
          "INTENT_QUARANTINED",
          `Intent ${requestId} is quarantined in conflict and requires authoritative reconciliation`,
        );
      }

      const nextUpdated = nowMs >= existing.updatedAtMs ? nowMs : existing.updatedAtMs;
      const nextAttempt = existing.attemptCount + 1n;
      this.#db
        .prepare(
          `UPDATE checkout_intents
           SET status = 'uncertain', attempt_count = ?, last_error_reason = ?, updated_at_ms = ?
           WHERE request_id = ?`,
        )
        .run(nextAttempt, reason, nextUpdated, requestId);

      this.#recordEvent(
        existing.intentId,
        requestId,
        existing.status,
        INTENT_STATUS.UNCERTAIN,
        existing.status === INTENT_STATUS.UNCERTAIN ? "UNCERTAIN_REPLAY_PREPARED" : "DISPATCH_UNCERTAIN",
        { attemptCount: nextAttempt.toString(), reason },
        nextUpdated,
      );

      return this.#loadIntentByRequestId(requestId);
    });
  }


  /**
   * Atomically select a due intent and persist its dispatch before any network I/O.
   * Existing attempt_count and updated_at_ms are the durable retry clock, including
   * journals created before this method existed. No claims expire by deleting data.
   */
  claimDueReplay({shiftId,nowMs,baseDelayMs,maxDelayMs}={}) {
    const now=parseTimestampMs(nowMs);
    const base=parsePositiveInt64(baseDelayMs,"baseDelayMs");
    const cap=parsePositiveInt64(maxDelayMs,"maxDelayMs");
    if(base<1000n||cap<base||cap>300000n)throw new OfflineQueueError("INVALID_RETRY_POLICY");
    const scope=shiftId===undefined?null:parseUuid(shiftId,"shiftId");
    return this.#withImmediateTx(()=>{
      // Saturate before shifting: integer arithmetic, no unbounded exponent.
      const row=this.#db.prepare(`SELECT request_id FROM checkout_intents
        WHERE status IN ('pending','uncertain') AND quarantined=0
        AND (? IS NULL OR shift_id=?)
        AND updated_at_ms <= ? - CASE WHEN status='pending' THEN 0
          ELSE min(?,? * (1 << min(max(attempt_count-1,0),18))) END
        ORDER BY updated_at_ms ASC,seq ASC LIMIT 1`).get(scope,scope,now,cap,base);
      return row?this.prepareReplay(row.request_id,{reason:"automatic_retry_dispatch",nowMs:now}):null;
    });
  }

  /** Record a bounded uncertainty reason without modifying immutable intent or stock.
   * A stale transport result from an earlier attempt cannot overwrite a newer one.
   */
  recordRetryUncertainty(requestIdInput,{attemptCount,reason,nowMs}={}) {
    const requestId=parseUuid(requestIdInput,"requestId");
    const attempt=parsePositiveInt64(attemptCount,"attemptCount");
    const why=parseBoundedText(reason,MAX_CODE_LENGTH,"reason");
    if(!/^[A-Za-z0-9_.:-]{1,100}$/.test(why))throw new OfflineQueueError("INVALID_INPUT");
    const now=parseTimestampMs(nowMs);
    return this.#withImmediateTx(()=>{
      const existing=this.#loadIntentByRequestId(requestId);
      if(!existing)throw new OfflineQueueError("INTENT_NOT_FOUND");
      if(existing.status!==INTENT_STATUS.UNCERTAIN||existing.attemptCount!==attempt)return false;
      const updated=now>=existing.updatedAtMs?now:existing.updatedAtMs;
      this.#db.prepare("UPDATE checkout_intents SET last_error_reason=?,updated_at_ms=? WHERE request_id=?").run(why,updated,requestId);
      this.#recordEvent(existing.intentId,requestId,existing.status,existing.status,"RETRY_UNCERTAIN",{attemptCount:attempt.toString(),reason:why},updated);
      return true;
    });
  }

  /**
   * Explicitly mark an intent as `uncertain` (e.g., transport timeout or interrupted sync)
   * without losing its immutable `requestId` or releasing stock budget.
   */
  markUncertain(requestIdInput, options = {}) {
    return this.prepareReplay(requestIdInput, {
      reason: options.reason ?? "uncertain_sync_outcome",
      nowMs: options.nowMs,
    });
  }

  /**
   * Mark a `pending` or `uncertain` intent as `acknowledged` after authoritative
   * server confirmation.
   */
  acknowledgeIntent(requestIdInput, options) {
    const requestId = parseUuid(requestIdInput, "requestId");
    assertPlainObject(options, "acknowledge options");
    assertAllowedKeys(options, new Set(["serverSaleId", "nowMs"]), "acknowledge options");
    const serverSaleId = parseUuid(options.serverSaleId, "serverSaleId");
    const nowMs = parseTimestampMs(options.nowMs, "nowMs");

    return this.#withImmediateTx(() => {
      const existing = this.#loadIntentByRequestId(requestId);
      if (!existing) {
        throw new OfflineQueueError("INTENT_NOT_FOUND", `Intent ${requestId} not found`);
      }
      if (existing.status === INTENT_STATUS.ACKNOWLEDGED) {
        if (existing.serverSaleId !== serverSaleId) {
          throw new OfflineQueueError(
            "IDEMPOTENCY_CONFLICT",
            `Intent ${requestId} already acknowledged with different serverSaleId`,
          );
        }
        return existing;
      }
      if (existing.status === INTENT_STATUS.CONFLICT || existing.quarantined) {
        throw new OfflineQueueError(
          "INTENT_QUARANTINED",
          `Intent ${requestId} is quarantined in conflict; use reconcileConflict instead`,
        );
      }

      const nextUpdated = nowMs >= existing.updatedAtMs ? nowMs : existing.updatedAtMs;
      this.#db
        .prepare(
          `UPDATE checkout_intents
           SET status = 'acknowledged', server_sale_id = ?, last_error_code = NULL, last_error_reason = NULL, updated_at_ms = ?
           WHERE request_id = ?`,
        )
        .run(serverSaleId, nextUpdated, requestId);

      this.#recordEvent(
        existing.intentId,
        requestId,
        existing.status,
        INTENT_STATUS.ACKNOWLEDGED,
        "INTENT_ACKNOWLEDGED",
        { serverSaleId },
        nextUpdated,
      );

      return this.#loadIntentByRequestId(requestId);
    });
  }

  /**
   * Quarantine an intent into `conflict` status upon authoritative rejection.
   * Local stock budget is NOT released automatically.
   */
  quarantineConflict(requestIdInput, options) {
    const requestId = parseUuid(requestIdInput, "requestId");
    assertPlainObject(options, "quarantineConflict options");
    assertAllowedKeys(options, new Set(["errorCode", "reason", "nowMs"]), "quarantineConflict options");
    const errorCode = parseBoundedText(options.errorCode, MAX_CODE_LENGTH, "errorCode");
    const reason = parseBoundedText(options.reason, MAX_REASON_LENGTH, "reason");
    const nowMs = parseTimestampMs(options.nowMs, "nowMs");

    return this.#withImmediateTx(() => {
      const existing = this.#loadIntentByRequestId(requestId);
      if (!existing) {
        throw new OfflineQueueError("INTENT_NOT_FOUND", `Intent ${requestId} not found`);
      }
      if (existing.status === INTENT_STATUS.ACKNOWLEDGED || existing.reconciled) {
        throw new OfflineQueueError(
          "INVALID_STATE_TRANSITION",
          `Cannot quarantine already-resolved intent ${requestId}`,
        );
      }
      if (existing.status === INTENT_STATUS.CONFLICT) {
        if (existing.lastErrorCode === errorCode && existing.lastErrorReason === reason) {
          return existing;
        }
        throw new OfflineQueueError(
          "INVALID_STATE_TRANSITION",
          `Intent ${requestId} is already in conflict`,
        );
      }

      const nextUpdated = nowMs >= existing.updatedAtMs ? nowMs : existing.updatedAtMs;
      this.#db
        .prepare(
          `UPDATE checkout_intents
           SET status = 'conflict', quarantined = 1, last_error_code = ?, last_error_reason = ?, updated_at_ms = ?
           WHERE request_id = ?`,
        )
        .run(errorCode, reason, nextUpdated, requestId);

      this.#recordEvent(
        existing.intentId,
        requestId,
        existing.status,
        INTENT_STATUS.CONFLICT,
        "INTENT_QUARANTINED_CONFLICT",
        { errorCode, reason, localBudgetReleased: false },
        nextUpdated,
      );

      return this.#loadIntentByRequestId(requestId);
    });
  }

  /**
   * Perform authoritative reconciliation of a quarantined `conflict` intent.
   * Only explicit `authority: "SERVER_RECONCILIATION"` may resolve a conflict and
   * optionally release local stock budget back to its original allocations.
   */
  reconcileConflict(requestIdInput, options) {
    const requestId = parseUuid(requestIdInput, "requestId");
    assertPlainObject(options, "reconcileConflict options");
    assertAllowedKeys(
      options,
      new Set(["reconciliationId", "actorId", "authority", "decision", "serverSaleId", "nowMs"]),
      "reconcileConflict options",
    );
    const reconciliationId = parseUuid(options.reconciliationId, "reconciliationId");
    const actorId = parseUuid(options.actorId, "actorId");
    if (options.authority !== "SERVER_RECONCILIATION") {
      throw new OfflineQueueError(
        "AUTHORITATIVE_RECONCILIATION_REQUIRED",
        "Conflict reconciliation requires authority === 'SERVER_RECONCILIATION'",
      );
    }
    const decision = options.decision;
    if (!Object.values(RECONCILIATION_DECISION).includes(decision)) {
      throw new OfflineQueueError("INVALID_INPUT", "Invalid reconciliation decision");
    }
    let serverSaleId = null;
    if (decision === RECONCILIATION_DECISION.ACCEPT_ON_SERVER) {
      serverSaleId = parseUuid(options.serverSaleId, "serverSaleId");
    } else if (options.serverSaleId !== undefined && options.serverSaleId !== null) {
      throw new OfflineQueueError("INVALID_INPUT", "serverSaleId is only valid for ACCEPT_ON_SERVER");
    }
    const nowMs = parseTimestampMs(options.nowMs, "nowMs");

    return this.#withImmediateTx(() => {
      const existing = this.#loadIntentByRequestId(requestId);
      if (!existing) {
        throw new OfflineQueueError("INTENT_NOT_FOUND", `Intent ${requestId} not found`);
      }

      if (existing.reconciled) {
        if (
          existing.reconciliationId === reconciliationId &&
          existing.reconciliationDecision === decision &&
          existing.serverSaleId === serverSaleId
        ) {
          return existing;
        }
        throw new OfflineQueueError(
          "IDEMPOTENCY_CONFLICT",
          `Conflict ${requestId} already reconciled with different parameters`,
        );
      }

      if (existing.status !== INTENT_STATUS.CONFLICT || !existing.quarantined) {
        throw new OfflineQueueError(
          "INVALID_STATE_TRANSITION",
          `Intent ${requestId} is not a quarantined conflict`,
        );
      }

      const nextUpdated = nowMs >= existing.updatedAtMs ? nowMs : existing.updatedAtMs;
      const targetStatus =
        decision === RECONCILIATION_DECISION.ACCEPT_ON_SERVER
          ? INTENT_STATUS.ACKNOWLEDGED
          : INTENT_STATUS.CONFLICT;

      let releasedTotal = 0n;
      if (decision === RECONCILIATION_DECISION.VOID_AND_RELEASE_BUDGET) {
        const restoreAllocStmt = this.#db.prepare(
          "UPDATE stock_allocations SET remaining_qty = remaining_qty + ? WHERE allocation_id = ?",
        );
        const markReleasedStmt = this.#db.prepare(
          "UPDATE intent_allocation_consumptions SET released_qty = consumed_qty WHERE intent_id = ? AND allocation_id = ?",
        );
        for (const alloc of existing.allocations) {
          const toRelease = alloc.consumedQty - alloc.releasedQty;
          if (toRelease > 0n) {
            restoreAllocStmt.run(toRelease, alloc.allocationId);
            markReleasedStmt.run(existing.intentId, alloc.allocationId);
            releasedTotal = assertInt64(releasedTotal + toRelease);
          }
        }
      }

      this.#db
        .prepare(
          `UPDATE checkout_intents
           SET status = ?, quarantined = 0, server_sale_id = ?, reconciliation_id = ?,
               reconciliation_decision = ?, reconciled_at_ms = ?, updated_at_ms = ?
           WHERE request_id = ?`,
        )
        .run(
          targetStatus,
          serverSaleId,
          reconciliationId,
          decision,
          nextUpdated,
          nextUpdated,
          requestId,
        );

      this.#recordEvent(
        existing.intentId,
        requestId,
        INTENT_STATUS.CONFLICT,
        targetStatus,
        "CONFLICT_RECONCILED",
        {
          reconciliationId,
          actorId,
          decision,
          serverSaleId,
          releasedTotal: releasedTotal.toString(),
        },
        nextUpdated,
      );

      return this.#loadIntentByRequestId(requestId);
    });
  }

  /**
   * Close a terminal shift locally. Rejects closing if ANY unresolved offline intents
   * (`pending`, `uncertain`, or unreconciled `conflict`/`quarantined`) exist for the shift
   * (or across the terminal when `scope === 'TERMINAL'`).
   */
  closeShift(input) {
    assertPlainObject(input, "closeShift input");
    assertAllowedKeys(
      input,
      new Set(["shiftId", "closeRequestId", "scope", "nowMs"]),
      "closeShift input",
    );
    const shiftId = parseUuid(input.shiftId, "shiftId");
    const closeRequestId = parseUuid(input.closeRequestId, "closeRequestId");
    const scope = input.scope ?? "SHIFT";
    if (scope !== "SHIFT" && scope !== "TERMINAL") {
      throw new OfflineQueueError("INVALID_INPUT", "scope must be SHIFT or TERMINAL");
    }
    const nowMs = parseTimestampMs(input.nowMs, "nowMs");

    return this.#withImmediateTx(() => {
      const existingClose = this.#db
        .prepare("SELECT * FROM shift_closures WHERE shift_id = ?")
        .get(shiftId);
      if (existingClose) {
        if (existingClose.close_request_id === closeRequestId) {
          return {
            shiftId,
            closeRequestId,
            closedAtMs: existingClose.closed_at_ms,
            replayed: true,
          };
        }
        throw new OfflineQueueError("SHIFT_ALREADY_CLOSED", `Shift ${shiftId} is already closed`);
      }

      const unresolved =
        scope === "TERMINAL"
          ? this.#db
              .prepare(
                `SELECT status, COUNT(*) AS cnt FROM checkout_intents
                 WHERE status IN ('pending', 'uncertain') OR (status = 'conflict' AND reconciled_at_ms IS NULL)
                 GROUP BY status`,
              )
              .all()
          : this.#db
              .prepare(
                `SELECT status, COUNT(*) AS cnt FROM checkout_intents
                 WHERE shift_id = ? AND (status IN ('pending', 'uncertain') OR (status = 'conflict' AND reconciled_at_ms IS NULL))
                 GROUP BY status`,
              )
              .all(shiftId);

      if (unresolved.length > 0) {
        const counts = { pending: 0n, uncertain: 0n, conflict: 0n };
        for (const row of unresolved) {
          counts[row.status] = row.cnt;
        }
        throw new OfflineQueueError(
          "UNRESOLVED_OFFLINE_INTENTS",
          `Cannot close shift ${shiftId} while unresolved offline intents exist`,
          {
            shiftId,
            pending: counts.pending.toString(),
            uncertain: counts.uncertain.toString(),
            conflict: counts.conflict.toString(),
          },
        );
      }

      this.#db
        .prepare(
          `INSERT INTO shift_closures (shift_id, close_request_id, tenant_id, store_id, terminal_id, closed_at_ms)
           VALUES (?, ?, ?, ?, ?, ?)`,
        )
        .run(
          shiftId,
          closeRequestId,
          this.#identity.tenantId,
          this.#identity.storeId,
          this.#identity.terminalId,
          nowMs,
        );

      return {
        shiftId,
        closeRequestId,
        closedAtMs: nowMs,
        replayed: false,
      };
    });
  }

  getIntent(requestIdInput) {
    this.#ensureOpen();
    const requestId = parseUuid(requestIdInput, "requestId");
    return this.#loadIntentByRequestId(requestId);
  }

  getIntentEvents(requestIdInput) {
    this.#ensureOpen();
    const requestId = parseUuid(requestIdInput, "requestId");
    const rows = this.#db
      .prepare(
        `SELECT event_id, intent_id, request_id, from_status, to_status, event_type, detail_json, created_at_ms
         FROM intent_events WHERE request_id = ? ORDER BY event_id ASC`,
      )
      .all(requestId);
    return rows.map((r) => ({
      eventId: r.event_id,
      intentId: r.intent_id,
      requestId: r.request_id,
      fromStatus: r.from_status,
      toStatus: r.to_status,
      eventType: r.event_type,
      detail: JSON.parse(r.detail_json),
      createdAtMs: r.created_at_ms,
    }));
  }

  listIntents(filter = {}) {
    this.#ensureOpen();
    assertPlainObject(filter, "listIntents filter");
    assertAllowedKeys(filter, new Set(["status", "shiftId", "limit"]), "listIntents filter");
    const conditions = [];
    const params = [];

    if (filter.status !== undefined) {
      if (filter.status === "quarantined") {
        conditions.push("status = 'conflict' AND quarantined = 1");
      } else if (Object.values(INTENT_STATUS).includes(filter.status)) {
        conditions.push("status = ?");
        params.push(filter.status);
      } else {
        throw new OfflineQueueError("INVALID_INPUT", "Invalid status filter");
      }
    }
    if (filter.shiftId !== undefined) {
      conditions.push("shift_id = ?");
      params.push(parseUuid(filter.shiftId, "shiftId"));
    }
    const limit =
      filter.limit === undefined ? 100 : Number(parsePositiveInt64(filter.limit, "limit"));
    if (limit > 100) {
      throw new OfflineQueueError("INVALID_INPUT", "limit cannot exceed 100");
    }

    const whereClause = conditions.length > 0 ? `WHERE ${conditions.join(" AND ")}` : "";
    const rows = this.#db
      .prepare(`SELECT request_id FROM checkout_intents ${whereClause} ORDER BY seq ASC LIMIT ?`)
      .all(...params, limit);

    return rows.map((r) => this.#loadIntentByRequestId(r.request_id));
  }

  listUnresolved(shiftIdInput = undefined) {
    this.#ensureOpen();
    const params = [];
    let shiftClause = "";
    if (shiftIdInput !== undefined) {
      shiftClause = "AND shift_id = ?";
      params.push(parseUuid(shiftIdInput, "shiftId"));
    }
    const rows = this.#db
      .prepare(
        `SELECT request_id FROM checkout_intents
         WHERE (status IN ('pending', 'uncertain') OR (status = 'conflict' AND reconciled_at_ms IS NULL))
         ${shiftClause}
         ORDER BY seq ASC`,
      )
      .all(...params);
    return rows.map((r) => this.#loadIntentByRequestId(r.request_id));
  }
}
