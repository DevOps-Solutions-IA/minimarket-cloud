# B21 Performance Evidence Evaluator (`tools/performance`)

Deterministic Python stdlib evaluator for B21 laboratory performance evidence
against `governance/ACCEPTANCE.md`.

## Enforced Baseline Bounds

- Dataset: `>= 10,000` SKUs, `>= 100,000` movements
- Concurrency: `>= 10` concurrent registers, `>= 20` concurrent readers
- Duration: `>= 1800s` (30 min) stable load, `>= 60s` burst profile
- Latency (nearest-rank p95): `catalog <= 250 ms`, `checkout <= 800 ms`
- Unexpected error fraction: `< 0.1%` (`< 0.001`)
- Invariants: `lost_operations == 0`, `duplicate_operations == 0`, `negative_stock_events == 0`
- Completeness: missing/invalid metadata or insufficient sample counts cannot `PASS`
- Evidence distinction: `run_kind` (`"synthetic_unit_test"` vs `"real_benchmark"`)
  sets `is_real_benchmark` explicitly so unit tests are never confused with real benchmark runs.

## Usage

```bash
python3 -m unittest discover -s tools/performance -v
python3 -m tools.performance.profile path/to/evidence.json
```

## Evidence admission boundary

Every sample must contain operation, finite nonnegative latency_ms and a boolean unexpected_error. Metadata request/error counters must reconcile with the complete sample set. Maximum one million samples; minimum 100 per operation cannot be reduced. A synthetic run that meets the bounds yields FIXTURE_ONLY (CLI exit 2); a declared real run with matching numerical bounds yields BOUNDS_MET, never a certification. Every result has certification NOT_ESTABLISHED. The run_kind flag is caller-declared, not authenticated provenance. Real capture, exact candidate/environment, source manifests, phase-specific load, CPU/memory/disk/queue saturation and independent acceptance are still required. No B21 closure.
