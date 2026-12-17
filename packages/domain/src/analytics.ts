import {type BaseUnit} from "./commerce.ts";
import {DomainError, int64, nonnegative, positive, roundRatio} from "./exact.ts";

export type CostStatus = "KNOWN" | "MISSING";
export type DemandStatus = "OBSERVED" | "NO_DEMAND" | "MISSING_DEMAND";
export type AlertType = "OUT_OF_STOCK" | "LOW_STOCK" | "EXCESS_STOCK" | "EXPIRING_SOON";
export type AlertTransitionAction = "OPENED" | "RESOLVED";

export interface ProductAnalyticsInput {
  readonly productId: string;
  readonly unit: BaseUnit;
  readonly availableQuantity: bigint;
  readonly minStock: bigint;
  readonly maxStock?: bigint;
  readonly leadTimeDays?: bigint;
  readonly shelfLifeDays?: bigint;
  readonly nearestExpiryDays?: bigint;
}

export interface SaleAnalyticsLine {
  readonly productId: string;
  readonly unit: BaseUnit;
  readonly quantity: bigint;
  readonly revenueMinor: bigint;
  readonly costMinor?: bigint;
}

export interface ProductSalesSummary {
  readonly productId: string;
  readonly unit: BaseUnit;
  readonly soldQuantity: bigint;
  readonly revenueMinor: bigint;
  readonly costMinor: bigint | null;
  readonly grossMarginMinor: bigint | null;
  readonly marginBps: bigint | null;
  readonly costStatus: CostStatus;
}

export interface PortfolioSalesSummary {
  readonly windowDays: bigint;
  readonly products: readonly ProductSalesSummary[];
  readonly totalRevenueMinor: bigint;
  readonly totalCostMinor: bigint | null;
  readonly totalGrossMarginMinor: bigint | null;
  readonly missingCostProductIds: readonly string[];
}

export interface RankedProduct {
  readonly rank: number;
  readonly tied: boolean;
  readonly productId: string;
  readonly unit: BaseUnit;
  readonly value: bigint;
}

export interface SalesRankings {
  readonly quantityByEach: readonly RankedProduct[];
  readonly quantityByGram: readonly RankedProduct[];
  readonly byRevenue: readonly RankedProduct[];
  readonly byMargin: readonly RankedProduct[];
  readonly unrankedMissingMarginIds: readonly string[];
}

export interface ReplenishmentInput {
  readonly product: ProductAnalyticsInput;
  readonly soldQuantity: bigint | null;
  readonly windowDays: bigint;
  readonly safetyDays?: bigint;
}

export interface ReplenishmentSuggestion {
  readonly productId: string;
  readonly unit: BaseUnit;
  readonly windowDays: bigint;
  readonly demandStatus: DemandStatus;
  readonly availableQuantity: bigint;
  readonly daysOfStock: bigint | null;
  readonly projectedLeadTimeDemand: bigint | null;
  readonly targetStockQuantity: bigint | null;
  readonly suggestedOrderQuantity: bigint | null;
  readonly cappedByMaxStock: boolean;
  readonly cappedByShelfLife: boolean;
}

export interface ActiveAlert {
  readonly productId: string;
  readonly alertType: AlertType;
  readonly unit: BaseUnit;
  readonly observedValue: bigint;
  readonly thresholdValue: bigint;
}

export interface AlertTransition {
  readonly productId: string;
  readonly alertType: AlertType;
  readonly action: AlertTransitionAction;
  readonly unit: BaseUnit;
  readonly observedValue: bigint;
  readonly thresholdValue: bigint;
}

export interface AlertEvaluationOptions {
  readonly expiryThresholdDays?: bigint;
}

export interface AlertReconciliation {
  readonly activeAlerts: readonly ActiveAlert[];
  readonly transitions: readonly AlertTransition[];
}

function validateId(value: unknown, errorCode: string): string {
  if (typeof value !== "string" || value.length === 0 || value.trim().length === 0 || value !== value.trim()) {
    throw new DomainError(errorCode);
  }
  return value;
}

function validateUnit(unit: unknown): BaseUnit {
  if (unit !== "EACH" && unit !== "GRAM") {
    throw new DomainError("INVALID_UNIT");
  }
  return unit;
}

function compareIds(a: string, b: string): number {
  return a < b ? -1 : a > b ? 1 : 0;
}

