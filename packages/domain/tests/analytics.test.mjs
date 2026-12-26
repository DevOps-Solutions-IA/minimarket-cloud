import test from "node:test";
import assert from "node:assert/strict";
import {MAX_I64} from "../src/exact.ts";
import {
  summarizeSales,
  rankQuantityByUnit,
  buildSalesRankings,
  computeReplenishment,
  reconcileAlerts,
} from "../src/analytics.ts";

const expectDomainError = (fn, code) => assert.throws(fn, {name: "DomainError", code});

test("summarizeSales aggregates EACH and GRAM exactly with deterministic margin bps", () => {
  const summary = summarizeSales(
    [
      {productId: "sku-milk", unit: "EACH", quantity: 3n, revenueMinor: 15000n, costMinor: 10000n},
      {productId: "sku-milk", unit: "EACH", quantity: 2n, revenueMinor: 10000n, costMinor: 6667n},
      {productId: "sku-tomato", unit: "GRAM", quantity: 1250n, revenueMinor: 6250n, costMinor: 4000n},
      {productId: "sku-promo-free", unit: "EACH", quantity: 1n, revenueMinor: 0n, costMinor: 500n},
    ],
    7n,
  );

  assert.equal(summary.windowDays, 7n);
  assert.equal(summary.totalRevenueMinor, 31250n);
  assert.equal(summary.totalCostMinor, 21167n);
  assert.equal(summary.totalGrossMarginMinor, 10083n);
  assert.deepEqual(summary.missingCostProductIds, []);

  assert.deepEqual(summary.products, [
    {
      productId: "sku-milk",
      unit: "EACH",
      soldQuantity: 5n,
      revenueMinor: 25000n,
      costMinor: 16667n,
      grossMarginMinor: 8333n,
      marginBps: 3333n,
      costStatus: "KNOWN",
    },
    {
      productId: "sku-promo-free",
      unit: "EACH",
      soldQuantity: 1n,
      revenueMinor: 0n,
      costMinor: 500n,
      grossMarginMinor: -500n,
      marginBps: null,
      costStatus: "KNOWN",
    },
    {
      productId: "sku-tomato",
      unit: "GRAM",
      soldQuantity: 1250n,
      revenueMinor: 6250n,
      costMinor: 4000n,
      grossMarginMinor: 2250n,
      marginBps: 3600n,
      costStatus: "KNOWN",
    },
  ]);
});

test("summarizeSales never invents missing cost or margin", () => {
  const summary = summarizeSales(
    [
      {productId: "sku-a", unit: "EACH", quantity: 2n, revenueMinor: 4000n, costMinor: 2500n},
      {productId: "sku-b", unit: "GRAM", quantity: 500n, revenueMinor: 3000n, costMinor: 1000n},
      {productId: "sku-b", unit: "GRAM", quantity: 500n, revenueMinor: 3000n},
    ],
    14n,
  );

  assert.equal(summary.totalRevenueMinor, 10000n);
  assert.equal(summary.totalCostMinor, null);
  assert.equal(summary.totalGrossMarginMinor, null);
  assert.deepEqual(summary.missingCostProductIds, ["sku-b"]);

  const skuB = summary.products.find((p) => p.productId === "sku-b");
  assert.deepEqual(skuB, {
    productId: "sku-b",
    unit: "GRAM",
    soldQuantity: 1000n,
    revenueMinor: 6000n,
    costMinor: null,
    grossMarginMinor: null,
    marginBps: null,
    costStatus: "MISSING",
  });
});

test("summarizeSales includes zero-sale catalog products and validates catalog units", () => {
  const catalog = [
    {productId: "sku-a", unit: "EACH", availableQuantity: 10n, minStock: 2n},
    {productId: "sku-idle", unit: "GRAM", availableQuantity: 5000n, minStock: 1000n},
  ];
  const summary = summarizeSales(
    [{productId: "sku-a", unit: "EACH", quantity: 4n, revenueMinor: 8000n, costMinor: 5000n}],
    30n,
    catalog,
  );

  assert.equal(summary.products.length, 2);
  assert.deepEqual(summary.products[1], {
    productId: "sku-idle",
    unit: "GRAM",
    soldQuantity: 0n,
    revenueMinor: 0n,
    costMinor: 0n,
    grossMarginMinor: 0n,
    marginBps: null,
    costStatus: "KNOWN",
  });

  expectDomainError(
    () => summarizeSales([{productId: "sku-unknown", unit: "EACH", quantity: 1n, revenueMinor: 100n}], 7n, catalog),
    "UNKNOWN_PRODUCT_ID",
  );
  expectDomainError(
    () => summarizeSales([{productId: "sku-a", unit: "GRAM", quantity: 1n, revenueMinor: 100n}], 7n, catalog),
    "UNIT_MISMATCH",
  );
});

