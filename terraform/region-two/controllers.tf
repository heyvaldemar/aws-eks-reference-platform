# The controllers' AWS permissions in region two, one role each, bound through
# EKS Pod Identity. They stand before the loss, like Karpenter's instance
# profile (karpenter.tf), because IAM cannot be counted on then (ADR 14). That
# nothing calls IAM at recovery is not shown: a mocked plan cannot show it.
# The same six controllers and the same statements as terraform/pod_identity.tf,
# pointed at this region's resources; the policy files are read from there.
#
# The try() calls give a placeholder while nothing exists: a local is
# evaluated even when nothing uses it.

locals {
  # Built from the ID, not read from Route 53.
  zone_arn = "arn:${local.partition}:route53:::hostedzone/${var.zone_id}"

  controllers = {
    karpenter = {
      namespace       = "karpenter"
      service_account = "karpenter"
      policy = templatefile("${path.module}/../policies/karpenter-controller.json.tftpl", {
        partition              = local.partition
        region                 = var.region
        account_id             = local.account_id
        cluster_name           = local.name
        node_role_arn          = try(aws_iam_role.karpenter_node[0].arn, "")
        interruption_queue_arn = try(aws_sqs_queue.karpenter_interruption[0].arn, "")
      })
    }
    aws-load-balancer-controller = {
      namespace       = "kube-system"
      service_account = "aws-load-balancer-controller"
      policy          = file("${path.module}/../policies/aws-load-balancer-controller.json")
    }
    external-dns = {
      namespace       = "external-dns"
      service_account = "external-dns"
      policy = jsonencode({
        Version = "2012-10-17"
        Statement = [
          {
            Effect   = "Allow"
            Action   = ["route53:ChangeResourceRecordSets", "route53:ListResourceRecordSets", "route53:ListTagsForResources"]
            Resource = local.zone_arn
          },
          {
            Effect   = "Allow"
            Action   = ["route53:ListHostedZones"]
            Resource = "*"
          },
        ]
      })
    }
    cert-manager = {
      namespace       = "cert-manager"
      service_account = "cert-manager"
      policy = jsonencode({
        Version = "2012-10-17"
        Statement = [
          {
            Effect   = "Allow"
            Action   = "route53:GetChange"
            Resource = "arn:${local.partition}:route53:::change/*"
          },
          {
            Effect   = "Allow"
            Action   = ["route53:ChangeResourceRecordSets", "route53:ListResourceRecordSets"]
            Resource = local.zone_arn
            Condition = {
              "ForAllValues:StringEquals" = {
                "route53:ChangeResourceRecordSetsRecordTypes" = ["TXT"]
              }
              "ForAllValues:StringLike" = {
                "route53:ChangeResourceRecordSetsNormalizedRecordNames" = ["_acme-challenge.*"]
              }
            }
          },
          {
            Effect   = "Allow"
            Action   = "route53:ListHostedZonesByName"
            Resource = "*"
          },
        ]
      })
    }
    external-secrets = {
      namespace       = "external-secrets"
      service_account = "external-secrets"
      policy = jsonencode({
        Version = "2012-10-17"
        Statement = [
          {
            # The replica of demo/message, which keeps the name.
            Effect   = "Allow"
            Action   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
            Resource = "arn:${local.partition}:secretsmanager:${var.region}:${local.account_id}:secret:demo/*"
          },
          {
            Effect   = "Allow"
            Action   = "kms:Decrypt"
            Resource = try(aws_kms_key.data[0].arn, "")
          },
        ]
      })
    }
    velero = {
      namespace       = "velero"
      service_account = "velero"
      policy = jsonencode({
        Version = "2012-10-17"
        Statement = [
          {
            Effect   = "Allow"
            Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"]
            Resource = "${try(aws_s3_bucket.velero[0].arn, "")}/*"
          },
          {
            Effect   = "Allow"
            Action   = "s3:ListBucket"
            Resource = try(aws_s3_bucket.velero[0].arn, "")
          },
          {
            Effect   = "Allow"
            Action   = ["kms:Encrypt", "kms:Decrypt", "kms:GenerateDataKey"]
            Resource = try(aws_kms_key.data[0].arn, "")
          },
        ]
      })
    }
  }
}

resource "aws_iam_role" "controller" {
  for_each             = { for k, v in local.controllers : k => v if var.second_region_enabled }
  name                 = "${local.name}-${each.key}"
  permissions_boundary = var.iam_permissions_boundary
  assume_role_policy   = local.pod_identity_trust
}

resource "aws_iam_role_policy" "controller" {
  for_each = { for k, v in local.controllers : k => v if var.second_region_enabled }
  name     = each.key
  role     = aws_iam_role.controller[each.key].id
  policy   = each.value.policy
}

resource "aws_eks_pod_identity_association" "controller" {
  for_each        = { for k, v in local.controllers : k => v if var.second_region_enabled }
  cluster_name    = aws_eks_cluster.this[0].name
  namespace       = each.value.namespace
  service_account = each.value.service_account
  role_arn        = aws_iam_role.controller[each.key].arn
}
