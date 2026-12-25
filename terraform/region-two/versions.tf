terraform {
  # The same floor as the main configuration: 1.10 for S3-native state locking
  # and mock providers. The variable validations here read other variables,
  # which 1.9 brought.
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.68"
    }
  }

  # This state belongs in region two (ADR 14): a recovery cannot read a bucket
  # in the region it lost. State is local by default, as in the main
  # configuration; a run supplies an S3 backend in region two:
  #
  #   terraform init -backend-config="bucket=<state bucket in region two>" \
  #     -backend-config="key=runs/<run id>.tfstate" \
  #     -backend-config="region=us-west-2" -backend-config="use_lockfile=true"
}

provider "aws" {
  region = var.region

  default_tags {
    tags = merge(var.tags, {
      "platform.heyvaldemar.com/project" = "aws-eks-reference-platform"
      "platform.heyvaldemar.com/cluster" = local.name
      "run-id"                           = var.run_id
      "managed-by"                       = "terraform"
    })
  }
}
