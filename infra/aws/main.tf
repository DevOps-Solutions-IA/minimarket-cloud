locals {
  n        = var.deployment_enabled ? 1 : 0
  log_name = "/minimarket/${var.prefix}/api"
  container = {
    name                   = "api"
    image                  = var.image
    essential              = true
    user                   = "1000:1000"
    readonlyRootFilesystem = true
    portMappings           = [{ containerPort = 3302, protocol = "tcp" }]
    environment = [
      { name = "API_CONTAINER_MODE", value = "1" },
      { name = "API_BIND_HOST", value = "0.0.0.0" },
      { name = "API_PORT", value = "3302" },
      { name = "API_ACCESS_LOG", value = "1" }
    ]
    secrets = [
      { name = "DATABASE_URL", valueFrom = var.database_url_secret_arn },
      { name = "MFA_ENCRYPTION_KEY", valueFrom = var.mfa_key_secret_arn }
    ]
    mountPoints     = [{ sourceVolume = "temp", containerPath = "/tmp", readOnly = false }]
    linuxParameters = { capabilities = { drop = ["ALL"] }, initProcessEnabled = true }
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = local.log_name
        awslogs-region        = var.region
        awslogs-stream-prefix = "api"
      }
    }
    healthCheck = {
      command     = ["CMD", "node", "-e", "fetch('http://127.0.0.1:3302/v1/ready',{signal:AbortSignal.timeout(3500)}).then(r=>{if(!r.ok)process.exitCode=1}).catch(()=>{process.exitCode=1})"]
      interval    = 15
      timeout     = 5
      retries     = 3
      startPeriod = 30
    }
  }
}
resource "terraform_data" "admission" {
  count = local.n
  lifecycle {
    precondition {
      condition     = var.desired_count == 0 || var.schema_admitted
      error_message = "Service activation requires separately admitted schema and runtime secrets."
    }
    precondition {
      condition     = length(setintersection(var.public_subnets, var.private_app_subnets)) == 0 && length(setintersection(var.public_subnets, var.private_db_subnets)) == 0 && length(setintersection(var.private_app_subnets, var.private_db_subnets)) == 0
      error_message = "Public, private application and private database subnet sets must be disjoint."
    }
    precondition {
      condition     = var.database_url_secret_arn != var.mfa_key_secret_arn
      error_message = "Database and MFA secrets must be separate."
    }
  }
}
resource "aws_security_group" "edge" {
  count       = local.n
  name        = "${var.prefix}-edge"
  description = "TLS ingress to API load balancer"
  vpc_id      = var.vpc_id
}
resource "aws_security_group" "app" {
  count       = local.n
  name        = "${var.prefix}-app"
  description = "Private ECS API"
  vpc_id      = var.vpc_id
}
resource "aws_security_group" "db" {
  count       = local.n
  name        = "${var.prefix}-db"
  description = "Private PostgreSQL"
  vpc_id      = var.vpc_id
}
resource "aws_vpc_security_group_ingress_rule" "https" {
  for_each          = var.deployment_enabled ? var.https_cidrs : toset([])
  security_group_id = aws_security_group.edge[0].id
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}
resource "aws_vpc_security_group_egress_rule" "edge_app" {
  count                        = local.n
  security_group_id            = aws_security_group.edge[0].id
  referenced_security_group_id = aws_security_group.app[0].id
  ip_protocol                  = "tcp"
  from_port                    = 3302
  to_port                      = 3302
}
resource "aws_vpc_security_group_ingress_rule" "app_edge" {
  count                        = local.n
  security_group_id            = aws_security_group.app[0].id
  referenced_security_group_id = aws_security_group.edge[0].id
  ip_protocol                  = "tcp"
  from_port                    = 3302
  to_port                      = 3302
}
resource "aws_vpc_security_group_egress_rule" "app_db" {
  count                        = local.n
  security_group_id            = aws_security_group.app[0].id
  referenced_security_group_id = aws_security_group.db[0].id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}
resource "aws_vpc_security_group_ingress_rule" "db_app" {
  count                        = local.n
  security_group_id            = aws_security_group.db[0].id
  referenced_security_group_id = aws_security_group.app[0].id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}
resource "aws_vpc_security_group_egress_rule" "app_https" {
  count             = local.n
  security_group_id = aws_security_group.app[0].id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}
