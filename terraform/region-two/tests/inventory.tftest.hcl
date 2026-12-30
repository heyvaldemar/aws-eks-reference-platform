# Three plans and nothing asserted here: ../tests/inventory.py reads each
# plan's resource addresses and compares them with inventory.json exactly, so
# that a resource too many is as much a failure as one too few.

mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = {
      names = ["us-west-2a", "us-west-2b", "us-west-2c"]
    }
  }
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "123456789012"
    }
  }
  mock_data "aws_partition" {
    defaults = {
      partition = "aws"
    }
  }
}

variables {
  domain                               = "platform.example.com"
  zone_id                              = "Z0000000000000000000"
  cluster_endpoint_public_access_cidrs = ["203.0.113.10/32"]
  admin_principal_arns                 = ["arn:aws:iam::123456789012:role/platform-validation"]
}

run "off_by_default" {
  command = plan
}

run "standing" {
  command = plan

  variables {
    second_region_enabled = true
  }
}

run "recovery" {
  command = plan

  variables {
    second_region_enabled = true
    recovery              = true
  }
}