test("rankings separate EACH and GRAM quantities, rank value independently, and handle ties deterministically", () => {
  const summary = summarizeSales(
    [
      {productId: "each-b", unit: "EACH", quantity: 10n, revenueMinor: 2000n, costMinor: 1000n},
      {productId: "each-a", unit: "EACH", quantity: 10n, revenueMinor: 5000n, costMinor: 2000n},
      {productId: "each-c", unit: "EACH", quantity: 5n, revenueMinor: 5000n},
      {productId: "gram-heavy", unit: "GRAM", quantity: 3000n, revenueMinor: 4500n, costMinor: 3000n},
      {productId: "gram-light", unit: "GRAM", quantity: 1500n, revenueMinor: 6000n, costMinor: 2500n},
    ],
    7n,
  );

  const rankings = buildSalesRankings(summary.products);

  assert.deepEqual(rankings.quantityByEach, [
    {rank: 1, tied: true, productId: "each-a", unit: "EACH", value: 10n},
    {rank: 1, tied: true, productId: "each-b", unit: "EACH", value: 10n},
    {rank: 3, tied: false, productId: "each-c", unit: "EACH", value: 5n},
  ]);

  assert.deepEqual(rankings.quantityByGram, [
    {rank: 1, tied: false, productId: "gram-heavy", unit: "GRAM", value: 3000n},
    {rank: 2, tied: false, productId: "gram-light", unit: "GRAM", value: 1500n},
  ]);

  assert.deepEqual(rankings.byRevenue, [
    {rank: 1, tied: false, productId: "gram-light", unit: "GRAM", value: 6000n},
    {rank: 2, tied: true, productId: "each-a", unit: "EACH", value: 5000n},
    {rank: 2, tied: true, productId: "each-c", unit: "EACH", value: 5000n},
    {rank: 4, tied: false, productId: "gram-heavy", unit: "GRAM", value: 4500n},
    {rank: 5, tied: false, productId: "each-b", unit: "EACH", value: 2000n},
  ]);

  assert.deepEqual(rankings.byMargin, [
    {rank: 1, tied: false, productId: "gram-light", unit: "GRAM", value: 3500n},
    {rank: 2, tied: false, productId: "each-a", unit: "EACH", value: 3000n},
    {rank: 3, tied: false, productId: "gram-heavy", unit: "GRAM", value: 1500n},
    {rank: 4, tied: false, productId: "each-b", unit: "EACH", value: 1000n},
  ]);
  assert.deepEqual(rankings.unrankedMissingMarginIds, ["each-c"]);

  assert.equal(rankQuantityByUnit(summary.products, "EACH", 2).length, 2);
  expectDomainError(() => rankQuantityByUnit(summary.products, "EACH", 0), "INVALID_LIMIT");
});

test("computeReplenishment computes days of stock, lead-time demand, and caps accurately", () => {
  const suggestion = computeReplenishment({
    product: {
      productId: "sku-rice",
      unit: "GRAM",
      availableQuantity: 5000n,
      minStock: 4000n,
      leadTimeDays: 5n,
    },
    soldQuantity: 14000n,
    windowDays: 7n,
    safetyDays: 2n,
  });

  // 14000g / 7d = 2000g/day; 5000g available => 3 days (2.5 rounded away from zero)
  assert.equal(suggestion.demandStatus, "OBSERVED");
  assert.equal(suggestion.daysOfStock, 3n);
  assert.equal(suggestion.projectedLeadTimeDemand, 10000n);
  assert.equal(suggestion.targetStockQuantity, 14000n);
  assert.equal(suggestion.suggestedOrderQuantity, 9000n);
  assert.equal(suggestion.cappedByMaxStock, false);
  assert.equal(suggestion.cappedByShelfLife, false);
});

