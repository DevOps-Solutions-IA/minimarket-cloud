# F01 security threat model — laboratory admission, not independent acceptance

Scope: current NestJS API and trusted service, PostgreSQL authoritative retail schema, terminal/hardware local bridge and offline queue, separate report/finance workers, runtime OCI, collector/relay, encrypted backup; AWS blueprint is deliberately inactive. F02 web client, real payment/fiscal/WhatsApp providers and production ingress are not accepted yet. Reference ASVS 5.0.0: https://asvs.owasp.org/ (stable version fixed for this review). No claim of ASVS level compliance.

## Trust boundaries and assets

| Boundary | Protected assets | Primary controls / evidence | Residual gate |
|---|---|---|---|
| Unauthenticated device -> HTTP API | identities, password and MFA, session | strict body schemas; Argon2id; TOTP replay guard; shared admission (0029), local concurrency; opaque token; HTTP negative tests | trusted ingress/client IP, real TLS termination, key rotation and capacity |
| Authenticated actor -> retail command | tenant/store stock, cash, margins, approvals | scoped server-derived actor, role gates, parameterized SQL, transaction and idempotence; PostgreSQL and HTTP suites | independent multi-tenant review and operator authorization |
| API -> database | credentials, financial ledger, immutable audit facts | separate NOLOGIN owner, limited EXECUTE, fixed search path, no raw table grants; recovery TLS/SCRAM negative checks | actual AWS IAM, secret manager, physical database failover |
| Offline terminal/bridge -> API | payment intents, stock quota, device proof | scoped enrollment/revocation, exact request digest, durable retries and replay protection; separate HTTPS lab | real OS/device custody, power loss and physical authentication |
| Worker -> outbox/delivery/collector | immutable PDF and delivery, incidents | scoped roles, durable outbox, incident spool/relay exact ACK, verified archive | actual external destinations, retention policy and provider ACK |
| Backup operator -> restore domain | recoverable commercial records | signed encrypted bundle, separate lab keyrings, integrity checks and isolated restore | authorized offsite storage, actual operational key custody, scheduled capture and PITR |
| Source/build -> runtime | executable dependency chain, image and artifacts | pinned upstream signature, locked packages, restricted distroless, exact OCI security/SBOM checks | exact successor reproducibility, application signature/authenticated provenance, registry authorization, independent review |

## Abuse and response

- Credential stuffing across replicas: shared 8/account and 30/peer per 60 seconds, bounded slots, consistent HMAC key commitment; no trust in arbitrary X-Forwarded-For. Contention, unavailable DB and mismatched key fail closed. Single short database guard remains a capacity/availability risk and is subject to the B21 benchmark. This is not an edge DDoS control.
- Cross-tenant read/write or spoofed authority: use session-derived actor and scoped command, negative cross-tenant tests; database permissions deny raw retail table mutations. Any authorization bypass is a blocking failure.
- Duplicate/late/corrupt sale, malicious offline proof or expired lot: immutable requests/price/quantity, independent review workflow and exact stock constraints; reject unapproved discrepancies and never forge sale evidence.
- Token theft and session abuse: strong reference tokens, hashed storage, bounded lifetime, revocation and MFA step replay checks. Browser credential policy and physical device custody are pending.
- Supply-chain substitution or malicious image: verify vendor base and exact manifest/layers/config, scan exact OCI; distinguish local from official artifacts. Do not release unsigned application as certified.
- Confidentiality/exfiltration: no raw auth request/secret in structured logs; private PDF with digest, role separated workers, backup encryption and signed manifest. Production key custody and destination policy remain open.
- Availability and lost data: bounded workers, recovery and replay, exact restoration; do not conflate local restoration with site-level failover or agreed RPO/RTO.
- Fiscal/payment/notification manipulation: do not accept simulated provider confirmation as authentic or send anything to an unauthorized recipient. D03/D05/D07 are mandatory external gates.

## ASVS applicability register (chapter-level triage)

This is a deliberately conservative initial map, not a requirement-level independent assessment. Exact requirement IDs, evidence, applicability decisions and reviewer sign-off must be completed against pinned ASVS 5.0.0 before B20 certification. No blanket PASS or automatic exclusion.

| ASVS area | F01 disposition and evidence |
|---|---|
| V1 Encoding/sanitization | Applicable; Zod strict schema, parameterized SQL, header and PDF checks; full requirement review pending. |
| V2 Validation/business logic | Applicable; SQL invariants, replay/concurrency, exact monetary and inventory calculations; external/business acceptance remains. |
| V3 Web frontend security | F02 UI not started; F01 API response/cache/header controls apply, browser acceptance deferred to F02. |
| V4 API/web service | Applicable; OpenAPI/SDK drift gates, runtime HTTP coverage, authentication boundary, bounded payloads. |
| V5 File handling | Applicable to PDFs, imports, backups and archive; private storage, real print and retention pending. |
| V6 Authentication | Applicable; Argon2id, TOTP, recovery, distributed admission; operator key custody and full review pending. |
| V7 Session management | Applicable; server-side random tokens, hashed storage, expiry/revocation tests; overall lifecycle review pending. |
| V8 Authorization | Applicable; role, tenant/store/session scopes and negative direct SQL checks; independent review pending. |
| V9 Self-contained tokens | Current auth uses opaque reference tokens, not JWT bearer assertions; review integrations before declaring exclusions. |
| V10 OAuth/OIDC | No such flow in current product authentication; GHCR signing workflow identity is a separate supply-chain boundary, review applicable integration requirements. |
| V11 Cryptography | Applicable; Argon2id, AES-GCM, HMAC, GPG envelope and digest; key lifecycle/custody and crypto-agility review pending. |
| V12 Secure communication | Applicable; actual local TLS/SCRAM and terminal HTTPS/mTLS; AWS/provider TLS staging remains. |
| V13 Configuration | Applicable; minimum privileges, non-root container, pinned dependencies, fail-closed config; external IAM/secrets and production configuration remain. |
| V14 Data protection | Applicable; private reports, sanitized evidence, backup encryption; approved retention, personal-data and provider policy pending. |
| V15 Secure coding/architecture | Applicable; strict typing, transactions and ADRs, SCA/SAST/secret gates; independent requirement-level review and broader SAST pending. |
| V16 Logging/error handling | Applicable; bounded sanitized errors, trace correlation and durable incident journal; actual notification/retention remain. |
| V17 WebRTC | No WebRTC component defined in current F01 architecture; re-evaluate if scope changes. |

No threat is marked independently closed solely by this register. Keep evidence per candidate, preserve prior findings, and require the exact accepted image for operational admission.