function validateProductInput(product: ProductAnalyticsInput): ProductAnalyticsInput {
  const productId = validateId(product.productId, "INVALID_PRODUCT_ID");
  const unit = validateUnit(product.unit);
  nonnegative(product.availableQuantity);
  nonnegative(product.minStock);

  if (product.maxStock !== undefined) {
    nonnegative(product.maxStock);
    if (product.maxStock < product.minStock) {
      throw new DomainError("INVALID_STOCK_THRESHOLDS");
    }
  }
  if (product.leadTimeDays !== undefined) {
    nonnegative(product.leadTimeDays);
  }
  if (product.shelfLifeDays !== undefined) {
    positive(product.shelfLifeDays);
  }
  if (product.nearestExpiryDays !== undefined) {
    nonnegative(product.nearestExpiryDays);
  }

  return {
    ...product,
    productId,
    unit,
  };
}

function indexProducts(products: readonly ProductAnalyticsInput[]): Map<string, ProductAnalyticsInput> {
  const byId = new Map<string, ProductAnalyticsInput>();
  for (const raw of products) {
    const product = validateProductInput(raw);
    if (byId.has(product.productId)) {
      throw new DomainError("DUPLICATE_PRODUCT_ID");
    }
    byId.set(product.productId, product);
  }
  return byId;
}

/** Aggregate sales lines per product without inventing missing costs or margins. */
export function summarizeSales(
  lines: readonly SaleAnalyticsLine[],
  windowDays: bigint,
  catalogProducts?: readonly ProductAnalyticsInput[],
): PortfolioSalesSummary {
  positive(windowDays);
  const catalog = catalogProducts !== undefined ? indexProducts(catalogProducts) : null;

  interface Accumulator {
    unit: BaseUnit;
    soldQuantity: bigint;
    revenueMinor: bigint;
    costMinor: bigint;
    hasMissingCost: boolean;
  }

  const byProduct = new Map<string, Accumulator>();

  for (const line of lines) {
    const productId = validateId(line.productId, "INVALID_PRODUCT_ID");
    const unit = validateUnit(line.unit);
    positive(line.quantity);
    nonnegative(line.revenueMinor);
    if (line.costMinor !== undefined) {
      nonnegative(line.costMinor);
    }

    if (catalog !== null) {
      const spec = catalog.get(productId);
      if (spec === undefined) {
        throw new DomainError("UNKNOWN_PRODUCT_ID");
      }
      if (spec.unit !== unit) {
        throw new DomainError("UNIT_MISMATCH");
      }
    }

    const existing = byProduct.get(productId);
    if (existing === undefined) {
      byProduct.set(productId, {
        unit,
        soldQuantity: line.quantity,
        revenueMinor: line.revenueMinor,
        costMinor: line.costMinor ?? 0n,
        hasMissingCost: line.costMinor === undefined,
      });
    } else {
      if (existing.unit !== unit) {
        throw new DomainError("UNIT_MISMATCH");
      }
      existing.soldQuantity = int64(existing.soldQuantity + line.quantity);
      existing.revenueMinor = int64(existing.revenueMinor + line.revenueMinor);
      if (line.costMinor === undefined) {
        existing.hasMissingCost = true;
      } else if (!existing.hasMissingCost) {
        existing.costMinor = int64(existing.costMinor + line.costMinor);
      }
    }
  }

  if (catalog !== null) {
    for (const [productId, spec] of catalog.entries()) {
      if (!byProduct.has(productId)) {
        byProduct.set(productId, {
          unit: spec.unit,
          soldQuantity: 0n,
          revenueMinor: 0n,
          costMinor: 0n,
          hasMissingCost: false,
        });
      }
    }
  }

  const products: ProductSalesSummary[] = [];
  const missingCostProductIds: string[] = [];
  let totalRevenueMinor = 0n;
  let totalCostMinor: bigint | null = 0n;

  const sortedIds = [...byProduct.keys()].sort(compareIds);
  for (const productId of sortedIds) {
    const acc = byProduct.get(productId)!;
    totalRevenueMinor = int64(totalRevenueMinor + acc.revenueMinor);

    if (acc.hasMissingCost) {
      missingCostProductIds.push(productId);
      totalCostMinor = null;
      products.push({
        productId,
        unit: acc.unit,
        soldQuantity: acc.soldQuantity,
        revenueMinor: acc.revenueMinor,
        costMinor: null,
        grossMarginMinor: null,
        marginBps: null,
        costStatus: "MISSING",
      });
    } else {
      const grossMarginMinor = int64(acc.revenueMinor - acc.costMinor);
      const marginBps = acc.revenueMinor > 0n
        ? roundRatio(grossMarginMinor * 10000n, acc.revenueMinor)
        : null;
      if (totalCostMinor !== null) {
        totalCostMinor = int64(totalCostMinor + acc.costMinor);
      }
      products.push({
        productId,
        unit: acc.unit,
        soldQuantity: acc.soldQuantity,
        revenueMinor: acc.revenueMinor,
        costMinor: acc.costMinor,
        grossMarginMinor,
        marginBps,
        costStatus: "KNOWN",
      });
    }
  }

  const totalGrossMarginMinor = totalCostMinor !== null
    ? int64(totalRevenueMinor - totalCostMinor)
    : null;

  return {
    windowDays,
    products,
    totalRevenueMinor,
    totalCostMinor,
    totalGrossMarginMinor,
    missingCostProductIds,
  };
}

