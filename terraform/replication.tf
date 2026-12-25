# The copy of the Velero bucket a second region restores from if this one is
# lost (ADR 14). All of it exists only when var.second_region is set, which is
# after terraform/region-two has made the destination bucket and its key.
#
# S3 copies only objects written while the rule is on. The secret's replica is
# in storage.tf.

locals {
  replicate = var.second_region == null ? 0 : 1

  # With a bucket key, S3 names the bucket, not the object, in the encryption
  # context. Both forms are listed, so an object written without one still
  # replicates.
  replica_source_context      = [aws_s3_bucket.velero.arn, "${aws_s3_bucket.velero.arn}/*"]
  replica_destination_context = var.second_region == null ? [] : [var.second_region.velero_bucket_arn, "${var.second_region.velero_bucket_arn}/*"]
}

resource "aws_iam_role" "replication" {
  count                = local.replicate
  name                 = "${var.cluster_name}-replication"
  permissions_boundary = var.iam_permissions_boundary
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "s3.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# Read the source, write replicas to the one destination, and use each key only
# through S3 and only for its own bucket. No read of the destination: there is
# no s3:GetObject on it. kms:Decrypt on the destination key is still needed,
# because both buckets use a bucket key and S3 decrypts it to verify it before
# encrypting a replica (S3 User Guide, "Replicating encrypted objects", on
# bucket keys; its example policies leave this out).
resource "aws_iam_role_policy" "replication" {
  count = local.replicate
  name  = "replicate-velero"
  role  = aws_iam_role.replication[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:GetReplicationConfiguration", "s3:ListBucket"]
        Resource = aws_s3_bucket.velero.arn
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObjectVersionForReplication", "s3:GetObjectVersionAcl", "s3:GetObjectVersionTagging"]
        Resource = "${aws_s3_bucket.velero.arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["s3:ReplicateObject", "s3:ReplicateDelete", "s3:ReplicateTags"]
        Resource = "${var.second_region.velero_bucket_arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = "kms:Decrypt"
        Resource = aws_kms_key.data.arn
        Condition = {
          StringEquals = { "kms:ViaService" = "s3.${var.region}.amazonaws.com" }
          StringLike   = { "kms:EncryptionContext:aws:s3:arn" = local.replica_source_context }
        }
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey"]
        Resource = var.second_region.data_kms_key_arn
        Condition = {
          StringEquals = { "kms:ViaService" = "s3.${var.second_region.region}.amazonaws.com" }
          StringLike   = { "kms:EncryptionContext:aws:s3:arn" = local.replica_destination_context }
        }
      },
    ]
  })
}

resource "aws_s3_bucket_replication_configuration" "velero" {
  count  = local.replicate
  bucket = aws_s3_bucket.velero.id
  role   = aws_iam_role.replication[0].arn

  rule {
    id     = "second-region"
    status = "Enabled"
    filter {}

    delete_marker_replication {
      status = "Enabled"
    }

    # This bucket is encrypted with KMS, and S3 skips such objects unless the
    # rule selects them.
    source_selection_criteria {
      sse_kms_encrypted_objects {
        status = "Enabled"
      }
    }

    destination {
      bucket = var.second_region.velero_bucket_arn

      encryption_configuration {
        replica_kms_key_id = var.second_region.data_kms_key_arn
      }

      # Replication Time Control: 99.9 percent of objects within 15 minutes,
      # and the metrics that say how far behind the copy is.
      replication_time {
        status = "Enabled"
        time {
          minutes = 15
        }
      }

      metrics {
        status = "Enabled"
        event_threshold {
          minutes = 15
        }
      }
    }
  }

  depends_on = [
    aws_s3_bucket_versioning.velero,
    aws_iam_role_policy.replication,
  ]
}
