# What the EKS configuration promises, checked on a plan against a mocked AWS
# provider: no account, no credentials, no cost. tests/plant_violations.py
# breaks each promise on a copy of the configuration and fails if this test
# stays green.

mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = {
      names = ["us-east-1a", "us-east-1b", "us-east-1c"]
    }
  }
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "123456789012"
      arn        = "arn:aws:sts::123456789012:assumed-role/platform-admin/session"
    }
  }
  mock_data "aws_partition" {
    defaults = {
      partition = "aws"
    }
  }
  mock_data "aws_iam_session_context" {
    defaults = {
      issuer_arn = "arn:aws:iam::123456789012:role/platform-admin"
    }
  }
}

# Policies embed ARNs AWS only assigns at apply time; fixed values, used
# during plan, make the policy text known so the runs below can read it.
override_resource {
  target          = aws_kms_key.data
  override_during = plan
  values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/00000000-0000-0000-0000-000000000000" }
}
override_resource {
  target          = aws_route53_zone.this
  override_during = plan
  values          = { arn = "arn:aws:route53:::hostedzone/Z0000000000000000000" }
}
override_resource {
  target          = aws_s3_bucket.velero
  override_during = plan
  values          = { arn = "arn:aws:s3:::reference-platform-velero-123456789012" }
}
override_resource {
  target          = aws_iam_role.karpenter_node
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:role/reference-platform-karpenter-node" }
}
override_resource {
  target          = aws_sqs_queue.karpenter_interruption
  override_during = plan
  values          = { arn = "arn:aws:sqs:us-east-1:123456789012:reference-platform-karpenter" }
}

variables {
  domain                               = "platform.example.com"
  cluster_endpoint_public_access_cidrs = ["203.0.113.10/32"]
}

run "control_plane" {
  command = plan

  assert {
    condition     = aws_eks_cluster.this.version == "1.37"
    error_message = "the cluster runs Kubernetes 1.37"
  }
  assert {
    condition     = aws_eks_cluster.this.access_config[0].authentication_mode == "API"
    error_message = "access is managed with access entries only (authentication_mode API)"
  }
  assert {
    condition     = aws_eks_cluster.this.access_config[0].bootstrap_cluster_creator_admin_permissions == false
    error_message = "the creator gets no implicit admin; admins are listed access entries"
  }
  assert {
    condition     = contains(aws_eks_cluster.this.encryption_config[0].resources, "secrets")
    error_message = "Kubernetes Secrets are envelope-encrypted with KMS"
  }
  assert {
    condition     = contains(aws_eks_cluster.this.enabled_cluster_log_types, "audit")
    error_message = "the audit log is on"
  }
  assert {
    condition     = aws_eks_cluster.this.upgrade_policy[0].support_type == "STANDARD"
    error_message = "standard support only: no silent move to extended support pricing"
  }
  assert {
    condition     = !contains(aws_eks_cluster.this.vpc_config[0].public_access_cidrs, "0.0.0.0/0")
    error_message = "the public API endpoint is not open to the whole internet"
  }
  assert {
    condition     = aws_eks_cluster.this.vpc_config[0].endpoint_private_access
    error_message = "nodes reach the API privately"
  }
  assert {
    condition = (
      aws_eks_access_entry.admin["arn:aws:iam::123456789012:role/platform-admin"].principal_arn == "arn:aws:iam::123456789012:role/platform-admin" &&
      aws_eks_access_policy_association.admin["arn:aws:iam::123456789012:role/platform-admin"].principal_arn == "arn:aws:iam::123456789012:role/platform-admin"
    )
    error_message = "the role running Terraform (not its STS session) gets an access entry and the admin policy"
  }
}

run "keys_and_logs" {
  command = plan

  assert {
    condition     = aws_kms_key.eks.enable_key_rotation && aws_kms_key.logs.enable_key_rotation && aws_kms_key.data.enable_key_rotation
    error_message = "every KMS key rotates"
  }
  assert {
    condition     = aws_flow_log.this.traffic_type == "ALL"
    error_message = "flow logs record accepted and rejected traffic"
  }
  assert {
    condition     = aws_cloudwatch_log_group.cluster.retention_in_days > 0 && aws_cloudwatch_log_group.flow_logs.retention_in_days > 0
    error_message = "log groups have a retention, not forever"
  }
}

