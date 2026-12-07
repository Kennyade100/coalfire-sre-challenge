###############################################################################
# Application Load Balancer
#
# An internet-facing ALB must sit in public subnets. The brief names only one
# internet-accessible tier (management), so the ALB nodes live there and the
# targets stay in the private application tier. See "Design decisions" in the
# README for the alternative (a dedicated public/DMZ tier) and its tradeoffs.
###############################################################################

module "alb" {
  source  = "terraform-aws-modules/alb/aws"
  version = "10.5.1"

  name               = "${local.name}-alb"
  load_balancer_type = "application"
  internal           = false

  vpc_id  = module.vpc.vpc_id
  subnets = module.vpc.public_subnets

  create_security_group = false
  security_groups       = [aws_security_group.alb.id]

  # PoC: allow `terraform destroy`. Turn on for anything long-lived.
  enable_deletion_protection = false

  # Reject requests with malformed headers (request-smuggling hardening).
  drop_invalid_header_fields = true

  # Improvement: access logs to a hardened, versioned S3 bucket (storage.tf).
  access_logs = {
    bucket  = module.logs_bucket.s3_bucket_id
    prefix  = "alb"
    enabled = true
  }

  listeners = {
    http = {
      port     = 80
      protocol = "HTTP"
      forward = {
        target_group_key = "app"
      }
    }
  }

  target_groups = {
    app = {
      name        = "${local.name}-app"
      protocol    = "HTTP"
      port        = 80
      target_type = "instance"

      # The ASG registers its own instances (traffic_source_attachments in
      # compute.tf), so the module must not try to attach a fixed target.
      create_attachment = false

      deregistration_delay = 30

      health_check = {
        enabled             = true
        path                = "/health"
        port                = "traffic-port"
        protocol            = "HTTP"
        matcher             = "200"
        interval            = 15
        timeout             = 5
        healthy_threshold   = 2
        unhealthy_threshold = 3
      }
    }
  }

  # The bucket policy that lets ELB write logs must exist before the ALB is
  # created, or the access-log setting fails validation. Referencing the bucket
  # ID alone would only order after the bucket, not after its policy.
  depends_on = [module.logs_bucket]
}
