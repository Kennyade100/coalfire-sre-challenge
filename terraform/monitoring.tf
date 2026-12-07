###############################################################################
# Monitoring and alerting (improvement)
#
# Alarms cover the failures that reach users (no healthy hosts, 5xx errors)
# and add self-healing for the one instance not in an ASG (the management
# host). All alarms notify one SNS topic.
###############################################################################

resource "aws_sns_topic" "alarms" {
  name = "${local.name}-alarms"

  # Not encrypted on purpose: CloudWatch alarms can't publish to a topic that
  # uses the AWS-managed SNS key (its key policy can't grant CloudWatch
  # access). Encrypting it would need a customer-managed KMS key; that is in
  # the improvement plan.
}

resource "aws_sns_topic_subscription" "alarm_email" {
  count = var.alarm_email == null ? 0 : 1

  topic_arn = aws_sns_topic.alarms.arn
  protocol  = "email"
  endpoint  = var.alarm_email
}

locals {
  alb_dimensions = {
    LoadBalancer = module.alb.arn_suffix
  }
  tg_dimensions = {
    LoadBalancer = module.alb.arn_suffix
    TargetGroup  = module.alb.target_groups["app"].arn_suffix
  }
  alarm_actions = [aws_sns_topic.alarms.arn]
}

# --- User-facing health --------------------------------------------------------

resource "aws_cloudwatch_metric_alarm" "healthy_hosts_low" {
  alarm_name        = "${local.name}-app-healthy-hosts-below-min"
  alarm_description = "Fewer healthy app instances behind the ALB than the ASG minimum (${var.asg_min_size}). Capacity or redundancy is degraded."

  namespace           = "AWS/ApplicationELB"
  metric_name         = "HealthyHostCount"
  dimensions          = local.tg_dimensions
  statistic           = "Minimum"
  period              = 60
  evaluation_periods  = 3
  comparison_operator = "LessThanThreshold"
  threshold           = var.asg_min_size
  # Missing data here means the ALB has no targets at all: alarm on it.
  treat_missing_data = "breaching"

  alarm_actions = local.alarm_actions
  ok_actions    = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "unhealthy_hosts" {
  alarm_name        = "${local.name}-app-unhealthy-hosts"
  alarm_description = "One or more app instances are failing ALB health checks (/health)."

  namespace           = "AWS/ApplicationELB"
  metric_name         = "UnHealthyHostCount"
  dimensions          = local.tg_dimensions
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 5
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching"

  alarm_actions = local.alarm_actions
  ok_actions    = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "alb_5xx" {
  alarm_name        = "${local.name}-alb-5xx"
  alarm_description = "ALB is returning 5xx errors (e.g. 502/503 when no target can serve the request)."

  namespace           = "AWS/ApplicationELB"
  metric_name         = "HTTPCode_ELB_5XX_Count"
  dimensions          = local.alb_dimensions
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 5
  datapoints_to_alarm = 3
  comparison_operator = "GreaterThanThreshold"
  threshold           = 10
  treat_missing_data  = "notBreaching"

  alarm_actions = local.alarm_actions
  ok_actions    = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "target_5xx" {
  alarm_name        = "${local.name}-app-target-5xx"
  alarm_description = "Apache on the app instances is returning 5xx errors."

  namespace           = "AWS/ApplicationELB"
  metric_name         = "HTTPCode_Target_5XX_Count"
  dimensions          = local.tg_dimensions
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 5
  datapoints_to_alarm = 3
  comparison_operator = "GreaterThanThreshold"
  threshold           = 10
  treat_missing_data  = "notBreaching"

  alarm_actions = local.alarm_actions
  ok_actions    = local.alarm_actions
}

# --- Capacity ------------------------------------------------------------------

resource "aws_cloudwatch_metric_alarm" "asg_at_max" {
  alarm_name        = "${local.name}-app-asg-at-max-capacity"
  alarm_description = "ASG has scaled to its maximum (${var.asg_max_size}) for 15 minutes and cannot add capacity. Investigate load or raise the max."

  namespace           = "AWS/AutoScaling"
  metric_name         = "GroupInServiceInstances"
  dimensions          = { AutoScalingGroupName = module.app_asg.autoscaling_group_name }
  statistic           = "Minimum"
  period              = 300
  evaluation_periods  = 3
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = var.asg_max_size
  treat_missing_data  = "notBreaching"

  alarm_actions = local.alarm_actions
  ok_actions    = local.alarm_actions
}

# --- Management host self-healing ----------------------------------------------

# If the underlying hardware fails (system status check), EC2 auto-recovery
# moves the instance to healthy hardware. It keeps the instance ID, private IP,
# public IP and EBS volume, so no reconfiguration is needed.
resource "aws_cloudwatch_metric_alarm" "management_system_check" {
  alarm_name        = "${local.name}-management-system-check-failed"
  alarm_description = "Management host failed its EC2 system status check; triggering automatic recovery."

  namespace           = "AWS/EC2"
  metric_name         = "StatusCheckFailed_System"
  dimensions          = { InstanceId = module.management.id }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 2
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0

  alarm_actions = concat(["arn:aws:automate:${var.aws_region}:ec2:recover"], local.alarm_actions)
  ok_actions    = local.alarm_actions
}

# An instance status check failure (OS-level: kernel panic, full disk, broken
# network config) isn't fixed by moving hosts; a reboot is the first remedy.
resource "aws_cloudwatch_metric_alarm" "management_instance_check" {
  alarm_name        = "${local.name}-management-instance-check-failed"
  alarm_description = "Management host failed its EC2 instance status check; rebooting."

  namespace           = "AWS/EC2"
  metric_name         = "StatusCheckFailed_Instance"
  dimensions          = { InstanceId = module.management.id }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 3
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0

  alarm_actions = concat(["arn:aws:automate:${var.aws_region}:ec2:reboot"], local.alarm_actions)
  ok_actions    = local.alarm_actions
}
