# The first output goes to the main configuration as var.second_region, which
# turns on replication there. The others carry the names the Makefile's
# eks-bootstrap reads from the main configuration, so a recovery can pass them
# to bootstrap/bootstrap.sh the same way. None is a credential. All are null
# while the second region is off.

output "second_region" {
  value = var.second_region_enabled ? {
    region            = var.region
    velero_bucket_arn = aws_s3_bucket.velero[0].arn
    data_kms_key_arn  = aws_kms_key.data[0].arn
  } : null
}

output "cluster_name" {
  value = one(aws_eks_cluster.this[*].name)
}

output "region" {
  value = var.region
}

output "vpc_id" {
  value = one(aws_vpc.this[*].id)
}

output "domain" {
  value = var.domain
}

output "cluster_issuer" {
  value = "letsencrypt-${var.acme_environment}"
}

output "velero_bucket" {
  value = one(aws_s3_bucket.velero[*].bucket)
}

output "karpenter_node_role" {
  value = one(aws_iam_role.karpenter_node[*].name)
}

output "karpenter_interruption_queue" {
  value = one(aws_sqs_queue.karpenter_interruption[*].name)
}

output "kubeconfig_command" {
  value = one([for c in aws_eks_cluster.this : "aws eks update-kubeconfig --region ${var.region} --name ${c.name}"])
}
