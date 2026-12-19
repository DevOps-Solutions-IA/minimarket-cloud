"""Unit tests for tools/performance/profile.py."""

from __future__ import annotations

import unittest

from tools.performance.profile import (
    evaluate_profile,
    nearest_rank_percentile,
)


def _valid_metadata(**overrides: object) -> dict[str, object]:
    base: dict[str, object] = {
        "run_kind": "synthetic_unit_test",
        "skus": 10_000,
        "movements": 100_000,
        "concurrent_registers": 10,
        "concurrent_readers": 20,
        "stable_duration_seconds": 1800,
        "burst_duration_seconds": 60,
        "total_requests": 200,
        "unexpected_errors": 0,
        "lost_operations": 0,
        "duplicate_operations": 0,
        "negative_stock_events": 0,
    }
    base.update(overrides)
    return base


def _valid_samples(
    catalog_count: int = 100,
    checkout_count: int = 100,
    catalog_ms: float = 50.0,
    checkout_ms: float = 200.0,
) -> list[dict[str, object]]:
    samples: list[dict[str, object]] = []
    for _ in range(catalog_count):
        samples.append({"operation": "catalog", "latency_ms": catalog_ms, "unexpected_error": False})
    for _ in range(checkout_count):
        samples.append({"operation": "checkout", "latency_ms": checkout_ms, "unexpected_error": False})
    return samples


class TestNearestRankPercentile(unittest.TestCase):
    def test_nearest_rank_values(self) -> None:
        data = [10, 20, 30, 40, 50, 60, 70, 80, 90, 100]
        self.assertEqual(nearest_rank_percentile(data, 50), 50.0)
        self.assertEqual(nearest_rank_percentile(data, 95), 100.0)
        self.assertEqual(nearest_rank_percentile(data, 99), 100.0)

    def test_empty_raises(self) -> None:
        with self.assertRaises(ValueError):
            nearest_rank_percentile([], 50)


class TestEvaluateProfile(unittest.TestCase):
    def test_synthetic_unit_test_passes_bounds_and_is_marked_not_real(self) -> None:
        result = evaluate_profile(_valid_metadata(), _valid_samples())
        self.assertEqual(result["status"], "FIXTURE_ONLY")
        self.assertEqual(result["evidence_kind"], "synthetic_unit_test")
        self.assertFalse(result["is_real_benchmark"])
        self.assertEqual(result["failures"], [])

    def test_real_benchmark_flag(self) -> None:
        result = evaluate_profile(
            _valid_metadata(run_kind="real_benchmark"),
            _valid_samples(),
        )
        self.assertEqual(result["status"], "BOUNDS_MET")
        self.assertEqual(result["certification"], "NOT_ESTABLISHED")
        self.assertEqual(result["evidence_kind"], "real_benchmark")
        self.assertTrue(result["is_real_benchmark"])

    def test_missing_metadata_cannot_pass(self) -> None:
        meta = _valid_metadata()
        del meta["skus"]
        result = evaluate_profile(meta, _valid_samples())
        self.assertEqual(result["status"], "FAIL")
        self.assertIn("missing_or_invalid_skus", result["failures"])

    def test_insufficient_samples_cannot_pass(self) -> None:
        result = evaluate_profile(
            _valid_metadata(),
            _valid_samples(catalog_count=10, checkout_count=100),
        )
        self.assertEqual(result["status"], "FAIL")
        self.assertTrue(any("insufficient_catalog_samples" in f for f in result["failures"]))

    def test_latency_bounds_enforced(self) -> None:
        result = evaluate_profile(
            _valid_metadata(),
            _valid_samples(catalog_ms=251.0, checkout_ms=801.0),
        )
        self.assertEqual(result["status"], "FAIL")
        self.assertTrue(any("catalog_p95_exceeded" in f for f in result["failures"]))
        self.assertTrue(any("checkout_p95_exceeded" in f for f in result["failures"]))

    def test_error_fraction_and_invariants_enforced(self) -> None:
        result = evaluate_profile(
            _valid_metadata(
                total_requests=1000,
                unexpected_errors=1,  # 0.1% == 0.001, must fail (< 0.1%)
                lost_operations=1,
                duplicate_operations=2,
                negative_stock_events=1,
            ),
            _valid_samples(),
        )
        self.assertEqual(result["status"], "FAIL")
        self.assertTrue(any("unexpected_error_fraction_exceeded" in f for f in result["failures"]))
        self.assertTrue(any("invariant_violation_lost_operations" in f for f in result["failures"]))
        self.assertTrue(any("invariant_violation_duplicate_operations" in f for f in result["failures"]))
        self.assertTrue(any("invariant_violation_negative_stock_events" in f for f in result["failures"]))

    def test_scale_concurrency_and_duration_enforced(self) -> None:
        result = evaluate_profile(
            _valid_metadata(
                skus=9999,
                movements=99999,
                concurrent_registers=9,
                concurrent_readers=19,
                stable_duration_seconds=1799,
                burst_duration_seconds=59,
            ),
            _valid_samples(),
        )
        self.assertEqual(result["status"], "FAIL")
        for prefix in (
            "skus_below_minimum",
            "movements_below_minimum",
            "concurrent_registers_below_minimum",
            "concurrent_readers_below_minimum",
            "stable_duration_seconds_below_minimum",
            "burst_duration_seconds_below_minimum",
        ):
            self.assertTrue(any(f.startswith(prefix) for f in result["failures"]), prefix)

    def test_count_discrepancy_rejected(self) -> None:
        result = evaluate_profile(_valid_metadata(total_requests=201, unexpected_errors=1), _valid_samples())
        self.assertEqual(result["status"], "FAIL")
        self.assertIn("request_count_does_not_match_samples", result["failures"])
        self.assertIn("error_count_does_not_match_samples", result["failures"])

    def test_missing_or_invalid_sample_outcome_rejected(self) -> None:
        samples = _valid_samples()
        del samples[0]["unexpected_error"]
        samples[1]["operation"] = []
        result = evaluate_profile(_valid_metadata(), samples)
        self.assertEqual(result["status"], "FAIL")
        self.assertIn("invalid_sample_records: 2", result["failures"])

    def test_cannot_lower_sample_floor(self) -> None:
        result = evaluate_profile(_valid_metadata(), _valid_samples(), min_samples_per_operation=1)
        self.assertEqual(result["status"], "FAIL")
        self.assertIn("minimum_samples_cannot_be_reduced", result["failures"])

    def test_actual_sample_error_is_counted(self) -> None:
        samples = _valid_samples()
        samples[0]["unexpected_error"] = True
        result = evaluate_profile(_valid_metadata(unexpected_errors=1), samples)
        self.assertEqual(result["status"], "FAIL")
        self.assertEqual(result["metrics"]["unexpected_error_fraction"], 0.005)
        self.assertTrue(any("unexpected_error_fraction_exceeded" in f for f in result["failures"]))


if __name__ == "__main__":
    unittest.main()
