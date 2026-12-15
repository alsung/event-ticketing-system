# One-time setup, applied once per AWS account and never destroyed:
#
#   - the S3 bucket that holds the cluster stack's Terraform state
#   - a monthly cost budget that emails when spend passes a threshold
#
# This stack keeps its own state locally (terraform.tfstate in this directory,
# gitignored). It is two cheap resources that rarely change, so a remote
# backend for the thing that creates the remote backend is not worth it.
#
# The budget lives here rather than in the cluster stack on purpose: the
# cluster stack is destroyed after every demo, and an alarm that is torn down
# with the thing it watches cannot warn about something left running.

terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = "eventmaster"
      ManagedBy = "terraform"
      Stack     = "bootstrap"
    }
  }
}

variable "region" {
  description = "AWS region for the state bucket. Keep it the same as the cluster stack."
  type        = string
  default     = "us-east-1"
}

variable "alert_email" {
  description = "Address that receives the budget alerts. AWS sends a confirmation mail first."
  type        = string
}

variable "monthly_budget_usd" {
  description = "Monthly spend that counts as 100% of the budget."
  type        = number
  default     = 10
}

data "aws_caller_identity" "current" {}

locals {
  # Bucket names are global across every AWS account, so the account id makes
  # the name unique without anyone having to pick one.
  state_bucket = "eventmaster-tfstate-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket" "state" {
  bucket = local.state_bucket
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id

  # A corrupted or mistakenly overwritten state file can be rolled back.
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  # State holds the generated database password and JWT secret in plain text.
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket = aws_s3_bucket.state.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  # Old versions of a few-KB file cost nothing, but there is no reason to keep
  # them forever.
  rule {
    id     = "expire-old-state-versions"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = 30
    }
  }
}

resource "aws_budgets_budget" "monthly" {
  name         = "eventmaster-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  # Early warning: half the budget is already spent.
  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 50
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.alert_email]
  }

  # The usual cause of a surprise bill here is a cluster left up overnight.
  # A forecast alert catches that trend before the money is actually spent.
  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = [var.alert_email]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.alert_email]
  }
}

output "state_bucket" {
  description = "Pass to the cluster stack as its backend bucket (the Makefile does this)."
  value       = aws_s3_bucket.state.bucket
}
