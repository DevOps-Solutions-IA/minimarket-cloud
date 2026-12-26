output "load_balancer_dns" {
  value = try(aws_lb.api[0].dns_name, null)
}
output "database_endpoint" {
  value = try(aws_db_instance.db[0].endpoint, null)
}
output "database_master_secret_arn" {
  value     = try(aws_db_instance.db[0].master_user_secret[0].secret_arn, null)
  sensitive = true
}
