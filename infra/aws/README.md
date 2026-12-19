# AWS deployment blueprint (B17/B18/B19/B20/B23 partial)

Validated with Terraform 1.14.5 and locked hashicorp/aws 6.0.0. No actual AWS plan, account access, apply, resource, IAM changes or billing were performed. The six tests use a mock provider and plan only. The blueprint is intentionally inactive by default.

Architecture: existing authorized VPC with disjoint public edge, private application and private database subnet sets; HTTPS-only public ALB, private Fargate API with no public IP, fixed ECR image digest, UID/GID 1000 and read-only root, dropped capabilities, Secrets Manager references, separate scoped task/execution IAM roles, private encrypted PostgreSQL 16 RDS with forced SSL and retention, CloudWatch log group, readiness and ECS rollback. ALB-to-task HTTP stays on the private network; end-to-end TLS and RDS CA verification by the real runtime remain staging gates. Availability-zone topology, DNS, NAT/VPC endpoints, Fargate writable temporary volume permissions, exact engine availability, workload sizing and KMS policy require real target validation.

D04: explicit authorized account/region, budget, VPC/subnets, ACM certificate, ECR digest and signed artifact, exact RDS sizing/engine/backup, authorized secret ARNs and KMS policy, RPO/RTO/SLO and staging approval. Runtime secrets must contain the restricted database login and MFA key; the master credential is managed by RDS and must not be given to the app. No secret values or live state in Git. Use separate authorized migration/provisioning procedure, TLS verification and database role/grant validation before service admission. Terraform state needs an approved encrypted remote backend and lock before deployment. No paid resources until separate owner authorization.

deployment_enabled defaults false, desired_count defaults 0; schema_admitted is an explicit configuration gate, not proof of actual acceptance. Never set deployment_enabled=false on an existing deployment to roll back. DB, ALB and ECS service have prevent_destroy and critical AWS deletion protections where available. Plan and review all changes; no automatic apply.

Local verification (no account):
  terraform init -backend=false -input=false -lockfile=readonly
  terraform fmt -check -recursive
  terraform validate
  terraform test

Tests: disabled creates none; protected inactive plan; nonzero service denied before schema admission; admitted service rollback; public/private overlap denied; shared secret ARN denied.
