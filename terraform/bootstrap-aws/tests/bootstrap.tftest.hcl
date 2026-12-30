# What the bootstrap promises (ADR 10), checked on a plan against a mocked AWS
# provider: no account, no credentials, no cost.

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
}

variables {
  alert_email       = "maintainer@example.com"
  validation_domain = "eks-validation.example.com"
}

# ARNs AWS assigns at apply time, fixed so the policy text is known at plan.
override_resource {
  target          = aws_iam_openid_connect_provider.github
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com" }
}
override_resource {
  target          = aws_iam_policy.deny_all
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/platform-validation-deny-all" }
}
override_resource {
  target          = aws_s3_bucket.state
  override_during = plan
  values          = { arn = "arn:aws:s3:::123456789012-aws-eks-reference-platform-tfstate" }
}
override_resource {
  target          = aws_s3_bucket.state_second
  override_during = plan
  values          = { arn = "arn:aws:s3:::123456789012-aws-eks-reference-platform-tfstate-us-west-2" }
}
override_resource {
  target          = aws_route53_zone.validation
  override_during = plan
  values          = { arn = "arn:aws:route53:::hostedzone/Z0VALIDATION000000000" }
}
override_resource {
  target          = aws_iam_policy.guardrails
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/platform-validation-guardrails" }
}
override_resource {
  target          = aws_iam_policy.boundary
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/platform-validation-boundary" }
}
override_resource {
  target          = aws_iam_role.create
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:role/platform-validation-create" }
}

