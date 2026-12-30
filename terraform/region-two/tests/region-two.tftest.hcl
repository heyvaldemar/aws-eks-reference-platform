# What the second region promises (ADR 14), checked on a plan against a mocked
# AWS provider: no account, no credentials, no cost. What exactly is planned
# when it is off, standing and recovering is checked by tests/inventory.json
# (../tests/inventory.py); ../tests/plant_violations.py breaks each promise on
# a copy and fails if both stay green.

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

# Policies embed ARNs AWS only assigns at apply time; fixed values make the
# policy text known so the runs below can read it.
override_resource {
  target          = aws_kms_key.data
  override_during = plan
  values          = { arn = "arn:aws:kms:us-west-2:123456789012:key/11111111-1111-1111-1111-111111111111" }
}
override_resource {
  target          = aws_s3_bucket.velero
  override_during = plan
  values          = { arn = "arn:aws:s3:::reference-platform-b-velero-123456789012" }
}
override_resource {
  target          = aws_iam_role.karpenter_node
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:role/reference-platform-b-karpenter-node" }
}
override_resource {
  target          = aws_sqs_queue.karpenter_interruption
  override_during = plan
  values          = { arn = "arn:aws:sqs:us-west-2:123456789012:reference-platform-b-karpenter" }
}

# Nothing here turns the second region on: the runs that want it say so.
variables {
  domain                               = "platform.example.com"
  zone_id                              = "Z0000000000000000000"
  cluster_endpoint_public_access_cidrs = ["203.0.113.10/32"]
  admin_principal_arns                 = ["arn:aws:iam::123456789012:role/platform-validation"]
}

run "off_by_default" {
  command = plan

  assert {
    condition     = length(aws_vpc.this) == 0 && length(aws_eks_cluster.this) == 0 && length(aws_s3_bucket.velero) == 0 && length(aws_iam_role.controller) == 0
    error_message = "without second_region_enabled there is no second region"
  }
}

run "standing_waits_with_no_node_and_no_nat" {
  command = plan

  variables {
    second_region_enabled = true
  }

  assert {
    condition = (
      aws_eks_node_group.system[0].scaling_config[0].desired_size == 0 &&
      aws_eks_node_group.system[0].scaling_config[0].min_size == 0 &&
      aws_eks_node_group.system[0].scaling_config[0].max_size == 2
    )
    error_message = "the system node group stands at size zero, with room for two"
  }
  assert {
    condition     = length(aws_nat_gateway.this) == 0 && length(aws_eip.nat) == 0 && length(aws_route.private_nat) == 0
    error_message = "no NAT gateway while standing: it is billed by the hour"
  }
  assert {
    condition     = output.second_region.region == "us-west-2"
    error_message = "the second region is us-west-2"
  }
}

