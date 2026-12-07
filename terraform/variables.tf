###############################################################################
# General
###############################################################################

variable "aws_region" {
  description = "AWS region to deploy into."
  type        = string
  default     = "us-east-1"
}

variable "project" {
  description = "Short project name, used as a prefix for resource names."
  type        = string
  default     = "coalfire-sre"

  validation {
    condition     = can(regex("^[a-z0-9-]{3,20}$", var.project))
    error_message = "project must be 3-20 characters of lowercase letters, digits and hyphens."
  }
}

variable "environment" {
  description = "Environment name (e.g. poc, dev, prod)."
  type        = string
  default     = "poc"
}

###############################################################################
# Network
###############################################################################

variable "vpc_cidr" {
  description = "CIDR block for the VPC. Each tier gets /24s carved from it."
  type        = string
  default     = "10.1.0.0/16"

  validation {
    condition     = can(cidrnetmask(var.vpc_cidr)) && tonumber(split("/", var.vpc_cidr)[1]) <= 16
    error_message = "vpc_cidr must be a valid IPv4 CIDR of /16 or larger, so that /24 tier subnets fit."
  }
}

variable "availability_zones" {
  description = "Two AZs to spread subnets across. Leave empty to use the first two available AZs in the region."
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.availability_zones) == 0 || length(var.availability_zones) == 2
    error_message = "Provide exactly two availability zones, or none to auto-select."
  }
}

###############################################################################
# Access
###############################################################################

variable "management_ingress_cidr" {
  description = "The single IP (/32) or network range allowed to SSH to the management host, e.g. \"203.0.113.10/32\"."
  type        = string

  validation {
    condition     = can(cidrnetmask(var.management_ingress_cidr))
    error_message = "management_ingress_cidr must be a valid IPv4 CIDR, e.g. 203.0.113.10/32."
  }

  validation {
    condition     = var.management_ingress_cidr != "0.0.0.0/0"
    error_message = "SSH must be restricted to a specific IP or network; 0.0.0.0/0 is not allowed."
  }
}

variable "ssh_public_key" {
  description = "OpenSSH public key installed on the management host and app instances. The private key never leaves the operator's machine."
  type        = string

  validation {
    condition     = can(regex("^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) ", var.ssh_public_key))
    error_message = "ssh_public_key must be an OpenSSH public key (ssh-ed25519, ssh-rsa or ecdsa)."
  }
}

variable "allowed_web_cidrs" {
  description = "CIDRs allowed to reach the ALB on HTTP. Defaults to the whole internet, since it is a public web server."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

###############################################################################
# Compute
###############################################################################

variable "instance_type" {
  description = "Instance type for both the management host and the application ASG."
  type        = string
  default     = "t2.micro"
}

variable "asg_min_size" {
  description = "Minimum number of application instances."
  type        = number
  default     = 2
}

variable "asg_max_size" {
  description = "Maximum number of application instances."
  type        = number
  default     = 6

  validation {
    condition     = var.asg_max_size >= var.asg_min_size
    error_message = "asg_max_size must be greater than or equal to asg_min_size."
  }
}

variable "asg_desired_capacity" {
  description = "Initial desired number of application instances. Changes made later by scaling policies are not reverted by Terraform."
  type        = number
  default     = 2

  validation {
    condition     = var.asg_desired_capacity >= var.asg_min_size && var.asg_desired_capacity <= var.asg_max_size
    error_message = "asg_desired_capacity must be between asg_min_size and asg_max_size."
  }
}

variable "cpu_target_utilization" {
  description = "Average CPU % the target-tracking policy keeps the ASG at."
  type        = number
  default     = 50
}

###############################################################################
# Operations
###############################################################################

variable "alarm_email" {
  description = "Optional email subscribed to the alarm SNS topic. AWS sends a confirmation email that must be accepted."
  type        = string
  default     = null
}

variable "log_retention_days" {
  description = "Retention for CloudWatch log groups (VPC flow logs)."
  type        = number
  default     = 30
}

variable "alb_log_retention_days" {
  description = "Days before ALB access logs in S3 expire (noncurrent versions are kept for the same period again)."
  type        = number
  default     = 90
}

variable "logs_bucket_force_destroy" {
  description = "Allow `terraform destroy` to delete the log bucket even if it holds objects. Fine for a PoC; set false for anything long-lived."
  type        = bool
  default     = true
}
