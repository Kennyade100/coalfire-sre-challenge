###############################################################################
# S3: ALB access log bucket (improvement)
#
# Gives the environment its only stateful data store, which the runbook's
# "restore a deleted bucket" scenario is written against. Controls:
#   - all public access blocked, ACLs disabled (BucketOwnerEnforced)
#   - default encryption (SSE-S3; ALB log delivery does not support SSE-KMS)
#   - versioning, so overwritten or deleted objects can be recovered
#   - bucket policy: deny any non-TLS request; allow only ELB log delivery
#   - lifecycle: expire logs and old versions after the retention period
###############################################################################

module "logs_bucket" {
  source  = "terraform-aws-modules/s3-bucket/aws"
  version = "5.18.0"

  # Bucket names are global; a prefix plus random suffix avoids collisions.
  bucket_prefix = "${local.name}-alb-logs-"
  force_destroy = var.logs_bucket_force_destroy

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true

  control_object_ownership = true
  object_ownership         = "BucketOwnerEnforced"

  versioning = {
    enabled = true
  }

  server_side_encryption_configuration = {
    rule = {
      apply_server_side_encryption_by_default = {
        sse_algorithm = "AES256"
      }
    }
  }

  attach_elb_log_delivery_policy        = true
  attach_lb_log_delivery_policy         = true
  attach_deny_insecure_transport_policy = true
  attach_require_latest_tls_policy      = true

  lifecycle_rule = [
    {
      id                                     = "alb-logs-retention"
      enabled                                = true
      filter                                 = { prefix = "alb/" }
      abort_incomplete_multipart_upload_days = 7

      # No STANDARD_IA transition on purpose: ALB log objects are small (one
      # every 5 minutes per node) and IA bills every object as at least 128 KB,
      # so moving them would cost more, not less.

      expiration = {
        days = var.alb_log_retention_days
      }

      noncurrent_version_expiration = {
        noncurrent_days = var.alb_log_retention_days
      }
    }
  ]
}
