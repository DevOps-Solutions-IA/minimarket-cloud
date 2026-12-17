"""Deterministic evaluator for B21 laboratory performance evidence.

Evaluates synthetic benchmark sample records and run metadata against the
baseline thresholds in governance/ACCEPTANCE.md:
- 10,000 SKUs, 100,000 movements
- 10 concurrent registers, 20 concurrent readers
- >= 30 min (1800s) stable load and >= 60s burst profile
- catalog p95 <= 250 ms, checkout p95 <= 800 ms (no external provider)
- unexpected error fraction < 0.1% (< 0.001)
- zero lost operations, zero duplicate operations, zero negative stock events
"""

from __future__ import annotations

import argparse
import json
import math
from itertools import islice
import sys
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence

# Baseline thresholds from governance/ACCEPTANCE.md
MIN_SKUS = 10_000
MIN_MOVEMENTS = 100_000
MIN_CONCURRENT_REGISTERS = 10
MIN_CONCURRENT_READERS = 20
MIN_STABLE_DURATION_SECONDS = 1800  # 30 minutes
MIN_BURST_DURATION_SECONDS = 60     # 60 seconds
MAX_CATALOG_P95_MS = 250.0
MAX_CHECKOUT_P95_MS = 800.0
MAX_UNEXPECTED_ERROR_FRACTION = 0.001  # < 0.1%
DEFAULT_MIN_SAMPLES_PER_OPERATION = 100
MAX_SAMPLES = 1_000_000

VALID_RUN_KINDS = frozenset({"synthetic_unit_test", "real_benchmark"})


def nearest_rank_percentile(values: Sequence[float], percentile: float) -> float:
    """Compute the nearest-rank percentile for a non-empty sequence of numbers."""
    if not values:
        raise ValueError("Cannot compute percentile of an empty sequence.")
    if not (0.0 < percentile <= 100.0):
        raise ValueError(f"Percentile must be in (0, 100], got {percentile}.")
    sorted_vals = sorted(float(v) for v in values)
    rank = math.ceil((percentile / 100.0) * len(sorted_vals))
    index = min(max(rank - 1, 0), len(sorted_vals) - 1)
    return sorted_vals[index]


def _is_non_negative_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool) and value >= 0


def _is_non_negative_number(value: Any) -> bool:
    return (
        isinstance(value, (int, float))
        and not isinstance(value, bool)
        and math.isfinite(value)
        and value >= 0
    )


