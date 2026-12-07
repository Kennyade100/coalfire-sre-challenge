###############################################################################
# Network
###############################################################################

output "vpc_id" {
  description = "VPC ID."
  value       = module.vpc.vpc_id
}

output "vpc_cidr_block" {
  description = "VPC CIDR block."
  value       = module.vpc.vpc_cidr_block
}

output "availability_zones" {
  description = "AZs the subnets are spread across."
  value       = local.azs
}

output "subnet_ids" {
  description = "Subnet IDs per tier."
  value = {
    management  = module.vpc.public_subnets
    application = module.vpc.private_subnets
    backend     = module.vpc.intra_subnets
  }
}

output "subnet_cidrs" {
  description = "Subnet CIDRs per tier."
  value       = local.subnet_cidrs
}

###############################################################################
# Access
###############################################################################

output "alb_dns_name" {
  description = "Public DNS name of the ALB."
  value       = module.alb.dns_name
}

output "alb_url" {
  description = "URL of the web application."
  value       = "http://${module.alb.dns_name}"
}

output "management_public_ip" {
  description = "Public IP of the management host."
  value       = module.management.public_ip
}

output "management_ssh_command" {
  description = "SSH to the management host (use the private key matching ssh_public_key)."
  value       = "ssh ec2-user@${module.management.public_ip}"
}

output "app_ssh_command_template" {
  description = "SSH to an app instance through the management host. Replace <APP_PRIVATE_IP> (see scripts/list-app-instances.sh)."
  value       = "ssh -J ec2-user@${module.management.public_ip} ec2-user@<APP_PRIVATE_IP>"
}

###############################################################################
# Compute / operations
###############################################################################

output "management_instance_id" {
  description = "Instance ID of the management host."
  value       = module.management.id
}

output "asg_name" {
  description = "Name of the application Auto Scaling Group."
  value       = module.app_asg.autoscaling_group_name
}

output "ami_id" {
  description = "Amazon Linux 2023 AMI used for both management and app instances."
  value       = local.ami_id
}

output "alb_logs_bucket" {
  description = "S3 bucket receiving ALB access logs."
  value       = module.logs_bucket.s3_bucket_id
}

output "alarm_topic_arn" {
  description = "SNS topic that receives all CloudWatch alarms."
  value       = aws_sns_topic.alarms.arn
}

output "security_group_ids" {
  description = "Security group IDs."
  value = {
    alb        = aws_security_group.alb.id
    management = aws_security_group.management.id
    app        = aws_security_group.app.id
  }
}
