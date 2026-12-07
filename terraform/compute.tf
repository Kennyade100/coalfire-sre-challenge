###############################################################################
# Management host: a single EC2 instance in the public management subnet
###############################################################################

module "management" {
  source  = "terraform-aws-modules/ec2-instance/aws"
  version = "6.4.1"

  name          = "${local.name}-management"
  ami           = local.ami_id
  instance_type = var.instance_type
  key_name      = aws_key_pair.operator.key_name

  subnet_id                   = module.vpc.public_subnets[0]
  associate_public_ip_address = true
  create_security_group       = false
  vpc_security_group_ids      = [aws_security_group.management.id]

  # Don't replace the bastion every time AWS publishes a new AMI; patch it in
  # place instead (see the runbook).
  ignore_ami_changes = true

  # Improvement: hardening. IMDSv2 only (blocks SSRF-style credential theft)
  # and an encrypted root volume.
  metadata_options = {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device = {
    type      = "gp3"
    size      = 8
    encrypted = true
  }

  # SSM Session Manager is a break-glass way in that needs no inbound port,
  # and gives a path to eventually closing SSH altogether.
  create_iam_instance_profile = true
  iam_role_name               = "${local.name}-management"
  iam_role_description        = "Management host role (SSM Session Manager)"
  iam_role_policies = {
    ssm = local.ssm_core_policy_arn
  }
}

###############################################################################
# Application tier: an Auto Scaling Group across both application subnets,
# registered with the ALB target group
###############################################################################

module "app_asg" {
  source  = "terraform-aws-modules/autoscaling/aws"
  version = "9.3.2"

  name = "${local.name}-app"

  min_size            = var.asg_min_size
  max_size            = var.asg_max_size
  desired_capacity    = var.asg_desired_capacity
  vpc_zone_identifier = module.vpc.private_subnets

  # Leave desired capacity to the scaling policy after the first apply, so a
  # later `terraform apply` doesn't reset a scaled-out group back to 2.
  ignore_desired_capacity_changes = true

  # Health is judged by the ALB (is Apache actually serving?), not just "is the
  # VM running". The grace period covers boot time plus the Apache install.
  health_check_type         = "ELB"
  health_check_grace_period = 300
  default_instance_warmup   = 120

  traffic_source_attachments = {
    alb = {
      traffic_source_identifier = module.alb.target_groups["app"].arn
      traffic_source_type       = "elbv2"
    }
  }

  # Rolling replacement whenever the launch template changes (new AMI, new
  # user data), keeping at least half the fleet in service.
  instance_refresh = {
    strategy = "Rolling"
    preferences = {
      min_healthy_percentage = 50
      instance_warmup        = 120
    }
  }

  # Launch template
  launch_template_name        = "${local.name}-app"
  launch_template_description = "Amazon Linux 2023 + Apache"
  update_default_version      = true

  image_id      = local.ami_id
  instance_type = var.instance_type
  key_name      = aws_key_pair.operator.key_name
  user_data = base64encode(templatefile("${path.module}/templates/app_user_data.sh.tftpl", {
    project     = var.project
    environment = var.environment
  }))

  security_groups = [aws_security_group.app.id]

  # Improvement: hardening (same as the management host).
  metadata_options = {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  block_device_mappings = [
    {
      device_name = "/dev/xvda"
      ebs = {
        volume_size           = 8
        volume_type           = "gp3"
        encrypted             = true
        delete_on_termination = true
      }
    }
  ]

  create_iam_instance_profile = true
  iam_role_name               = "${local.name}-app"
  iam_role_description        = "App instance role (SSM Session Manager)"
  iam_role_policies = {
    ssm = local.ssm_core_policy_arn
  }

  # Improvement: scale on demand between min and max. Without a policy the
  # 2-6 range is never used.
  scaling_policies = {
    cpu-target-tracking = {
      policy_type               = "TargetTrackingScaling"
      estimated_instance_warmup = 120
      target_tracking_configuration = {
        predefined_metric_specification = {
          predefined_metric_type = "ASGAverageCPUUtilization"
        }
        target_value = var.cpu_target_utilization
      }
    }
  }

  # Group-level metrics in CloudWatch (free at 1-minute granularity).
  enabled_metrics = [
    "GroupDesiredCapacity",
    "GroupInServiceInstances",
    "GroupPendingInstances",
    "GroupTerminatingInstances",
    "GroupTotalInstances",
  ]

  # Provider default_tags don't reach instances launched by an ASG, so tag
  # them (and their volumes) explicitly at launch.
  tag_specifications = [
    {
      resource_type = "instance"
      tags          = merge(local.default_tags, { Tier = "application" })
    },
    {
      resource_type = "volume"
      tags          = merge(local.default_tags, { Name = "${local.name}-app" })
    }
  ]
}
