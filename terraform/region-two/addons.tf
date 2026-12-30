# The add-ons of terraform/addons.tf, split by when they exist: the three that
# need no node stand, the three that need nodes are added at recovery.
# metrics-server is held on the same build as there, for the reason written
# there; tests/region-two.tftest.hcl refuses a difference.

locals {
  addons_before_nodes = {
    vpc-cni = {
      configuration_values = jsonencode({
        enableNetworkPolicy = "true"
        env = {
          ENABLE_PREFIX_DELEGATION = "true"
        }
      })
      service_account = "aws-node"
      role_arn        = try(aws_iam_role.vpc_cni[0].arn, "")
    }
    eks-pod-identity-agent = {
      configuration_values = null
      service_account      = null
      role_arn             = null
    }
    kube-proxy = {
      configuration_values = null
      service_account      = null
      role_arn             = null
    }
  }
  # No version is pinned except metrics-server's.
  addons_after_nodes = {
    coredns            = { version = null }
    metrics-server     = { version = "v0.9.0-eksbuild.13" }
    aws-ebs-csi-driver = { version = null }
  }
}

resource "aws_eks_addon" "before_nodes" {
  for_each = { for k, v in local.addons_before_nodes : k => v if var.second_region_enabled }

  cluster_name                = aws_eks_cluster.this[0].name
  addon_name                  = each.key
  configuration_values        = each.value.configuration_values
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  dynamic "pod_identity_association" {
    for_each = each.value.role_arn == null ? [] : [each.value]
    content {
      role_arn        = pod_identity_association.value.role_arn
      service_account = pod_identity_association.value.service_account
    }
  }
}

# No pod_identity_association block on the EBS CSI driver here: its
# association stands on its own (below), so installing the add-on at recovery
# passes no role.
resource "aws_eks_addon" "after_nodes" {
  for_each = { for k, v in local.addons_after_nodes : k => v if var.recovery }

  cluster_name                = aws_eks_cluster.this[0].name
  addon_name                  = each.key
  addon_version               = each.value.version
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  depends_on = [aws_eks_node_group.system, aws_eks_pod_identity_association.ebs_csi]
}

# --- the add-ons' own AWS permissions, through Pod Identity ---------------------

locals {
  pod_identity_trust = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })
}

resource "aws_iam_role" "vpc_cni" {
  count                = local.standing
  name                 = "${local.name}-vpc-cni"
  permissions_boundary = var.iam_permissions_boundary
  assume_role_policy   = local.pod_identity_trust
}

resource "aws_iam_role_policy_attachment" "vpc_cni" {
  count      = local.standing
  role       = aws_iam_role.vpc_cni[0].name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonEKS_CNI_Policy"
}

resource "aws_iam_role" "ebs_csi" {
  count                = local.standing
  name                 = "${local.name}-ebs-csi"
  permissions_boundary = var.iam_permissions_boundary
  assume_role_policy   = local.pod_identity_trust
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  count      = local.standing
  role       = aws_iam_role.ebs_csi[0].name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

resource "aws_eks_pod_identity_association" "ebs_csi" {
  count           = local.standing
  cluster_name    = aws_eks_cluster.this[0].name
  namespace       = "kube-system"
  service_account = "ebs-csi-controller-sa"
  role_arn        = aws_iam_role.ebs_csi[0].arn
}
