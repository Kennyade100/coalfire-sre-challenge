###############################################################################
# Security groups
#
# All three groups are declared here, not inside the modules that use them.
# The rules cross-reference each other (ALB -> app, management -> app), and
# keeping them in one file makes the whole traffic policy reviewable at once.
# The rules use the standalone aws_vpc_security_group_*_rule resources (one
# resource per rule) instead of inline blocks, as the AWS provider recommends.
#
#   Internet --80--> ALB --80--> App ASG
#   Operator IP --22--> Management --22--> App ASG
###############################################################################

# --- ALB ---------------------------------------------------------------------

resource "aws_security_group" "alb" {
  name_prefix = "${local.name}-alb-"
  description = "ALB: HTTP from the internet, forwards only to the app tier"
  vpc_id      = module.vpc.vpc_id

  tags = { Name = "${local.name}-alb" }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "alb_http" {
  for_each = toset(var.allowed_web_cidrs)

  security_group_id = aws_security_group.alb.id
  description       = "HTTP from allowed web clients"
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

resource "aws_vpc_security_group_egress_rule" "alb_to_app" {
  security_group_id            = aws_security_group.alb.id
  description                  = "HTTP to application instances only"
  referenced_security_group_id = aws_security_group.app.id
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
}

# --- Management host -------------------------------------------------------

resource "aws_security_group" "management" {
  name_prefix = "${local.name}-mgmt-"
  description = "Management host: SSH from a single trusted CIDR only"
  vpc_id      = module.vpc.vpc_id

  tags = { Name = "${local.name}-management" }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "management_ssh" {
  security_group_id = aws_security_group.management.id
  description       = "SSH from the trusted operator IP/network"
  cidr_ipv4         = var.management_ingress_cidr
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
}

resource "aws_vpc_security_group_egress_rule" "management_ssh_to_app" {
  security_group_id            = aws_security_group.management.id
  description                  = "SSH to application instances"
  referenced_security_group_id = aws_security_group.app.id
  ip_protocol                  = "tcp"
  from_port                    = 22
  to_port                      = 22
}

resource "aws_vpc_security_group_egress_rule" "management_https" {
  security_group_id = aws_security_group.management.id
  description       = "HTTPS for OS updates and the SSM agent"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

# --- Application ASG -------------------------------------------------------

resource "aws_security_group" "app" {
  name_prefix = "${local.name}-app-"
  description = "App tier: HTTP from ALB, SSH from management host, nothing else"
  vpc_id      = module.vpc.vpc_id

  tags = { Name = "${local.name}-app" }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "app_http_from_alb" {
  security_group_id            = aws_security_group.app.id
  description                  = "HTTP from the ALB only"
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
}

resource "aws_vpc_security_group_ingress_rule" "app_ssh_from_management" {
  security_group_id            = aws_security_group.app.id
  description                  = "SSH from the management host only"
  referenced_security_group_id = aws_security_group.management.id
  ip_protocol                  = "tcp"
  from_port                    = 22
  to_port                      = 22
}

resource "aws_vpc_security_group_egress_rule" "app_https" {
  security_group_id = aws_security_group.app.id
  description       = "HTTPS via NAT for package installs and the SSM agent"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

# --- SSH key -------------------------------------------------------------------

# The operator supplies only a public key. Terraform never generates a private
# key, because that key would end up in plaintext in the state file. To reach
# the app tier, use ProxyJump: the SSH session to the app instance is opened
# from the management host, with no private key stored on it.
resource "aws_key_pair" "operator" {
  key_name_prefix = "${local.name}-operator-"
  public_key      = var.ssh_public_key
}
