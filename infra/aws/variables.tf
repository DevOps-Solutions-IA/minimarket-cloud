variable "deployment_enabled" {
  type    = bool
  default = false
}
variable "schema_admitted" {
  type    = bool
  default = false
}
variable "desired_count" {
  type    = number
  default = 0
  validation {
    condition     = var.desired_count >= 0 && var.desired_count <= 20 && floor(var.desired_count) == var.desired_count
    error_message = "Task count must be an integer from 0 to 20."
  }
}
variable "region" {
  type = string
}
variable "prefix" {
  type = string
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,19}$", var.prefix))
    error_message = "Use a 3–20 character lowercase resource prefix."
  }
}
variable "vpc_id" {
  type = string
}
variable "public_subnets" {
  type = set(string)
  validation {
    condition     = length(var.public_subnets) >= 2
    error_message = "At least two public subnets are required."
  }
}
variable "private_app_subnets" {
  type = set(string)
  validation {
    condition     = length(var.private_app_subnets) >= 2
    error_message = "At least two private application subnets are required."
  }
}
variable "private_db_subnets" {
  type = set(string)
  validation {
    condition     = length(var.private_db_subnets) >= 2
    error_message = "At least two private database subnets are required."
  }
}
variable "https_cidrs" {
  type = set(string)
  validation {
    condition     = length(var.https_cidrs) > 0 && alltrue([for c in var.https_cidrs : can(cidrnetmask(c))])
    error_message = "Explicit valid IPv4 ingress CIDRs are required."
  }
}
variable "certificate_arn" {
  type = string
}
variable "image" {
  type = string
  validation {
    condition     = can(regex("^[0-9]{12}\\.dkr\\.ecr\\.[a-z0-9-]+\\.amazonaws\\.com/[a-z0-9._/-]+@sha256:[0-9a-f]{64}$", var.image))
    error_message = "Use an ECR image pinned to a SHA-256 digest."
  }
}
variable "ecr_repository_arn" {
  type = string
}
variable "database_url_secret_arn" {
  type = string
}
variable "mfa_key_secret_arn" {
  type = string
}
variable "secret_kms_key_arns" {
  type    = set(string)
  default = []
}
variable "db_instance_class" {
  type = string
}
variable "db_engine_version" {
  type = string
  validation {
    condition     = can(regex("^16\\.[0-9]+$", var.db_engine_version))
    error_message = "Choose an available explicit PostgreSQL 16 minor version."
  }
}
variable "db_multi_az" {
  type = bool
}
variable "backup_retention_days" {
  type = number
  validation {
    condition     = var.backup_retention_days >= 7 && var.backup_retention_days <= 35 && floor(var.backup_retention_days) == var.backup_retention_days
    error_message = "Backup retention must be 7–35 days."
  }
}
variable "db_max_storage_gib" {
  type = number
  validation {
    condition     = var.db_max_storage_gib >= 20
    error_message = "Storage maximum must be at least 20 GiB."
  }
}
variable "task_cpu" {
  type = number
}
variable "task_memory" {
  type = number
}
variable "log_retention_days" {
  type = number
  validation {
    condition     = contains([7, 14, 30, 60, 90, 180, 365], var.log_retention_days)
    error_message = "Select an explicit supported log retention period."
  }
}
