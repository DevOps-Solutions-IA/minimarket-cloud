import {DomainError, int64, nonnegative, positive, roundRatio} from "./exact.ts";
export type BaseUnit = "EACH" | "GRAM";
export interface WeightReading { grossGrams: bigint; tareGrams: bigint; stable: boolean; resolutionGrams: bigint; }
export function netWeight(reading: WeightReading): bigint {
  if (reading.stable !== true) throw new DomainError("UNSTABLE_WEIGHT");
  nonnegative(reading.grossGrams); nonnegative(reading.tareGrams); positive(reading.resolutionGrams);
  if (reading.grossGrams % reading.resolutionGrams !== 0n || reading.tareGrams % reading.resolutionGrams !== 0n)
    throw new DomainError("INVALID_WEIGHT_RESOLUTION");
  if (reading.tareGrams >= reading.grossGrams) throw new DomainError("NON_POSITIVE_NET_WEIGHT");
  return positive(reading.grossGrams - reading.tareGrams);
}
export interface QuoteInput { unit: BaseUnit; quantity: bigint; priceMinor: bigint; discountMinor?: bigint; }
export interface LineQuote { grossMinor: bigint; discountMinor: bigint; netMinor: bigint; }
export function quoteLine(input: QuoteInput): LineQuote {
  positive(input.quantity); nonnegative(input.priceMinor);
  if (input.unit !== "EACH" && input.unit !== "GRAM") throw new DomainError("INVALID_UNIT");
  const gross = roundRatio(input.priceMinor * input.quantity, input.unit === "GRAM" ? 1000n : 1n);
  const discount = nonnegative(input.discountMinor ?? 0n);
  if (discount > gross) throw new DomainError("DISCOUNT_EXCEEDS_GROSS");
  return {grossMinor:gross, discountMinor:discount, netMinor:gross-discount};
}
export type PaymentMethod = "CASH" | "CARD" | "TRANSFER";
export interface Tender { method: PaymentMethod; appliedMinor: bigint; receivedMinor?: bigint; }
export function reconcileTenders(totalMinor: bigint, tenders: readonly Tender[]): {cashAppliedMinor:bigint; changeMinor:bigint} {
  nonnegative(totalMinor);
  let applied=0n, cash=0n, change=0n;
  for (const tender of tenders) {
    positive(tender.appliedMinor);
    if (tender.method === "CASH") {
      const received=nonnegative(tender.receivedMinor ?? tender.appliedMinor);
      if (received < tender.appliedMinor) throw new DomainError("INSUFFICIENT_CASH");
      cash=int64(cash+tender.appliedMinor); change=int64(change+received-tender.appliedMinor);
    } else if (tender.method === "CARD" || tender.method === "TRANSFER") {
      if (tender.receivedMinor !== undefined) throw new DomainError("EXTERNAL_TENDER_CASH_FIELD");
    } else throw new DomainError("INVALID_PAYMENT_METHOD");
    applied=int64(applied+tender.appliedMinor);
  }
  if (applied!==totalMinor) throw new DomainError("TENDER_TOTAL_MISMATCH");
  return {cashAppliedMinor:cash,changeMinor:change};
}
export interface CashLedgerTotals {
  openingMinor: bigint; cashSalesMinor: bigint; cashRefundsMinor: bigint;
  entriesMinor: bigint; withdrawalsMinor: bigint; expensesMinor: bigint;
}
export function reconcileCash(totals: CashLedgerTotals, countedMinor: bigint): {expectedMinor:bigint; differenceMinor:bigint} {
  for (const value of [totals.openingMinor,totals.cashSalesMinor,totals.cashRefundsMinor,totals.entriesMinor,totals.withdrawalsMinor,totals.expensesMinor,countedMinor]) nonnegative(value);
  const expected=int64(totals.openingMinor+totals.cashSalesMinor-totals.cashRefundsMinor+totals.entriesMinor-totals.withdrawalsMinor-totals.expensesMinor);
  return {expectedMinor:expected,differenceMinor:int64(countedMinor-expected)};
}
