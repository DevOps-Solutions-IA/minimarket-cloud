# ADR-0013 — Document dispatch boundary

B12 partial. A scoped worker claims an immutable report, renders its deterministic PDF, and checks current recipient authorization with an exclusive lease immediately before dispatch. An append-only authorization event prevents repeated authorization of the same attempt. The transport is injected; no real provider is configured. Explicit NOT_SENT may retry, and timeout/invalid reply/exception remains UNCERTAIN. A timed-out unresolved transport blocks further dispatch on the same instance. Changes after authorization cannot recall an external request already in progress. Receipt authenticity and exact provisioner interface remain D05 gates. No production worker daemon or real transmission is claimed.

Lab: actual PostgreSQL, PDF byte equality, durable outcome state, disabled-target cancellation, role separation and timeout quarantine. Migration 0013 does not alter historical migrations.