function validateSummaries(summaries: readonly ProductSalesSummary[]): void {
  const seen = new Set<string>();
  for (const item of summaries) {
    const productId = validateId(item.productId, "INVALID_PRODUCT_ID");
    validateUnit(item.unit);
    nonnegative(item.soldQuantity);
    nonnegative(item.revenueMinor);
    if (seen.has(productId)) {
      throw new DomainError("DUPLICATE_PRODUCT_ID");
    }
    seen.add(productId);
  }
}

function rankEntries(
  entries: ReadonlyArray<{readonly productId: string; readonly unit: BaseUnit; readonly value: bigint}>,
  limit?: number,
): RankedProduct[] {
  if (limit !== undefined && (!Number.isInteger(limit) || limit <= 0)) {
    throw new DomainError("INVALID_LIMIT");
  }

  const sorted = [...entries].sort((a, b) => {
    if (a.value !== b.value) {
      return a.value > b.value ? -1 : 1;
    }
    return compareIds(a.productId, b.productId);
  });

  const valueCounts = new Map<bigint, number>();
  for (const entry of sorted) {
    valueCounts.set(entry.value, (valueCounts.get(entry.value) ?? 0) + 1);
  }

  const ranked: RankedProduct[] = [];
  for (let i = 0; i < sorted.length; i++) {
    const current = sorted[i]!;
    const prev = i > 0 ? sorted[i - 1]! : undefined;
    const rank = prev !== undefined && prev.value === current.value ? ranked[i - 1]!.rank : i + 1;
    ranked.push({
      rank,
      tied: (valueCounts.get(current.value) ?? 0) > 1,
      productId: current.productId,
      unit: current.unit,
      value: current.value,
    });
  }

  return limit !== undefined ? ranked.slice(0, limit) : ranked;
}

/** Rank products by sold quantity within a single unit dimension (never mixing EACH and GRAM). */
export function rankQuantityByUnit(
  summaries: readonly ProductSalesSummary[],
  unit: BaseUnit,
  limit?: number,
): readonly RankedProduct[] {
  validateUnit(unit);
  validateSummaries(summaries);
  const filtered = summaries
    .filter((item) => item.unit === unit)
    .map((item) => ({productId: item.productId, unit: item.unit, value: item.soldQuantity}));
  return rankEntries(filtered, limit);
}

/** Produce independent quantity rankings per unit (EACH/GRAM) and value rankings (revenue/margin). */
export function buildSalesRankings(
  summaries: readonly ProductSalesSummary[],
  limit?: number,
): SalesRankings {
  validateSummaries(summaries);

  const quantityByEach = rankEntries(
    summaries
      .filter((item) => item.unit === "EACH")
      .map((item) => ({productId: item.productId, unit: item.unit, value: item.soldQuantity})),
    limit,
  );
  const quantityByGram = rankEntries(
    summaries
      .filter((item) => item.unit === "GRAM")
      .map((item) => ({productId: item.productId, unit: item.unit, value: item.soldQuantity})),
    limit,
  );
  const byRevenue = rankEntries(
    summaries.map((item) => ({productId: item.productId, unit: item.unit, value: item.revenueMinor})),
    limit,
  );

  const marginEntries: Array<{productId: string; unit: BaseUnit; value: bigint}> = [];
  const unrankedMissingMarginIds: string[] = [];
  for (const item of summaries) {
    if (item.grossMarginMinor === null) {
      unrankedMissingMarginIds.push(item.productId);
    } else {
      marginEntries.push({productId: item.productId, unit: item.unit, value: item.grossMarginMinor});
    }
  }
  unrankedMissingMarginIds.sort(compareIds);

  return {
    quantityByEach,
    quantityByGram,
    byRevenue,
    byMargin: rankEntries(marginEntries, limit),
    unrankedMissingMarginIds,
  };
}

