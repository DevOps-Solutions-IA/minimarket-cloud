/** Integer arithmetic at the commercial boundary. JSON values travel as strings. */
export const MAX_I64 = 9223372036854775807n;
export const MIN_I64 = -9223372036854775808n;
export class DomainError extends Error {
  readonly code: string;
  constructor(code: string) { super(code); this.name = "DomainError"; this.code = code; }
}
export function int64(value: bigint): bigint {
  if (value < MIN_I64 || value > MAX_I64) throw new DomainError("INTEGER_OVERFLOW");
  return value;
}
export function nonnegative(value: bigint): bigint {
  if (value < 0n) throw new DomainError("NEGATIVE_VALUE");
  return int64(value);
}
export function positive(value: bigint): bigint {
  if (value <= 0n) throw new DomainError("NON_POSITIVE_VALUE");
  return int64(value);
}
export function parseInteger(value: unknown): bigint {
  if (typeof value !== "string" || value.length > 20 || !/^(?:0|-?[1-9][0-9]*)$/.test(value))
    throw new DomainError("INVALID_INTEGER");
  return int64(BigInt(value));
}
/** Convert decimal input to exact smallest units; reject any lost precision. */
export function parseDecimal(value: unknown, scale: number): bigint {
  if (!Number.isInteger(scale) || scale < 0 || scale > 6) throw new DomainError("INVALID_SCALE");
  if (typeof value !== "string" || value.length > 32 || !/^(?:0|[1-9][0-9]*)(?:\.[0-9]+)?$/.test(value))
    throw new DomainError("INVALID_DECIMAL");
  const [whole, fraction = ""] = value.split(".");
  if (whole === undefined || fraction.length > scale) throw new DomainError("EXCESS_PRECISION");
  return nonnegative(BigInt(whole) * 10n ** BigInt(scale) + BigInt(fraction.padEnd(scale,"0") || "0"));
}
/** Ties away from zero. Intermediate products use arbitrary precision. */
export function roundRatio(numerator: bigint, denominator: bigint): bigint {
  positive(denominator);
  const sign = numerator < 0n ? -1n : 1n;
  const abs = numerator * sign;
  return int64(sign * ((abs / denominator) + ((abs % denominator) * 2n >= denominator ? 1n : 0n)));
}
export function convertExact(quantity: bigint, numerator: bigint, denominator: bigint): bigint {
  nonnegative(quantity); positive(numerator); positive(denominator);
  const scaled = quantity * numerator;
  if (scaled % denominator !== 0n) throw new DomainError("INEXACT_CONVERSION");
  return int64(scaled / denominator);
}
