terraform {
  # 1.9+ for cross-variable validation; `terraform test` mock providers need 1.7+.
  required_version = ">= 1.9.0"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # autoscaling module v9 requires >= 6.56; stay on the 6.x major.
      version = ">= 6.56, < 7.0"
    }
  }

  # Local state is used for this proof of concept so it can be deployed with
  # nothing but credentials. For a shared environment, use a remote backend
  # (S3 with native locking), e.g.:
  #
  # backend "s3" {
  #   bucket       = "<state-bucket>"
  #   key          = "coalfire-sre/poc/terraform.tfstate"
  #   region       = "us-east-1"
  #   encrypt      = true
  #   use_lockfile = true
  # }
}