/** Compute exact days of stock and replenishment suggestion using an explicit demand window and lead time. */
export function computeReplenishment(input: ReplenishmentInput): ReplenishmentSuggestion {
  const product = validateProductInput(input.product);
  positive(input.windowDays);
  const safetyDays = input.safetyDays !== undefined ? nonnegative(input.safetyDays) : 0n;

  if (input.soldQuantity === null) {
    return {
      productId: product.productId,
      unit: product.unit,
      windowDays: input.windowDays,
      demandStatus: "MISSING_DEMAND",
      availableQuantity: product.availableQuantity,
      daysOfStock: null,
      projectedLeadTimeDemand: null,
      targetStockQuantity: null,
      suggestedOrderQuantity: null,
      cappedByMaxStock: false,
      cappedByShelfLife: false,
    };
  }

  nonnegative(input.soldQuantity);

  if (input.soldQuantity === 0n) {
    return {
      productId: product.productId,
      unit: product.unit,
      windowDays: input.windowDays,
      demandStatus: "NO_DEMAND",
      availableQuantity: product.availableQuantity,
      daysOfStock: null,
      projectedLeadTimeDemand: 0n,
      targetStockQuantity: product.minStock,
      suggestedOrderQuantity: product.availableQuantity < product.minStock
        ? int64(product.minStock - product.availableQuantity)
        : 0n,
      cappedByMaxStock: false,
      cappedByShelfLife: false,
    };
  }

  const leadTimeDays = product.leadTimeDays ?? 0n;
  const coverDays = int64(leadTimeDays + safetyDays);
  const daysOfStock = roundRatio(product.availableQuantity * input.windowDays, input.soldQuantity);
  const projectedLeadTimeDemand = roundRatio(input.soldQuantity * leadTimeDays, input.windowDays);
  const demandTarget = roundRatio(input.soldQuantity * coverDays, input.windowDays);

  let targetStockQuantity = demandTarget > product.minStock ? demandTarget : product.minStock;
  let cappedByMaxStock = false;
  if (product.maxStock !== undefined && targetStockQuantity > product.maxStock) {
    targetStockQuantity = product.maxStock;
    cappedByMaxStock = true;
  }

  let suggestedOrderQuantity = product.availableQuantity < targetStockQuantity
    ? int64(targetStockQuantity - product.availableQuantity)
    : 0n;

  let cappedByShelfLife = false;
  if (product.shelfLifeDays !== undefined && suggestedOrderQuantity > 0n) {
    const maxSellableInShelfLife = roundRatio(input.soldQuantity * product.shelfLifeDays, input.windowDays);
    const maxOrderForShelfLife = product.availableQuantity < maxSellableInShelfLife
      ? int64(maxSellableInShelfLife - product.availableQuantity)
      : 0n;
    if (suggestedOrderQuantity > maxOrderForShelfLife) {
      suggestedOrderQuantity = maxOrderForShelfLife;
      cappedByShelfLife = true;
    }
  }

  return {
    productId: product.productId,
    unit: product.unit,
    windowDays: input.windowDays,
    demandStatus: "OBSERVED",
    availableQuantity: product.availableQuantity,
    daysOfStock,
    projectedLeadTimeDemand,
    targetStockQuantity,
    suggestedOrderQuantity,
    cappedByMaxStock,
    cappedByShelfLife,
  };
}

function alertKey(productId: string, alertType: AlertType): string {
  return `${productId}\0${alertType}`;
}