test("computeReplenishment respects maxStock and shelfLifeDays caps", () => {
  const maxCapped = computeReplenishment({
    product: {
      productId: "sku-soda",
      unit: "EACH",
      availableQuantity: 5n,
      minStock: 4n,
      maxStock: 20n,
      leadTimeDays: 10n,
    },
    soldQuantity: 30n,
    windowDays: 10n,
  });
  assert.equal(maxCapped.targetStockQuantity, 20n);
  assert.equal(maxCapped.suggestedOrderQuantity, 15n);
  assert.equal(maxCapped.cappedByMaxStock, true);
  assert.equal(maxCapped.cappedByShelfLife, false);

  const shelfCapped = computeReplenishment({
    product: {
      productId: "sku-berry",
      unit: "GRAM",
      availableQuantity: 1000n,
      minStock: 500n,
      leadTimeDays: 5n,
      shelfLifeDays: 3n,
    },
    soldQuantity: 7000n,
    windowDays: 7n,
    safetyDays: 2n,
  });
  // 1000g/day; cover 7d => 7000g target (6000g order), but shelfLife 3d => max 3000g total => 2000g order
  assert.equal(shelfCapped.suggestedOrderQuantity, 2000n);
  assert.equal(shelfCapped.cappedByShelfLife, true);
});

test("computeReplenishment handles NO_DEMAND and MISSING_DEMAND without inventing demand", () => {
  const noDemand = computeReplenishment({
    product: {
      productId: "sku-slow",
      unit: "EACH",
      availableQuantity: 2n,
      minStock: 5n,
      leadTimeDays: 3n,
    },
    soldQuantity: 0n,
    windowDays: 14n,
  });
  assert.equal(noDemand.demandStatus, "NO_DEMAND");
  assert.equal(noDemand.daysOfStock, null);
  assert.equal(noDemand.suggestedOrderQuantity, 3n);

  const missingDemand = computeReplenishment({
    product: {
      productId: "sku-new",
      unit: "EACH",
      availableQuantity: 2n,
      minStock: 5n,
      leadTimeDays: 3n,
    },
    soldQuantity: null,
    windowDays: 14n,
  });
  assert.equal(missingDemand.demandStatus, "MISSING_DEMAND");
  assert.equal(missingDemand.daysOfStock, null);
  assert.equal(missingDemand.projectedLeadTimeDemand, null);
  assert.equal(missingDemand.targetStockQuantity, null);
  assert.equal(missingDemand.suggestedOrderQuantity, null);
});

test("reconcileAlerts deduplicates persisting alerts and emits exact state transitions", () => {
  const day1 = reconcileAlerts(
    [
      {productId: "sku-a", unit: "EACH", availableQuantity: 3n, minStock: 5n, maxStock: 20n, nearestExpiryDays: 2n},
      {productId: "sku-b", unit: "GRAM", availableQuantity: 5000n, minStock: 500n, maxStock: 3000n},
    ],
    [],
    {expiryThresholdDays: 3n},
  );

  assert.deepEqual(day1.transitions, [
    {productId: "sku-a", alertType: "LOW_STOCK", action: "OPENED", unit: "EACH", observedValue: 3n, thresholdValue: 5n},
    {productId: "sku-a", alertType: "EXPIRING_SOON", action: "OPENED", unit: "EACH", observedValue: 2n, thresholdValue: 3n},
    {productId: "sku-b", alertType: "EXCESS_STOCK", action: "OPENED", unit: "GRAM", observedValue: 5000n, thresholdValue: 3000n},
  ]);

  // Day 2: sku-a drops to 0 (LOW_STOCK resolves, OUT_OF_STOCK opens, EXPIRING_SOON persists deduplicated);
  // sku-b returns within maxStock (EXCESS_STOCK resolves).
  const day2 = reconcileAlerts(
    [
      {productId: "sku-a", unit: "EACH", availableQuantity: 0n, minStock: 5n, maxStock: 20n, nearestExpiryDays: 1n},
      {productId: "sku-b", unit: "GRAM", availableQuantity: 2000n, minStock: 500n, maxStock: 3000n},
    ],
    day1.activeAlerts,
    {expiryThresholdDays: 3n},
  );

  assert.deepEqual(day2.activeAlerts, [
    {productId: "sku-a", alertType: "OUT_OF_STOCK", unit: "EACH", observedValue: 0n, thresholdValue: 0n},
    {productId: "sku-a", alertType: "EXPIRING_SOON", unit: "EACH", observedValue: 1n, thresholdValue: 3n},
  ]);
  assert.deepEqual(day2.transitions, [
    {productId: "sku-a", alertType: "OUT_OF_STOCK", action: "OPENED", unit: "EACH", observedValue: 0n, thresholdValue: 0n},
    {productId: "sku-a", alertType: "LOW_STOCK", action: "RESOLVED", unit: "EACH", observedValue: 3n, thresholdValue: 5n},
    {productId: "sku-b", alertType: "EXCESS_STOCK", action: "RESOLVED", unit: "GRAM", observedValue: 5000n, thresholdValue: 3000n},
  ]);
});

