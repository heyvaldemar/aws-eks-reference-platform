variable "second_region_enabled" {
  description = "Whether anything exists in the second region (ADR 14). false (the default): this configuration creates nothing."
  type        = bool
  default     = false
}

variable "recovery" {
  description = <<-EOT
    true only when region one is lost: adds the NAT gateway, the system nodes
    and the add-ons that need nodes. Apply it with -refresh=false: a refresh
    reads IAM, whose control plane is in us-east-1, and would also undo a deny
    added to the backup bucket by hand.
  EOT
  type        = bool
  default     = false

  validation {
    condition     = !var.recovery || var.second_region_enabled
    error_message = "recovery switches on what is already standing: set second_region_enabled too."
  }
}

variable "region" {
  description = "The second region. Only us-west-2 (ADR 14)."
  type        = string
  default     = "us-west-2"

  validation {
    condition     = var.region == "us-west-2"
    error_message = "The second region is us-west-2; region one is us-east-1 and nothing else is allowed (ADR 14)."
  }
}

variable "cluster_name" {
  description = "Name of region one's cluster. This region's cluster and every named resource take it with -b added: IAM role names are global."
  type        = string
  default     = "reference-platform"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,28}[a-z0-9]$", var.cluster_name))
    error_message = "Use 3 to 30 lowercase letters, digits and hyphens, starting with a letter: -b is added, and the result may have 32."
  }
}

variable "kubernetes_version" {
  description = "Kubernetes minor version. The same as the main configuration's: a restore into another version is a second change at the worst time."
  type        = string
  default     = "1.37"
}

variable "domain" {
  description = "The DNS name the platform serves under, the same as region one's. Required when the second region is enabled."
  type        = string
  default     = ""

  validation {
    condition     = !var.second_region_enabled || can(regex("^([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z]{2,}$", var.domain))
    error_message = "domain must be a DNS name such as platform.example.com."
  }
}

variable "zone_id" {
  description = <<-EOT
    The Route 53 hosted zone region one publishes into. Required when the
    second region is enabled: nothing here creates or reads a zone, so a plan
    needs no call to Route 53.
  EOT
  type        = string
  default     = ""

  validation {
    condition     = !var.second_region_enabled || can(regex("^Z[A-Z0-9]+$", var.zone_id))
    error_message = "zone_id is the ID of region one's hosted zone."
  }
}

variable "iam_permissions_boundary" {
  description = "A permissions boundary every IAM role this configuration creates carries. Null (the default): none."
  type        = string
  default     = null
}

variable "acme_environment" {
  description = "Which Let's Encrypt the Gateway certificate comes from: staging or production."
  type        = string
  default     = "staging"

  validation {
    condition     = contains(["staging", "production"], var.acme_environment)
    error_message = "acme_environment is staging or production."
  }
}

variable "cluster_endpoint_public_access_cidrs" {
  description = "CIDRs allowed to reach the Kubernetes API over the internet. Required when the second region is enabled; no /0. A recovery passes the address of the machine that recovers (README, Order)."
  type        = list(string)
  default     = []

  validation {
    condition = !var.second_region_enabled || (length(var.cluster_endpoint_public_access_cidrs) > 0 && alltrue([
      for c in var.cluster_endpoint_public_access_cidrs : can(cidrhost(c, 0)) && !endswith(c, "/0")
    ]))
    error_message = "List at least one CIDR, and no /0: an API server open to the whole internet is not a default this configuration offers."
  }
}

variable "admin_principal_arns" {
  description = <<-EOT
    IAM role or user ARNs given cluster-admin through EKS access entries.
    Required when the second region is enabled, and has to include whoever
    applies the recovery: nothing here asks IAM who is running it.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = !var.second_region_enabled || length(var.admin_principal_arns) > 0
    error_message = "List at least one admin: this configuration does not add the caller, and a cluster nobody can use recovers nothing."
  }
}

variable "vpc_cidr" {
  description = "CIDR block of the VPC. Each availability zone gets a /19 private and a /22 public subnet."
  type        = string
  default     = "10.42.0.0/16"
}

variable "availability_zone_count" {
  description = "How many availability zones the subnets span."
  type        = number
  default     = 3

  validation {
    condition     = var.availability_zone_count >= 2 && var.availability_zone_count <= 3
    error_message = "Use 2 or 3 zones: EKS needs at least two, and the subnet plan holds three."
  }
}

variable "system_node_instance_types" {
  description = "Instance types of the system node group. Graviton (arm64)."
  type        = list(string)
  default     = ["t4g.large"]
}

variable "system_node_count" {
  description = "Size of the system node group at recovery. While the group stands it has no nodes."
  type        = number
  default     = 2

  validation {
    condition     = var.system_node_count >= 2
    error_message = "Two or more: one system node is an outage at the first node replacement."
  }
}

variable "velero_bucket_force_destroy" {
  description = "Whether `terraform destroy` may delete the copy of the Velero bucket with backups still in it."
  type        = bool
  default     = true
}

variable "log_retention_days" {
  description = "Retention of the control-plane and VPC flow logs in CloudWatch."
  type        = number
  default     = 30
}

variable "run_id" {
  description = "Tag on every resource identifying the run that created it."
  type        = string
  default     = "manual"
}

variable "tags" {
  description = "Extra tags on every resource."
  type        = map(string)
  default     = {}
}
