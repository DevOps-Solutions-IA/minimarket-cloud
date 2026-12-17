# Isolated API runtime (B17/B18 partial)

The Dockerfile builds the pinned Node base with locked dependencies, generates Prisma and compiles TypeScript, then prunes development dependencies. The selected cached base is Node 22.23.3; host/CI tooling remains pinned at 22.22.2. Both are in the supported Node 22 range. The base digest is pinned, but byte-reproducible image builds and supply-chain signing are not certified. The current runtime prioritizes compatibility over image size.

The application defaults to host loopback. Only explicit container mode permits binding 0.0.0.0 inside a container. The laboratory starts as UID/GID 1000, read-only root, no Linux capabilities, no-new-privileges, bounded CPU/memory/PIDs, and writable temporary space only. No host API ports are published; no real customer data. Credentials are generated for the disposable lab and passed through a private temporary env file. A production secret manager, IAM, AWS IaC, reverse proxy/TLS, ingress rules and staging acceptance are still required. The Docker network test is not end-to-end TLS; separate PostgreSQL restoration validates TLS 1.3 and SCRAM.

GET /v1/health is process liveness; GET /v1/ready checks database connectivity through the runtime role, not business health or migration parity. Driver operations can outlive an HTTP deadline, so readiness shares one in-flight probe and returns unavailable after 2.5 seconds. The container lab configures finite connection/socket/pool timeouts. API_ACCESS_LOG=1 emits structured method/status/duration/server-generated request ID, never raw URLs, body, auth headers or client-supplied identifiers. API_METRICS_LOG=1 emits bounded process-local histograms, CPU/RSS and worker failures. Store-scoped ADMIN operational status exposes durable job counts and fixed alerts. Full tracing, external alert routing and production retention remain pending. See docs/operations/OPERATIONS-RUNBOOK.md.

Reproduce locally with the existing isolated integration lab:
  docker build --pull=false -t minimarket-cloud:lab-runtime-001 -f infra/api/Dockerfile .
  python3 apps/api/tests/lab.py --recovery --container-image minimarket-cloud:lab-runtime-001

The test creates a private internal network, connects the synthetic database and image, verifies non-root/readonly/capability configuration, readiness and unauthorized denial, disconnects only the disposable API container, checks 503 while live, reconnects and verifies recovery, checks sanitized logs, and removes only its generated resources. No cloud deployment, paid resources, or production acceptance.