function evaluateProductAlerts(
  product: ProductAnalyticsInput,
  options: AlertEvaluationOptions,
): ActiveAlert[] {
  const alerts: ActiveAlert[] = [];

  if (product.availableQuantity === 0n) {
    alerts.push({
      productId: product.productId,
      alertType: "OUT_OF_STOCK",
      unit: product.unit,
      observedValue: 0n,
      thresholdValue: 0n,
    });
  } else if (product.availableQuantity <= product.minStock) {
    alerts.push({
      productId: product.productId,
      alertType: "LOW_STOCK",
      unit: product.unit,
      observedValue: product.availableQuantity,
      thresholdValue: product.minStock,
    });
  }

  if (product.maxStock !== undefined && product.availableQuantity > product.maxStock) {
    alerts.push({
      productId: product.productId,
      alertType: "EXCESS_STOCK",
      unit: product.unit,
      observedValue: product.availableQuantity,
      thresholdValue: product.maxStock,
    });
  }

  if (
    product.nearestExpiryDays !== undefined &&
    options.expiryThresholdDays !== undefined &&
    product.nearestExpiryDays <= options.expiryThresholdDays
  ) {
    alerts.push({
      productId: product.productId,
      alertType: "EXPIRING_SOON",
      unit: product.unit,
      observedValue: product.nearestExpiryDays,
      thresholdValue: options.expiryThresholdDays,
    });
  }

  return alerts;
}

function validateAlertType(alertType: unknown): AlertType {
  if (
    alertType !== "OUT_OF_STOCK" &&
    alertType !== "LOW_STOCK" &&
    alertType !== "EXCESS_STOCK" &&
    alertType !== "EXPIRING_SOON"
  ) {
    throw new DomainError("INVALID_ALERT_TYPE");
  }
  return alertType;
}

const ALERT_TYPE_ORDER: Readonly<Record<AlertType, number>> = {
  OUT_OF_STOCK: 0,
  LOW_STOCK: 1,
  EXCESS_STOCK: 2,
  EXPIRING_SOON: 3,
};

function compareAlerts(
  a: {readonly productId: string; readonly alertType: AlertType},
  b: {readonly productId: string; readonly alertType: AlertType},
): number {
  const idCmp = compareIds(a.productId, b.productId);
  if (idCmp !== 0) return idCmp;
  return ALERT_TYPE_ORDER[a.alertType] - ALERT_TYPE_ORDER[b.alertType];
}

/** Evaluate stock/expiry alerts with deduplication and explicit OPENED/RESOLVED transitions. */
export function reconcileAlerts(
  products: readonly ProductAnalyticsInput[],
  previousAlerts: readonly ActiveAlert[],
  options: AlertEvaluationOptions = {},
): AlertReconciliation {
  if (options.expiryThresholdDays !== undefined) {
    nonnegative(options.expiryThresholdDays);
  }

  const catalog = indexProducts(products);
  const previousMap = new Map<string, ActiveAlert>();

  for (const prev of previousAlerts) {
    const productId = validateId(prev.productId, "INVALID_PRODUCT_ID");
    const alertType = validateAlertType(prev.alertType);
    validateUnit(prev.unit);
    nonnegative(prev.observedValue);
    nonnegative(prev.thresholdValue);
    const key = alertKey(productId, alertType);
    if (previousMap.has(key)) {
      throw new DomainError("DUPLICATE_ALERT");
    }
    previousMap.set(key, {...prev, productId, alertType});
  }

  const nextMap = new Map<string, ActiveAlert>();
  for (const product of catalog.values()) {
    for (const alert of evaluateProductAlerts(product, options)) {
      nextMap.set(alertKey(alert.productId, alert.alertType), alert);
    }
  }

  const transitions: AlertTransition[] = [];

  for (const [key, nextAlert] of nextMap.entries()) {
    if (!previousMap.has(key)) {
      transitions.push({
        productId: nextAlert.productId,
        alertType: nextAlert.alertType,
        action: "OPENED",
        unit: nextAlert.unit,
        observedValue: nextAlert.observedValue,
        thresholdValue: nextAlert.thresholdValue,
      });
    }
  }

  for (const [key, prevAlert] of previousMap.entries()) {
    if (!nextMap.has(key)) {
      transitions.push({
        productId: prevAlert.productId,
        alertType: prevAlert.alertType,
        action: "RESOLVED",
        unit: prevAlert.unit,
        observedValue: prevAlert.observedValue,
        thresholdValue: prevAlert.thresholdValue,
      });
    }
  }

  const activeAlerts = [...nextMap.values()].sort(compareAlerts);
  transitions.sort(compareAlerts);

  return {activeAlerts, transitions};
}