run "standing_keeps_the_properties_of_region_one" {
  command = plan

  variables {
    second_region_enabled = true
  }

  assert {
    condition = (
      aws_eks_cluster.this[0].access_config[0].authentication_mode == "API" &&
      aws_eks_cluster.this[0].access_config[0].bootstrap_cluster_creator_admin_permissions == false &&
      contains(aws_eks_cluster.this[0].encryption_config[0].resources, "secrets") &&
      contains(aws_eks_cluster.this[0].enabled_cluster_log_types, "audit") &&
      aws_eks_cluster.this[0].upgrade_policy[0].support_type == "STANDARD" &&
      aws_eks_cluster.this[0].vpc_config[0].endpoint_private_access
    )
    error_message = "the control plane is built like region one's: access entries only, encrypted secrets, audit log, standard support, private endpoint"
  }
  assert {
    condition     = aws_eks_cluster.this[0].name == "reference-platform-b"
    error_message = "the cluster is named after region one's with -b: IAM role names are global"
  }
  assert {
    condition     = aws_kms_key.eks[0].enable_key_rotation && aws_kms_key.logs[0].enable_key_rotation && aws_kms_key.data[0].enable_key_rotation
    error_message = "every KMS key rotates"
  }
  assert {
    condition     = aws_flow_log.this[0].traffic_type == "ALL"
    error_message = "flow logs record accepted and rejected traffic"
  }
  assert {
    condition = (
      aws_launch_template.system[0].metadata_options[0].http_tokens == "required" &&
      aws_launch_template.system[0].metadata_options[0].http_put_response_hop_limit == 1 &&
      aws_launch_template.system[0].block_device_mappings[0].ebs[0].encrypted == "true"
    )
    error_message = "IMDSv2 with a hop limit of 1 and encrypted root volumes on system nodes"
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

run "the_copy_of_the_backups_has_every_control_of_the_first" {
  command = plan

  variables {
    second_region_enabled = true
  }

  assert {
    condition = (
      aws_s3_bucket_public_access_block.velero[0].block_public_acls &&
      aws_s3_bucket_public_access_block.velero[0].block_public_policy &&
      aws_s3_bucket_public_access_block.velero[0].ignore_public_acls &&
      aws_s3_bucket_public_access_block.velero[0].restrict_public_buckets
    )
    error_message = "the second bucket can never be public"
  }
  assert {
    condition     = aws_s3_bucket_versioning.velero[0].versioning_configuration[0].status == "Enabled"
    error_message = "replication needs versioning on the destination"
  }
  assert {
    condition     = one([for r in aws_s3_bucket_server_side_encryption_configuration.velero[0].rule : one(r.apply_server_side_encryption_by_default).sse_algorithm]) == "aws:kms"
    error_message = "the copy is encrypted with this region's KMS key"
  }
  assert {
    condition     = strcontains(aws_s3_bucket_policy.velero[0].policy, "aws:SecureTransport")
    error_message = "the second bucket refuses plain HTTP"
  }
  assert {
    condition     = aws_sqs_queue.karpenter_interruption[0].sqs_managed_sse_enabled
    error_message = "the interruption queue is encrypted"
  }
  assert {
    condition = jsonencode([
      for s in jsondecode(aws_sqs_queue_policy.karpenter_interruption[0].policy).Statement : s.Principal if s.Effect == "Allow"
    ]) == jsonencode([{ Service = "events.amazonaws.com" }])
    error_message = "something other than EventBridge may send to the interruption queue"
  }
  assert {
    condition = toset(try(flatten([jsondecode(aws_sqs_queue_policy.karpenter_interruption[0].policy).Statement[0].Condition.ArnEquals["aws:SourceArn"]]), [])) == toset([
      for r in aws_cloudwatch_event_rule.karpenter : "arn:aws:events:us-west-2:123456789012:rule/${r.name}"
    ])
    error_message = "the interruption queue does not take messages from exactly this cluster's EventBridge rules"
  }
  assert {
    condition     = one(aws_iam_instance_profile.karpenter_node[*].name) == "reference-platform-b-karpenter-node" && one(aws_iam_instance_profile.karpenter_node[*].role) == aws_iam_role.karpenter_node[0].name && output.karpenter_instance_profile == one(aws_iam_instance_profile.karpenter_node[*].name)
    error_message = "Karpenter is handed a profile that stands before the loss, holding the node role, so launching a node needs no IAM call"
  }
}

run "controllers_are_bound_before_the_loss" {
  command = plan

  variables {
    second_region_enabled = true
  }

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
    error_message = "the same namespaces and service accounts as region one (terraform/pod_identity.tf)"
  }
  assert {
    condition     = "${aws_eks_pod_identity_association.ebs_csi[0].namespace}/${aws_eks_pod_identity_association.ebs_csi[0].service_account}" == "kube-system/ebs-csi-controller-sa"
    error_message = "the EBS CSI driver's identity stands on its own, so recovery passes it no role"
  }
  assert {
    condition     = strcontains(local.controllers["external-secrets"].policy, "arn:aws:secretsmanager:us-west-2:123456789012:secret:demo/*")
    error_message = "External Secrets reads only demo/ and only in the second region"
  }
  assert {
    condition     = strcontains(local.controllers["cert-manager"].policy, "_acme-challenge.*") && strcontains(local.controllers["cert-manager"].policy, ":hostedzone/Z0000000000000000000")
    error_message = "cert-manager may write only ACME challenge records, only in region one's zone"
  }
  assert {
    condition     = strcontains(local.controllers["velero"].policy, "reference-platform-b-velero-123456789012")
    error_message = "Velero in the second region reads the copy, not region one's bucket"
  }
}

run "permissions_boundary" {
  command = plan

  variables {
    second_region_enabled    = true
    iam_permissions_boundary = "arn:aws:iam::123456789012:policy/platform-validation-boundary"
  }

  assert {
    condition = alltrue([
      for r in concat(
        [aws_iam_role.cluster[0], aws_iam_role.node[0], aws_iam_role.karpenter_node[0], aws_iam_role.flow_logs[0], aws_iam_role.vpc_cni[0], aws_iam_role.ebs_csi[0]],
        values(aws_iam_role.controller)
      ) : r.permissions_boundary == "arn:aws:iam::123456789012:policy/platform-validation-boundary"
    ])
    error_message = "every IAM role the configuration creates carries the permissions boundary"
  }
}

run "recovery_switches_on_the_rest" {
  command = plan

  variables {
    second_region_enabled = true
    recovery              = true
  }

  assert {
    condition = (
      aws_eks_node_group.system[0].scaling_config[0].desired_size == 2 &&
      aws_eks_node_group.system[0].scaling_config[0].min_size == 2 &&
      aws_eks_node_group.system[0].scaling_config[0].max_size == 2
    )
    error_message = "a recovery resizes the system node group to two"
  }
  assert {
    condition     = length(aws_nat_gateway.this) == 1 && length(aws_route.private_nat) == 3
    error_message = "one NAT gateway and a route to it from every private subnet"
  }
  assert {
    condition     = aws_eks_addon.after_nodes["metrics-server"].addon_version == regex("metrics-server\\s*=\\s*\\{[^}]*version\\s*=\\s*\"([^\"]+)\"", file("${path.module}/../addons.tf"))[0]
    error_message = "metrics-server is held on the same build as in terraform/addons.tf"
  }
  assert {
    condition     = var.kubernetes_version == regex("variable \"kubernetes_version\" \\{[^}]*default\\s*=\\s*\"([^\"]+)\"", file("${path.module}/../variables.tf"))[0]
    error_message = "both regions run the Kubernetes version of terraform/variables.tf"
  }
}

# A run names its cluster reference-platform-<run id>. With -b it reaches 32,
# the longest the EventBridge rule names allow.
run "names_fit_the_longest_cluster_name" {
  command = plan

  variables {
    second_region_enabled = true
    cluster_name          = "reference-platform-99999999999"
  }

  assert {
    condition     = length(var.cluster_name) == 30 && length(aws_eks_cluster.this[0].name) == 32
    error_message = "the test uses the longest cluster name the variable allows"
  }
  assert {
    condition     = alltrue([for r in aws_cloudwatch_event_rule.karpenter : length(r.name) <= 64])
    error_message = "an EventBridge rule name is longer than 64 characters"
  }
  assert {
    condition = alltrue([for n in concat(
      [for r in aws_iam_role.controller : r.name],
      [aws_iam_role.cluster[0].name, aws_iam_role.node[0].name, aws_iam_role.karpenter_node[0].name,
      aws_iam_role.vpc_cni[0].name, aws_iam_role.ebs_csi[0].name, aws_iam_role.flow_logs[0].name],
    ) : length(n) <= 64])
    error_message = "an IAM role name is longer than 64 characters"
  }
  assert {
    condition     = length(aws_s3_bucket.velero[0].bucket) <= 63 && length(aws_sqs_queue.karpenter_interruption[0].name) <= 80
    error_message = "the bucket or queue name is longer than AWS allows"
  }
}

run "refuses_a_third_region" {
  command = plan

  variables {
    second_region_enabled = true
    region                = "eu-west-1"
  }

  expect_failures = [var.region]
}

run "refuses_region_one_as_the_second" {
  command = plan

  variables {
    second_region_enabled = true
    region                = "us-east-1"
  }

  expect_failures = [var.region]
}

run "refuses_recovery_with_nothing_standing" {
  command = plan

  variables {
    recovery = true
  }

  expect_failures = [var.recovery]
}

run "refuses_a_name_with_no_room_for_the_suffix" {
  command = plan

  variables {
    second_region_enabled = true
    cluster_name          = "reference-platform-999999999999"
  }

  expect_failures = [var.cluster_name]
}

run "refuses_a_cluster_nobody_can_use" {
  command = plan

  variables {
    second_region_enabled = true
    admin_principal_arns  = []
  }

  expect_failures = [var.admin_principal_arns]
}

run "refuses_an_api_open_to_the_internet" {
  command = plan

  variables {
    second_region_enabled                = true
    cluster_endpoint_public_access_cidrs = ["0.0.0.0/0"]
  }

  expect_failures = [var.cluster_endpoint_public_access_cidrs]
}
