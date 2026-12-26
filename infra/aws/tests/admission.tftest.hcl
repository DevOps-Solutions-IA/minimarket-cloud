mock_provider "aws" {}
variables {
  region                  = "us-east-1"
  prefix                  = "minimarket-lab"
  vpc_id                  = "vpc-00000000000000001"
  public_subnets          = ["subnet-00000000000000001", "subnet-00000000000000002"]
  private_app_subnets     = ["subnet-00000000000000003", "subnet-00000000000000004"]
  private_db_subnets      = ["subnet-00000000000000005", "subnet-00000000000000006"]
  https_cidrs             = ["192.0.2.0/24"]
  certificate_arn         = "arn:aws:acm:us-east-1:000000000000:certificate/00000000-0000-0000-0000-000000000000"
  image                   = "000000000000.dkr.ecr.us-east-1.amazonaws.com/minimarket@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  ecr_repository_arn      = "arn:aws:ecr:us-east-1:000000000000:repository/minimarket"
  database_url_secret_arn = "arn:aws:secretsmanager:us-east-1:000000000000:secret:minimarket-lab-db-aaaaaa"
  mfa_key_secret_arn      = "arn:aws:secretsmanager:us-east-1:000000000000:secret:minimarket-lab-mfa-bbbbbb"
  db_instance_class       = "db.t4g.micro"
  db_engine_version       = "16.14"
  db_multi_az             = true
  backup_retention_days   = 7
  db_max_storage_gib      = 100
  task_cpu                = 512
  task_memory             = 1024
  log_retention_days      = 30
}
run "disabled_has_no_cloud_resources" {
  command = plan
  assert {
    condition     = length(aws_db_instance.db) == 0 && length(aws_ecs_service.api) == 0 && length(aws_lb.api) == 0 && length(aws_iam_role.task) == 0 && length(aws_vpc_security_group_ingress_rule.https) == 0
    error_message = "Disabled blueprint must create no resources."
  }
}
run "enabled_blueprint_isolated_and_inactive" {
  command = plan
  variables {
    deployment_enabled = true
  }
  assert {
    condition     = aws_db_instance.db[0].storage_encrypted && !aws_db_instance.db[0].publicly_accessible && aws_db_instance.db[0].deletion_protection && aws_db_instance.db[0].backup_retention_period == 7 && !aws_db_instance.db[0].skip_final_snapshot
    error_message = "Database protection must remain enabled."
  }
  assert {
    condition     = aws_ecs_service.api[0].desired_count == 0 && !aws_ecs_service.api[0].network_configuration[0].assign_public_ip && !aws_ecs_service.api[0].enable_execute_command
    error_message = "Unadmitted service must remain inactive and private."
  }
  assert {
    condition     = aws_lb_listener.https[0].port == 443 && aws_lb_listener.https[0].protocol == "HTTPS" && local.container.user == "1000:1000" && local.container.readonlyRootFilesystem && contains(local.container.linuxParameters.capabilities.drop, "ALL")
    error_message = "TLS-only ingress and restricted runtime required."
  }
  assert {
    condition     = aws_vpc_security_group_ingress_rule.db_app[0].from_port == 5432 && aws_vpc_security_group_ingress_rule.app_edge[0].from_port == 3302 && length(aws_vpc_security_group_ingress_rule.https) == 1
    error_message = "Unexpected ingress exposure."
  }
}
run "active_service_requires_schema" {
  command = plan
  variables {
    deployment_enabled = true
    desired_count      = 1
  }
  expect_failures = [terraform_data.admission]
}
run "active_service_after_admission" {
  command = plan
  variables {
    deployment_enabled = true
    schema_admitted    = true
    desired_count      = 2
  }
  assert {
    condition     = aws_ecs_service.api[0].desired_count == 2 && aws_ecs_service.api[0].deployment_circuit_breaker[0].rollback
    error_message = "Admitted service must use rollback protection."
  }
}
run "overlapping_public_private_subnets_refused" {
  command = plan
  variables {
    deployment_enabled  = true
    private_app_subnets = ["subnet-00000000000000001", "subnet-00000000000000003"]
  }
  expect_failures = [terraform_data.admission]
}
run "same_secret_refused" {
  command = plan
  variables {
    deployment_enabled = true
    mfa_key_secret_arn = "arn:aws:secretsmanager:us-east-1:000000000000:secret:minimarket-lab-db-aaaaaa"
  }
  expect_failures = [terraform_data.admission]
}
