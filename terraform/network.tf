###############################################################################
# VPC, subnets, routing
#
# Tier -> module subnet type:
#   management  -> public_subnets   (route to IGW; reachable from the internet)
#   application -> private_subnets  (default route to a NAT gateway, egress only)
#   backend     -> intra_subnets    (no route outside the VPC at all)
###############################################################################

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.9.0"

  name = local.name
  cidr = var.vpc_cidr
  azs  = local.azs

  public_subnets       = local.subnet_cidrs.management
  public_subnet_suffix = "management"
  public_subnet_tags   = { Tier = "management" }

  private_subnets       = local.subnet_cidrs.application
  private_subnet_suffix = "application"
  private_subnet_tags   = { Tier = "application" }

  intra_subnets       = local.subnet_cidrs.backend
  intra_subnet_suffix = "backend"
  intra_subnet_tags   = { Tier = "backend" }

  # Instances in the public subnet only get a public IP when they ask for one
  # (the management host does). Nothing gets one by accident.
  map_public_ip_on_launch = false

  # Application instances need outbound internet to install Apache and reach
  # SSM. One NAT gateway is a deliberate cost/availability tradeoff for a PoC;
  # see the README improvement plan (one NAT per AZ for production).
  enable_nat_gateway     = true
  single_nat_gateway     = true
  one_nat_gateway_per_az = false

  enable_dns_hostnames = true
  enable_dns_support   = true

  # Take over the default SG and NACL and strip all rules from the default SG,
  # so nothing can be placed into a permissive default by mistake (CIS 5.4).
  manage_default_security_group  = true
  default_security_group_ingress = []
  default_security_group_egress  = []
  manage_default_network_acl     = true

  # Improvement: VPC flow logs to CloudWatch for network forensics.
  enable_flow_log                                 = true
  create_flow_log_cloudwatch_log_group            = true
  create_flow_log_cloudwatch_iam_role             = true
  flow_log_traffic_type                           = "ALL"
  flow_log_max_aggregation_interval               = 60
  flow_log_cloudwatch_log_group_retention_in_days = var.log_retention_days
}
