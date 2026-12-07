provider "aws" {
  region = var.aws_region

  # Every taggable resource inherits these, which makes cost allocation and
  # ownership queries trivial (`aws resourcegroupstaggingapi get-resources`).
  default_tags {
    tags = local.default_tags
  }
}