def evaluate_profile(
    metadata: Mapping[str, Any] | None,
    samples: Iterable[Mapping[str, Any]] | None,
    *,
    min_samples_per_operation: int = DEFAULT_MIN_SAMPLES_PER_OPERATION,
) -> dict[str, Any]:
    """Evaluate benchmark metadata and sample records against acceptance bounds.

    Missing/incomplete metadata or insufficient sample counts cannot PASS.
    Explicitly distinguishes a synthetic unit test from a real benchmark.
    """
    failures: list[str] = []
    if not _is_non_negative_int(min_samples_per_operation) or min_samples_per_operation < DEFAULT_MIN_SAMPLES_PER_OPERATION:
        failures.append("minimum_samples_cannot_be_reduced")
        min_samples_per_operation = DEFAULT_MIN_SAMPLES_PER_OPERATION

    if not isinstance(metadata, Mapping):
        metadata = {}
        failures.append("metadata_missing_or_invalid")

    if samples is None:
        sample_list: list[Mapping[str, Any]] = []
        failures.append("samples_missing")
    else:
        try:
            sample_list = list(islice(samples, MAX_SAMPLES + 1))
        except TypeError:
            sample_list = []
            failures.append("samples_invalid")
        if len(sample_list) > MAX_SAMPLES:
            failures.append("sample_limit_exceeded")
            sample_list = sample_list[:MAX_SAMPLES]

    # Distinguish synthetic unit test vs real benchmark
    run_kind = metadata.get("run_kind")
    if run_kind not in VALID_RUN_KINDS:
        failures.append(
            f"invalid_or_missing_run_kind: expected one of {sorted(VALID_RUN_KINDS)}, got {run_kind!r}"
        )
    is_real_benchmark = run_kind == "real_benchmark"

    # Extract and validate sample latencies per operation
    latencies: dict[str, list[float]] = {"catalog": [], "checkout": []}
    invalid_samples = 0
    observed_errors = 0
    for rec in sample_list:
        if not isinstance(rec, Mapping):
            invalid_samples += 1
            continue
        op = rec.get("operation")
        lat = rec.get("latency_ms")
        unexpected = rec.get("unexpected_error")
        if isinstance(op, str) and op in latencies and _is_non_negative_number(lat) and type(unexpected) is bool:
            latencies[op].append(float(lat))
            observed_errors += int(unexpected)
        else:
            invalid_samples += 1

    if invalid_samples > 0:
        failures.append(f"invalid_sample_records: {invalid_samples}")

    metrics: dict[str, Any] = {}
    for op in ("catalog", "checkout"):
        vals = latencies[op]
        count = len(vals)
        if count < min_samples_per_operation:
            failures.append(
                f"insufficient_{op}_samples: {count} < {min_samples_per_operation}"
            )
        if count > 0:
            p50 = nearest_rank_percentile(vals, 50)
            p95 = nearest_rank_percentile(vals, 95)
            p99 = nearest_rank_percentile(vals, 99)
        else:
            p50 = p95 = p99 = None
        metrics[op] = {
            "count": count,
            "p50_ms": p50,
            "p95_ms": p95,
            "p99_ms": p99,
        }

    # Latency p95 bounds
    cat_p95 = metrics["catalog"]["p95_ms"]
    if cat_p95 is not None and cat_p95 > MAX_CATALOG_P95_MS:
        failures.append(f"catalog_p95_exceeded: {cat_p95:.3f} > {MAX_CATALOG_P95_MS}")

    chk_p95 = metrics["checkout"]["p95_ms"]
    if chk_p95 is not None and chk_p95 > MAX_CHECKOUT_P95_MS:
        failures.append(f"checkout_p95_exceeded: {chk_p95:.3f} > {MAX_CHECKOUT_P95_MS}")

    # Unexpected error fraction
    total_requests = metadata.get("total_requests")
    unexpected_errors = metadata.get("unexpected_errors")
    error_fraction: float | None = None
    if not _is_non_negative_int(total_requests) or total_requests == 0:
        failures.append("missing_or_invalid_total_requests")
    elif not _is_non_negative_int(unexpected_errors):
        failures.append("missing_or_invalid_unexpected_errors")
    elif unexpected_errors > total_requests:
        failures.append("unexpected_errors_exceeds_total_requests")
    else:
        error_fraction = unexpected_errors / total_requests
        if error_fraction >= MAX_UNEXPECTED_ERROR_FRACTION:
            failures.append(
                f"unexpected_error_fraction_exceeded: {error_fraction:.6f} >= {MAX_UNEXPECTED_ERROR_FRACTION}"
            )
    if total_requests != len(sample_list):
        failures.append("request_count_does_not_match_samples")
    if unexpected_errors != observed_errors:
        failures.append("error_count_does_not_match_samples")
    metrics["unexpected_error_fraction"] = error_fraction

    # Dataset sizes, concurrency, and duration checks
    int_thresholds = [
        ("skus", MIN_SKUS),
        ("movements", MIN_MOVEMENTS),
        ("concurrent_registers", MIN_CONCURRENT_REGISTERS),
        ("concurrent_readers", MIN_CONCURRENT_READERS),
    ]
    for field, minimum in int_thresholds:
        val = metadata.get(field)
        if not _is_non_negative_int(val):
            failures.append(f"missing_or_invalid_{field}")
        elif val < minimum:
            failures.append(f"{field}_below_minimum: {val} < {minimum}")

    duration_thresholds = [
        ("stable_duration_seconds", MIN_STABLE_DURATION_SECONDS),
        ("burst_duration_seconds", MIN_BURST_DURATION_SECONDS),
    ]
    for field, minimum in duration_thresholds:
        val = metadata.get(field)
        if not _is_non_negative_number(val):
            failures.append(f"missing_or_invalid_{field}")
        elif val < minimum:
            failures.append(f"{field}_below_minimum: {val} < {minimum}")

    # Invariant counters (must be present and 0)
    for counter in ("lost_operations", "duplicate_operations", "negative_stock_events"):
        val = metadata.get(counter)
        if not _is_non_negative_int(val):
            failures.append(f"missing_or_invalid_{counter}")
        elif val != 0:
            failures.append(f"invariant_violation_{counter}: {val} != 0")

    # Metadata is caller supplied; even matching bounds do not authenticate a real run.
    status = "FAIL" if failures else ("BOUNDS_MET" if is_real_benchmark else "FIXTURE_ONLY")
    return {
        "status": status,
        "evidence_kind": run_kind if run_kind in VALID_RUN_KINDS else "unknown",
        "is_real_benchmark": is_real_benchmark,
        "certification": "NOT_ESTABLISHED",
        "metrics": metrics,
        "failures": failures,
    }


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Evaluate B21 performance evidence JSON against acceptance bounds."
    )
    parser.add_argument("input_json", type=Path, help="Path to JSON with metadata and samples.")
    parser.add_argument(
        "--min-samples",
        type=int,
        default=DEFAULT_MIN_SAMPLES_PER_OPERATION,
        help="Minimum required samples per operation (default: 100).",
    )
    args = parser.parse_args(argv)

    payload = json.loads(args.input_json.read_text(encoding="utf-8"))
    result = evaluate_profile(
        payload.get("metadata"),
        payload.get("samples"),
        min_samples_per_operation=args.min_samples,
    )
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0 if result["status"] == "BOUNDS_MET" else 2 if result["status"] == "FIXTURE_ONLY" else 1


if __name__ == "__main__":
    sys.exit(main())