run "nodes" {
  command = plan

  assert {
    condition     = aws_launch_template.system.metadata_options[0].http_tokens == "required"
    error_message = "IMDSv2 only on system nodes"
  }
  assert {
    condition     = aws_launch_template.system.metadata_options[0].http_put_response_hop_limit == 1
    error_message = "pods cannot reach the instance metadata service (hop limit 1)"
  }
  assert {
    condition     = aws_launch_template.system.block_device_mappings[0].ebs[0].encrypted == "true"
    error_message = "node root volumes are encrypted"
  }
  assert {
    condition     = length(aws_eks_node_group.system.remote_access) == 0
    error_message = "no SSH access to nodes; SSM instead"
  }
  assert {
    condition     = aws_eks_node_group.system.ami_type == "AL2023_ARM_64_STANDARD"
    error_message = "system nodes run Amazon Linux 2023 on Graviton"
  }
  assert {
    condition     = alltrue([for s in aws_subnet.public : !s.map_public_ip_on_launch]) && alltrue([for s in aws_subnet.private : !s.map_public_ip_on_launch])
    error_message = "no subnet hands out public IPs"
  }
  assert {
    condition     = jsondecode(aws_eks_addon.before_nodes["vpc-cni"].configuration_values).enableNetworkPolicy == "true"
    error_message = "the VPC CNI enforces NetworkPolicies"
  }
}

run "controller_identities" {
  command = plan

  assert {
    condition = {
      for k, v in aws_eks_pod_identity_association.controller : k => "${v.namespace}/${v.service_account}"
      } == {
      "aws-load-balancer-controller" = "kube-system/aws-load-balancer-controller"
      "cert-manager"                 = "cert-manager/cert-manager"
      "external-dns"                 = "external-dns/external-dns"
      "external-secrets"             = "external-secrets/external-secrets"
      "karpenter"                    = "karpenter/karpenter"
      "velero"                       = "velero/velero"
    }
    error_message = "each controller's Pod Identity matches the namespace and service account its values file sets"
  }
  assert {
    condition     = strcontains(local.controllers["external-secrets"].policy, ":secret:demo/*")
    error_message = "External Secrets reads only under demo/"
  }
  assert {
    condition     = strcontains(local.controllers["cert-manager"].policy, "_acme-challenge.*")
    error_message = "cert-manager may only write ACME challenge records"
  }
}

run "backups" {
  command = plan

  assert {
    condition = (
      aws_s3_bucket_public_access_block.velero.block_public_acls &&
      aws_s3_bucket_public_access_block.velero.block_public_policy &&
      aws_s3_bucket_public_access_block.velero.ignore_public_acls &&
      aws_s3_bucket_public_access_block.velero.restrict_public_buckets
    )
    error_message = "the backup bucket can never be public"
  }
  assert {
    condition     = aws_s3_bucket_versioning.velero.versioning_configuration[0].status == "Enabled"
    error_message = "backup objects are versioned"
  }
  assert {
    condition     = one([for r in aws_s3_bucket_server_side_encryption_configuration.velero.rule : one(r.apply_server_side_encryption_by_default).sse_algorithm]) == "aws:kms"
    error_message = "backups are encrypted with the platform's KMS key"
  }
  assert {
    condition     = strcontains(aws_s3_bucket_policy.velero.policy, "aws:SecureTransport")
    error_message = "the backup bucket refuses plain HTTP"
  }
  assert {
    condition     = aws_sqs_queue.karpenter_interruption.sqs_managed_sse_enabled
    error_message = "the interruption queue is encrypted"
  }
  assert {
    condition = jsonencode([
      for s in jsondecode(aws_sqs_queue_policy.karpenter_interruption.policy).Statement : s.Principal if s.Effect == "Allow"
    ]) == jsonencode([{ Service = "events.amazonaws.com" }])
    error_message = "something other than EventBridge may send to the interruption queue"
  }
  assert {
    condition = toset(try(flatten([jsondecode(aws_sqs_queue_policy.karpenter_interruption.policy).Statement[0].Condition.ArnEquals["aws:SourceArn"]]), [])) == toset([
      for r in aws_cloudwatch_event_rule.karpenter : "arn:aws:events:us-east-1:123456789012:rule/${r.name}"
    ])
    error_message = "the interruption queue does not take messages from exactly this cluster's EventBridge rules"
  }
}

run "refuses_an_api_open_to_the_internet" {
  command = plan

  variables {
    cluster_endpoint_public_access_cidrs = ["0.0.0.0/0"]
  }

  expect_failures = [var.cluster_endpoint_public_access_cidrs]
}