resource "aws_db_subnet_group" "db" {
  count      = local.n
  name       = "${var.prefix}-db"
  subnet_ids = var.private_db_subnets
}
resource "aws_db_parameter_group" "db" {
  count  = local.n
  name   = "${var.prefix}-pg16"
  family = "postgres16"
  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }
}
resource "aws_db_instance" "db" {
  lifecycle {
    prevent_destroy = true
  }
  count                       = local.n
  identifier                  = "${var.prefix}-db"
  engine                      = "postgres"
  engine_version              = var.db_engine_version
  instance_class              = var.db_instance_class
  db_name                     = "minimarket"
  username                    = "minimarket_owner"
  manage_master_user_password = true
  allocated_storage           = 20
  max_allocated_storage       = var.db_max_storage_gib
  storage_type                = "gp3"
  storage_encrypted           = true
  multi_az                    = var.db_multi_az
  publicly_accessible         = false
  db_subnet_group_name        = aws_db_subnet_group.db[0].name
  vpc_security_group_ids      = [aws_security_group.db[0].id]
  parameter_group_name        = aws_db_parameter_group.db[0].name
  backup_retention_period     = var.backup_retention_days
  copy_tags_to_snapshot       = true
  deletion_protection         = true
  skip_final_snapshot         = false
  final_snapshot_identifier   = "${var.prefix}-final"
  apply_immediately           = false
  auto_minor_version_upgrade  = true
  depends_on                  = [terraform_data.admission]
}
resource "aws_cloudwatch_log_group" "api" {
  count             = local.n
  name              = local.log_name
  retention_in_days = var.log_retention_days
}
locals {
  trust = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}
resource "aws_iam_role" "execution" {
  count              = local.n
  name               = "${var.prefix}-execution"
  assume_role_policy = local.trust
}
resource "aws_iam_role" "task" {
  count              = local.n
  name               = "${var.prefix}-task"
  assume_role_policy = local.trust
}
resource "aws_iam_role_policy" "execution" {
  count = local.n
  name  = "scoped-execution"
  role  = aws_iam_role.execution[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      { Effect = "Allow", Action = ["ecr:GetAuthorizationToken"], Resource = "*" },
      { Effect = "Allow", Action = ["ecr:BatchCheckLayerAvailability", "ecr:GetDownloadUrlForLayer", "ecr:BatchGetImage"], Resource = var.ecr_repository_arn },
      { Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"], Resource = "${aws_cloudwatch_log_group.api[0].arn}:*" },
      { Effect = "Allow", Action = ["secretsmanager:GetSecretValue"], Resource = [var.database_url_secret_arn, var.mfa_key_secret_arn] }
      ], length(var.secret_kms_key_arns) == 0 ? [] : [
      { Effect = "Allow", Action = ["kms:Decrypt"], Resource = tolist(var.secret_kms_key_arns) }
    ])
  })
}
resource "aws_ecs_cluster" "api" {
  count = local.n
  name  = "${var.prefix}-cluster"
}
resource "aws_ecs_task_definition" "api" {
  count                    = local.n
  family                   = "${var.prefix}-api"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = tostring(var.task_cpu)
  memory                   = tostring(var.task_memory)
  execution_role_arn       = aws_iam_role.execution[0].arn
  task_role_arn            = aws_iam_role.task[0].arn
  container_definitions    = jsonencode([local.container])
  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }
  volume {
    name = "temp"
  }
}
resource "aws_lb" "api" {
  lifecycle {
    prevent_destroy = true
  }
  count                      = local.n
  name                       = "${var.prefix}-api"
  internal                   = false
  load_balancer_type         = "application"
  security_groups            = [aws_security_group.edge[0].id]
  subnets                    = var.public_subnets
  enable_deletion_protection = true
  drop_invalid_header_fields = true
  depends_on                 = [terraform_data.admission]
}
resource "aws_lb_target_group" "api" {
  count       = local.n
  name        = "${var.prefix}-api"
  port        = 3302
  protocol    = "HTTP"
  target_type = "ip"
  vpc_id      = var.vpc_id
  health_check {
    path                = "/v1/ready"
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }
}
resource "aws_lb_listener" "https" {
  count             = local.n
  load_balancer_arn = aws_lb.api[0].arn
  port              = 443
  protocol          = "HTTPS"
  certificate_arn   = var.certificate_arn
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.api[0].arn
  }
}
resource "aws_ecs_service" "api" {
  lifecycle {
    prevent_destroy = true
  }
  count                              = local.n
  name                               = "${var.prefix}-api"
  cluster                            = aws_ecs_cluster.api[0].id
  task_definition                    = aws_ecs_task_definition.api[0].arn
  desired_count                      = var.desired_count
  launch_type                        = "FARGATE"
  enable_execute_command             = false
  health_check_grace_period_seconds  = 60
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200
  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }
  network_configuration {
    subnets          = var.private_app_subnets
    security_groups  = [aws_security_group.app[0].id]
    assign_public_ip = false
  }
  load_balancer {
    target_group_arn = aws_lb_target_group.api[0].arn
    container_name   = "api"
    container_port   = 3302
  }
  depends_on = [terraform_data.admission, aws_lb_listener.https, aws_iam_role_policy.execution, aws_db_instance.db]
}
