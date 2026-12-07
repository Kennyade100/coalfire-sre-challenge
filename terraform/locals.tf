data "aws_availability_zones" "available" {
  state = "available"

  # Exclude Local Zones / Wavelength zones, which don't support every service.
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

# Latest Amazon Linux 2023 (x86_64, which t2.micro requires), published by AWS
# in a public SSM parameter. This avoids a hard-coded, region-specific AMI ID.
data "aws_ssm_parameter" "al2023_ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

locals {
  name = "${var.project}-${var.environment}"

  default_tags = {
    Project     = var.project
    Environment = var.environment
    ManagedBy   = "terraform"
    Repository  = "coalfire-sre-challenge"
  }

  azs = length(var.availability_zones) > 0 ? var.availability_zones : slice(data.aws_availability_zones.available.names, 0, 2)

  # Subnet plan: three tiers, each with one /24 per AZ (6 subnets in total).
  # Tiers start on a different third octet (0, 10, 20), so the tier is
  # obvious from an IP address alone:
  #   management  10.1.0.0/24,  10.1.1.0/24   (public)
  #   application 10.1.10.0/24, 10.1.11.0/24  (private, egress via NAT)
  #   backend     10.1.20.0/24, 10.1.21.0/24  (isolated, no internet route)
  subnet_offsets = {
    management  = 0
    application = 10
    backend     = 20
  }

  subnet_cidrs = {
    for tier, offset in local.subnet_offsets :
    tier => [for i in range(length(local.azs)) : cidrsubnet(var.vpc_cidr, 8, offset + i)]
  }

  # The public AMI parameter is a plain String, so insecure_value is safe to use
  # and keeps the AMI ID readable in plan output.
  ami_id = data.aws_ssm_parameter.al2023_ami.insecure_value

  ssm_core_policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}