# A validation run (ADR 10) passes the persistent zone from
# terraform/bootstrap-aws: nothing is created, the controllers are confined
# to that zone, and a zone for another domain is refused.
run "existing_zone" {
  command = plan

  variables {
    zone_id = "Z0EXISTING00000000000"
  }

  override_data {
    target = data.aws_route53_zone.existing
    values = {
      name         = "platform.example.com."
      arn          = "arn:aws:route53:::hostedzone/Z0EXISTING00000000000"
      name_servers = ["ns-1.example.net"]
    }
  }

  assert {
    condition     = length(aws_route53_zone.this) == 0
    error_message = "with zone_id set, no zone is created"
  }
  assert {
    condition     = strcontains(aws_iam_role_policy.controller["external-dns"].policy, "Z0EXISTING00000000000")
    error_message = "ExternalDNS may write only to the existing zone"
  }
  assert {
    condition     = strcontains(aws_iam_role_policy.controller["cert-manager"].policy, "Z0EXISTING00000000000")
    error_message = "cert-manager may answer challenges only in the existing zone"
  }
}

run "existing_zone_for_another_domain" {
  command = plan

  variables {
    zone_id = "Z0OTHER0000000000000"
  }

  override_data {
    target = data.aws_route53_zone.existing
    values = {
      name = "other.example.org."
      arn  = "arn:aws:route53:::hostedzone/Z0OTHER0000000000000"
    }
  }

  expect_failures = [data.aws_route53_zone.existing]
}

# A validation run passes the bootstrap's permissions boundary; every role
# this configuration creates must carry it, or the run's role could not
# create it (and a role without it would be a way around the guardrails).
run "permissions_boundary" {
  command = plan

  variables {
    iam_permissions_boundary = "arn:aws:iam::123456789012:policy/platform-validation-boundary"
  }

  assert {
    condition = alltrue([
      for r in concat(
        [aws_iam_role.cluster, aws_iam_role.node, aws_iam_role.karpenter_node, aws_iam_role.flow_logs, aws_iam_role.vpc_cni, aws_iam_role.ebs_csi],
        values(aws_iam_role.controller)
      ) : r.permissions_boundary == "arn:aws:iam::123456789012:policy/platform-validation-boundary"
    ])
    error_message = "every IAM role the configuration creates carries the permissions boundary"
  }
}

# A run names its cluster reference-platform-<run id>, and AWS limits names:
# 64 characters for an IAM role or an EventBridge rule, 63 for a node group,
# 80 for a queue. The first real run failed on a rule name of 73. Every named
# resource is checked here with the longest cluster name the variable allows.
run "names_fit_the_longest_cluster_name" {
  command = plan

  variables {
    cluster_name = "reference-platform-9999999999999"
  }

  assert {
    condition     = length(var.cluster_name) == 32
    error_message = "the test uses the longest cluster name the variable allows"
  }
  assert {
    condition     = alltrue([for r in aws_cloudwatch_event_rule.karpenter : length(r.name) <= 64])
    error_message = "an EventBridge rule name is longer than 64 characters"
  }
  assert {
    condition = alltrue([for n in concat(
      [for r in aws_iam_role.controller : r.name],
      [aws_iam_role.cluster.name, aws_iam_role.node.name, aws_iam_role.karpenter_node.name,
      aws_iam_role.vpc_cni.name, aws_iam_role.ebs_csi.name, aws_iam_role.flow_logs.name],
    ) : length(n) <= 64])
    error_message = "an IAM role name is longer than 64 characters"
  }
  assert {
    condition     = length(aws_eks_node_group.system.node_group_name) <= 63
    error_message = "the node group name is longer than 63 characters"
  }
  assert {
    condition     = length(aws_sqs_queue.karpenter_interruption.name) <= 80
    error_message = "the interruption queue name is longer than 80 characters"
  }
}

# metrics-server's default EKS build for 1.37 breaks the cluster's OpenAPI
# for protobuf clients, Argo CD among them; eksbuild.13 carries the fix
# (terraform/addons.tf).
run "metrics_server_on_a_build_without_the_openapi_regression" {
  command = plan

  # With no version in the configuration EKS picks one, which a plan cannot
  # know. A stand-in lets the assertion answer instead of stopping the run.
  override_resource {
    target          = aws_eks_addon.after_nodes
    override_during = plan
    values          = { addon_version = "the-default-eks-picks" }
  }

  assert {
    condition     = aws_eks_addon.after_nodes["metrics-server"].addon_version == "v0.9.0-eksbuild.13"
    error_message = "metrics-server must stay on v0.9.0-eksbuild.13, the build with the kube-openapi fix, not the default"
  }
}

