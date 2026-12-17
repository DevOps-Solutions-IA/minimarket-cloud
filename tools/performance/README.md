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

## Real isolated HTTP capture

The laboratory runner creates an ephemeral loopback PostgreSQL instance and restricted API login, seeds 10,000 synthetic legacy catalog items and 100,000 consistent historical movements, then provisions ten tracked products and ten registers plus twenty independent readers. The capture uses real authenticated HTTP calls, canonical checkout, actual retry requests and PostgreSQL reconciliation. Initial history is generated as fixture SQL; it is not a timed ingestion benchmark. Do not use against a real database.

Short diagnostic (output must be a new private file):
```
python3 apps/api/tests/lab.py --benchmark-output /absolute/private/new-smoke.json --benchmark-stable 15 --benchmark-burst 5
python3 -m tools.performance.profile /absolute/private/new-smoke.json
```
Full baseline duration:
```
python3 apps/api/tests/lab.py --benchmark-output /absolute/private/new-full.json --benchmark-stable 1800 --benchmark-burst 60
```
The runner caps sample count, tracks actual durations, errors, request/sale IDs, stock/lot reconciliation and Node resource snapshots. A short run never establishes the duration gate. Database/host saturation and queue/recovery evidence, exact environment provenance, comparable rerun and independent acceptance are still required for B21. No claim about production throughput.

## Successor instrumentation (0023)
The real run now records PostgreSQL counters/lock waiters, database bytes, business queue counts, host load/memory/workspace capacity and process worker metrics every ten seconds, plus the existing Node samples. It also reports telemetryErrors, workerSnapshot, incidentBuffer and grouped durableIncidents. A zero HTTP-error rate does not establish worker health. Check all of these fields and retain the raw capture before reporting operational acceptance. Short diagnostics remain below the duration gate. Run the sustained measurement on an immutable candidate without concurrent local builds/regressions; record exact source and environment. CPU quota, physical disk I/O, recovery timing and independent acceptance are separate controls.