run "trust" {
  command = plan

  assert {
    condition = toset(jsondecode(aws_iam_role.create.assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"]) == toset([
      "repo:heyvaldemar@10498744/aws-eks-reference-platform@1414733910:environment:aws-validation",
      "repo:heyvaldemar@10498744/kubernetes-air-gapped-ai-agent@1421238353:environment:aws-validation",
      "repo:heyvaldemar@10498744/kubernetes-llm-inference-gateway@1439207666:environment:aws-validation",
    ])
    error_message = "the creation role trusts the aws-validation environment of this repository, the air-gapped agent and the inference gateway, and nothing else"
  }
  assert {
    condition     = jsondecode(aws_iam_role.sweep.assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == ["repo:heyvaldemar@10498744/aws-eks-reference-platform@1414733910:environment:aws-sweeper"]
    error_message = "the delete-only role trusts this repository's aws-sweeper environment and nothing else"
  }
  assert {
    condition     = jsondecode(aws_iam_role.create.assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:aud"] == "sts.amazonaws.com"
    error_message = "the token's audience is STS"
  }
  assert {
    condition     = aws_iam_role.create.max_session_duration <= 7200
    error_message = "a run's credentials last no longer than two hours"
  }
}

run "guardrails" {
  command = plan

  assert {
    condition     = contains(one([for st in jsondecode(aws_iam_policy.guardrails.policy).Statement : st if st.Sid == "NoLongLivedCredentials"]).Action, "iam:CreateAccessKey")
    error_message = "no workflow role may mint long-lived credentials"
  }
  assert {
    condition     = contains(one([for st in jsondecode(aws_iam_policy.guardrails.policy).Statement : st if st.Sid == "NoAccountOrBillingChanges"]).Action, "budgets:*")
    error_message = "no workflow role may touch the budgets or the kill-switch"
  }
  assert {
    condition = alltrue([for arn in [
      "arn:aws:iam::123456789012:role/platform-validation-create",
      "arn:aws:iam::123456789012:policy/platform-validation-guardrails",
      "arn:aws:iam::123456789012:policy/platform-validation-boundary",
      "arn:aws:iam::123456789012:policy/platform-validation-deny-all",
    ] : contains(one([for st in jsondecode(aws_iam_policy.guardrails.policy).Statement : st if st.Sid == "BootstrapIsNotTheirs"]).Resource, arn)])
    error_message = "a workflow role cannot change itself, its guardrails, the boundary or the kill-switch's policy"
  }
  assert {
    condition     = one([for st in jsondecode(aws_iam_policy.guardrails.policy).Statement : st if st.Sid == "EveryRoleCarriesTheBoundary"]).Condition.StringNotEquals["iam:PermissionsBoundary"] == "arn:aws:iam::123456789012:policy/platform-validation-boundary"
    error_message = "no role can be created without the permissions boundary"
  }
  assert {
    condition     = one([for st in jsondecode(aws_iam_policy.guardrails.policy).Statement : st if st.Sid == "OnlyTheRunsRoles"]).NotResource == ["arn:aws:iam::123456789012:role/reference-platform*"]
    error_message = "a workflow role may change and pass only the run's own roles"
  }
  assert {
    condition     = toset(one([for st in jsondecode(aws_iam_policy.guardrails.policy).Statement : st if st.Sid == "OneRegion"]).Condition.StringNotEquals["aws:RequestedRegion"]) == toset(["us-east-1"])
    error_message = "without a second region, regional services are denied outside us-east-1"
  }
  assert {
    condition     = aws_iam_role_policy_attachment.create_guardrails.policy_arn == aws_iam_policy.guardrails.arn && aws_iam_role_policy_attachment.sweep_guardrails.policy_arn == aws_iam_policy.guardrails.arn
    error_message = "both workflow roles carry the guardrails"
  }
}

run "boundary" {
  command = plan

  assert {
    condition     = jsondecode(aws_iam_policy.boundary.policy).Statement[0].Effect == "Allow" && jsondecode(aws_iam_policy.boundary.policy).Statement[0].Action == "*"
    error_message = "the boundary is a ceiling with the guardrails' denies in it"
  }
  assert {
    condition     = toset([for st in jsondecode(aws_iam_policy.boundary.policy).Statement : st.Sid if st.Effect == "Deny"]) == toset([for st in jsondecode(aws_iam_policy.guardrails.policy).Statement : st.Sid])
    error_message = "a role a run creates inherits every one of the guardrails' denies"
  }
}

run "sweeper_creates_nothing" {
  command = plan

  # Every action that could write or read a value, listed. A new one fails
  # here until someone says why the delete-only role needs it.
  assert {
    condition = toset(flatten([
      for s in jsondecode(aws_iam_role_policy.sweep.policy).Statement :
      [for a in flatten([s.Action]) : a if can(regex(":(Create|Run|Put|Attach|Update|Modify|Start|Associate|Disassociate|Set|Restore|Replicate|RemoveRegions|GetSecretValue|Decrypt|\\*)", a))]
      ])) == toset([
      "autoscaling:UpdateAutoScalingGroup",
      "ec2:DisassociateAddress",
      "ec2:DisassociateRouteTable",
      "eks:DisassociateAccessPolicy",
      "kms:Decrypt",
      "s3:PutBucketOwnershipControls",
      "s3:PutBucketPublicAccessBlock",
      "s3:PutBucketVersioning",
      "s3:PutEncryptionConfiguration",
      "s3:PutLifecycleConfiguration",
      "s3:PutObject",
      "s3:PutReplicationConfiguration",
      "secretsmanager:GetSecretValue",
      "secretsmanager:RemoveRegionsFromReplication",
      "secretsmanager:UpdateSecretVersionStage",
      "sqs:SetQueueAttributes",
    ])
    error_message = "the delete-only role's writes are exactly the ones listed here, each there to remove something of a run; IAM cannot limit a Put or a Set to removing, so a new one needs its reason"
  }
  assert {
    condition = { for s in jsondecode(aws_iam_role_policy.sweep.policy).Statement : s.Sid => s.Resource if contains([
      "RemoveTheBackupBucketsSettings", "RemoveTheQueuePolicy", "RemoveTheClusterAdmins",
      "RemoveTheDemoSecret", "ReadTheDemoSecretThroughSecretsManager",
      ], s.Sid) } == {
      RemoveTheBackupBucketsSettings         = "arn:aws:s3:::reference-platform*-velero-123456789012"
      RemoveTheQueuePolicy                   = "arn:aws:sqs:*:123456789012:reference-platform*"
      RemoveTheClusterAdmins                 = "arn:aws:eks:*:123456789012:access-entry/reference-platform*/*"
      RemoveTheDemoSecret                    = "arn:aws:secretsmanager:*:123456789012:secret:demo/*"
      ReadTheDemoSecretThroughSecretsManager = "arn:aws:kms:*:123456789012:key/*"
    }
    error_message = "each right added for terraform destroy reaches only what a run is named"
  }
  assert {
    condition = one([for s in jsondecode(aws_iam_role_policy.sweep.policy).Statement : s if s.Sid == "ReadTheDemoSecretThroughSecretsManager"]).Condition.StringLike == {
      "kms:ViaService"                  = "secretsmanager.*.amazonaws.com"
      "kms:EncryptionContext:SecretARN" = "arn:aws:secretsmanager:*:123456789012:secret:demo/*"
    }
    error_message = "the delete-only role decrypts only the demo secret, and only through Secrets Manager"
  }
  assert {
    condition     = aws_iam_role_policy_attachment.sweep_read.policy_arn == "arn:aws:iam::aws:policy/ReadOnlyAccess"
    error_message = "the delete-only role reads everything, so terraform destroy can plan"
  }
}

run "budgets_and_kill_switch" {
  command = plan

  assert {
    condition     = toset([for n in aws_budgets_budget.monthly.notification : n.threshold]) == toset([10, 20])
    error_message = "the maintainer is e-mailed at $10 and $20 of actual monthly cost"
  }
  assert {
    condition     = aws_budgets_budget.monthly.cost_types[0].include_credit == false
    error_message = "the budget measures usage before credits, or an account on credits never reaches a threshold"
  }
  assert {
    condition     = aws_budgets_budget_action.kill_switch.action_threshold[0].action_threshold_value == 30 && aws_budgets_budget_action.kill_switch.approval_model == "AUTOMATIC"
    error_message = "at $30 the kill-switch fires without waiting for anyone"
  }
  assert {
    condition     = aws_budgets_budget_action.kill_switch.definition[0].iam_action_definition[0].roles == toset(["platform-validation-create"])
    error_message = "the kill-switch stops the creation role, not the sweeper"
  }
  assert {
    condition     = jsondecode(aws_iam_policy.deny_all.policy).Statement[0].Effect == "Deny" && jsondecode(aws_iam_policy.deny_all.policy).Statement[0].Action == "*"
    error_message = "what the kill-switch attaches denies everything"
  }
}

run "state_bucket" {
  command = plan

  assert {
    condition     = aws_s3_bucket_versioning.state.versioning_configuration[0].status == "Enabled"
    error_message = "state is versioned"
  }
  assert {
    condition     = aws_s3_bucket_public_access_block.state.block_public_acls && aws_s3_bucket_public_access_block.state.block_public_policy && aws_s3_bucket_public_access_block.state.ignore_public_acls && aws_s3_bucket_public_access_block.state.restrict_public_buckets
    error_message = "state is never public"
  }
  assert {
    condition     = jsondecode(aws_s3_bucket_policy.state.policy).Statement[0].Condition.Bool["aws:SecureTransport"] == "false"
    error_message = "state is reached over TLS only"
  }
}

run "no_second_region_unless_asked" {
  command = plan

  assert {
    condition = (
      length(aws_s3_bucket.state_second) == 0 && length(aws_s3_bucket_versioning.state_second) == 0 &&
      length(aws_s3_bucket_server_side_encryption_configuration.state_second) == 0 &&
      length(aws_s3_bucket_public_access_block.state_second) == 0 && length(aws_s3_bucket_ownership_controls.state_second) == 0 &&
      length(aws_s3_bucket_lifecycle_configuration.state_second) == 0 && length(aws_s3_bucket_policy.state_second) == 0
    )
    error_message = "without second_region nothing is made in another region"
  }
}

run "two_regions_and_no_third" {
  command = plan

  variables {
    second_region = "us-west-2"
  }

  assert {
    condition     = toset(one([for st in jsondecode(aws_iam_policy.guardrails.policy).Statement : st if st.Sid == "OneRegion"]).Condition.StringNotEquals["aws:RequestedRegion"]) == toset(["us-east-1", "us-west-2"])
    error_message = "regional services are denied outside us-east-1 and us-west-2"
  }
  assert {
    condition     = toset(one([for st in jsondecode(aws_iam_policy.boundary.policy).Statement : st if st.Sid == "OneRegion"]).Condition.StringNotEquals["aws:RequestedRegion"]) == toset(["us-east-1", "us-west-2"])
    error_message = "the boundary of the roles a run creates holds them to the same two regions"
  }
  assert {
    condition = alltrue([for arn in [
      "arn:aws:s3:::123456789012-aws-eks-reference-platform-tfstate",
      "arn:aws:s3:::123456789012-aws-eks-reference-platform-tfstate-us-west-2",
    ] : contains(one([for st in jsondecode(aws_iam_policy.guardrails.policy).Statement : st if st.Sid == "StateBucketStaysAsBuilt"]).Resource, arn)])
    error_message = "no workflow role may reconfigure either state bucket"
  }
  assert {
    condition = alltrue([for arn in [
      "arn:aws:s3:::123456789012-aws-eks-reference-platform-tfstate-us-west-2",
      "arn:aws:s3:::123456789012-aws-eks-reference-platform-tfstate-us-west-2/*",
    ] : contains(one([for st in jsondecode(aws_iam_role_policy.sweep.policy).Statement : st if st.Sid == "ReadAndRewriteTheRunState"]).Resource, arn)])
    error_message = "the delete-only role reads and rewrites run state in both regions"
  }
  assert {
    condition = alltrue([for r in [
      aws_s3_bucket.state_second[0].region, aws_s3_bucket_versioning.state_second[0].region,
      aws_s3_bucket_server_side_encryption_configuration.state_second[0].region,
      aws_s3_bucket_public_access_block.state_second[0].region, aws_s3_bucket_ownership_controls.state_second[0].region,
      aws_s3_bucket_lifecycle_configuration.state_second[0].region, aws_s3_bucket_policy.state_second[0].region,
    ] : r == "us-west-2"])
    error_message = "the second state bucket and every setting of it are made in the second region"
  }
  assert {
    condition = (
      aws_s3_bucket_versioning.state_second[0].versioning_configuration[0].status == "Enabled" &&
      aws_s3_bucket_public_access_block.state_second[0].block_public_acls &&
      aws_s3_bucket_public_access_block.state_second[0].block_public_policy &&
      aws_s3_bucket_public_access_block.state_second[0].ignore_public_acls &&
      aws_s3_bucket_public_access_block.state_second[0].restrict_public_buckets &&
      aws_s3_bucket_ownership_controls.state_second[0].rule[0].object_ownership == "BucketOwnerEnforced" &&
      try(jsondecode(aws_s3_bucket_policy.state_second[0].policy).Statement[0].Condition.Bool["aws:SecureTransport"], "") == "false"
    )
    error_message = "the second state bucket is versioned, private and reached over TLS only, like the first"
  }
  # IAM refuses a managed policy over 6,144 characters and inline role
  # policies over 10,240; an apply would be the first to say so.
  assert {
    condition     = length(aws_iam_policy.guardrails.policy) <= 6144 && length(aws_iam_policy.boundary.policy) <= 6144 && length(aws_iam_role_policy.sweep.policy) <= 10240
    error_message = "a policy is longer than IAM accepts"
  }
}

run "refuses_a_third_region_as_the_second" {
  command = plan

  variables {
    second_region = "eu-west-1"
  }

  expect_failures = [var.second_region]
}

run "refuses_a_first_region_other_than_us_east_1" {
  command = plan

  variables {
    region = "eu-central-1"
  }

  expect_failures = [var.region]
}

run "kill_switch_is_a_ceiling" {
  command = plan

  variables {
    kill_switch_usd = 500
  }

  expect_failures = [var.kill_switch_usd]
}

# A repository from before the immutable subjects keeps owner/name.
run "legacy_subject" {
  command = plan

  variables {
    subject_repository = "heyvaldemar/aws-eks-reference-platform"
  }

  assert {
    condition     = contains(jsondecode(aws_iam_role.create.assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"], "repo:heyvaldemar/aws-eks-reference-platform:environment:aws-validation")
    error_message = "a legacy subject is matched as owner/name"
  }
}

# A subject that names another repository than the one the roles describe.
run "subject_names_another_repository" {
  command = plan

  variables {
    subject_repository = "someone-else@123/aws-eks-reference-platform@456"
  }

  expect_failures = [var.subject_repository]
}

# Another repository trusted for the creation role, under a subject that
# names a third.
run "also_create_names_another_repository" {
  command = plan

  variables {
    also_create = { "heyvaldemar/kubernetes-air-gapped-ai-agent" = "someone-else@123/kubernetes-air-gapped-ai-agent@456" }
  }

  expect_failures = [var.also_create]
}

# The workflow roles may read the bootstrap's own IAM and change none of it.
run "bootstrap_is_read_only_to_runs" {
  command = plan

  assert {
    condition     = one([for st in jsondecode(aws_iam_policy.guardrails.policy).Statement : st if st.Sid == "BootstrapIsNotTheirs"]).NotAction == ["iam:Get*", "iam:List*"]
    error_message = "every IAM action but a read is denied on the bootstrap's own roles, policies and OIDC provider"
  }
}