# The copies for a second region (ADR 14) exist only when var.second_region is
# set; the second region itself is terraform/region-two and its own tests.
run "no_second_region_unless_asked" {
  command = plan

  assert {
    condition     = length(aws_iam_role.replication) == 0 && length(aws_iam_role_policy.replication) == 0 && length(aws_s3_bucket_replication_configuration.velero) == 0
    error_message = "without second_region nothing replicates"
  }
  assert {
    condition     = length(aws_secretsmanager_secret.demo_message.replica) == 0
    error_message = "without second_region the secret has no replica"
  }
}

run "copies_for_a_second_region" {
  command = plan

  variables {
    iam_permissions_boundary = "arn:aws:iam::123456789012:policy/platform-validation-boundary"
    second_region = {
      region            = "us-west-2"
      velero_bucket_arn = "arn:aws:s3:::reference-platform-b-velero-123456789012"
      data_kms_key_arn  = "arn:aws:kms:us-west-2:123456789012:key/11111111-1111-1111-1111-111111111111"
    }
  }

  assert {
    condition     = aws_s3_bucket_replication_configuration.velero[0].rule[0].status == "Enabled" && aws_s3_bucket_replication_configuration.velero[0].rule[0].destination[0].bucket == "arn:aws:s3:::reference-platform-b-velero-123456789012"
    error_message = "the backup bucket replicates to the second region's bucket"
  }
  assert {
    condition     = aws_s3_bucket_replication_configuration.velero[0].rule[0].source_selection_criteria[0].sse_kms_encrypted_objects[0].status == "Enabled"
    error_message = "the rule selects objects encrypted with KMS; S3 skips them otherwise, and every backup object is one"
  }
  assert {
    condition     = aws_s3_bucket_replication_configuration.velero[0].rule[0].destination[0].encryption_configuration[0].replica_kms_key_id == "arn:aws:kms:us-west-2:123456789012:key/11111111-1111-1111-1111-111111111111"
    error_message = "replicas are encrypted with the second region's key"
  }
  assert {
    condition     = aws_s3_bucket_replication_configuration.velero[0].rule[0].destination[0].replication_time[0].status == "Enabled" && aws_s3_bucket_replication_configuration.velero[0].rule[0].destination[0].metrics[0].status == "Enabled"
    error_message = "Replication Time Control and its metrics are on"
  }
  assert {
    condition     = [for r in aws_secretsmanager_secret.demo_message.replica : [r.region, r.kms_key_id]] == [["us-west-2", "arn:aws:kms:us-west-2:123456789012:key/11111111-1111-1111-1111-111111111111"]]
    error_message = "the secret has a replica in the second region under its key"
  }
  assert {
    condition     = aws_iam_role.replication[0].permissions_boundary == "arn:aws:iam::123456789012:policy/platform-validation-boundary"
    error_message = "the replication role carries the permissions boundary like every other role"
  }
  assert {
    condition     = !strcontains(aws_iam_role_policy.replication[0].policy, "\"*\"") && !strcontains(aws_iam_role_policy.replication[0].policy, "s3:GetObject\"")
    error_message = "the replication role names its buckets and keys, and reads no replica"
  }
  assert {
    condition     = toset(flatten([for s in jsondecode(aws_iam_role_policy.replication[0].policy).Statement : s.Action if s.Resource == "arn:aws:kms:us-west-2:123456789012:key/11111111-1111-1111-1111-111111111111"])) == toset(["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey"])
    error_message = "on the second region's key the role encrypts replicas and decrypts the bucket key, which S3 asks for when the buckets use one"
  }
}

run "refuses_a_third_region_for_the_copy" {
  command = plan

  variables {
    second_region = {
      region            = "eu-west-1"
      velero_bucket_arn = "arn:aws:s3:::elsewhere"
      data_kms_key_arn  = "arn:aws:kms:eu-west-1:123456789012:key/11111111-1111-1111-1111-111111111111"
    }
  }

  expect_failures = [var.second_region]
}

run "refuses_a_second_region_from_another_first_one" {
  command = plan

  variables {
    region = "eu-central-1"
    second_region = {
      region            = "us-west-2"
      velero_bucket_arn = "arn:aws:s3:::reference-platform-b-velero-123456789012"
      data_kms_key_arn  = "arn:aws:kms:us-west-2:123456789012:key/11111111-1111-1111-1111-111111111111"
    }
  }

  expect_failures = [var.second_region]
}

run "refuses_a_copy_key_outside_the_second_region" {
  command = plan

  variables {
    second_region = {
      region            = "us-west-2"
      velero_bucket_arn = "arn:aws:s3:::reference-platform-b-velero-123456789012"
      data_kms_key_arn  = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
    }
  }

  expect_failures = [var.second_region]
}