test("validation rejects invalid inputs, duplicates, unit mismatches, and int64 overflows", () => {
  expectDomainError(
    () => summarizeSales([], 0n),
    "NON_POSITIVE_VALUE",
  );
  expectDomainError(
    () => summarizeSales([{productId: " sku-a", unit: "EACH", quantity: 1n, revenueMinor: 10n}], 7n),
    "INVALID_PRODUCT_ID",
  );
  expectDomainError(
    () => summarizeSales([{productId: "sku-a", unit: "KG", quantity: 1n, revenueMinor: 10n}], 7n),
    "INVALID_UNIT",
  );
  expectDomainError(
    () =>
      summarizeSales(
        [
          {productId: "sku-a", unit: "EACH", quantity: 1n, revenueMinor: 10n},
          {productId: "sku-a", unit: "GRAM", quantity: 1n, revenueMinor: 10n},
        ],
        7n,
      ),
    "UNIT_MISMATCH",
  );
  expectDomainError(
    () =>
      summarizeSales(
        [
          {productId: "sku-a", unit: "EACH", quantity: MAX_I64, revenueMinor: 10n},
          {productId: "sku-a", unit: "EACH", quantity: 1n, revenueMinor: 10n},
        ],
        7n,
      ),
    "INTEGER_OVERFLOW",
  );
  expectDomainError(
    () =>
      reconcileAlerts(
        [
          {productId: "sku-dup", unit: "EACH", availableQuantity: 1n, minStock: 1n},
          {productId: "sku-dup", unit: "EACH", availableQuantity: 2n, minStock: 1n},
        ],
        [],
      ),
    "DUPLICATE_PRODUCT_ID",
  );
  expectDomainError(
    () =>
      reconcileAlerts(
        [{productId: "sku-a", unit: "EACH", availableQuantity: 5n, minStock: 10n, maxStock: 4n}],
        [],
      ),
    "INVALID_STOCK_THRESHOLDS",
  );
  expectDomainError(
    () =>
      reconcileAlerts(
        [{productId: "sku-a", unit: "EACH", availableQuantity: 0n, minStock: 1n}],
        [
          {productId: "sku-a", alertType: "OUT_OF_STOCK", unit: "EACH", observedValue: 0n, thresholdValue: 0n},
          {productId: "sku-a", alertType: "OUT_OF_STOCK", unit: "EACH", observedValue: 0n, thresholdValue: 0n},
        ],
      ),
    "DUPLICATE_ALERT",
  );
  expectDomainError(
    () =>
      reconcileAlerts(
        [{productId: "sku-a", unit: "EACH", availableQuantity: 0n, minStock: 1n}],
        [{productId: "sku-a", alertType: "BOGUS", unit: "EACH", observedValue: 0n, thresholdValue: 0n}],
      ),
    "INVALID_ALERT_TYPE",
  );

  // Intermediate multiplication near MAX_I64 does not overflow before division
  const boundary = computeReplenishment({
    product: {
      productId: "sku-big",
      unit: "EACH",
      availableQuantity: MAX_I64,
      minStock: 1n,
      leadTimeDays: 1n,
    },
    soldQuantity: 1000n,
    windowDays: 1000n,
  });
  assert.equal(boundary.daysOfStock, MAX_I64);
});
