# region-two

The second region of [ADR 14](../../docs/decisions/0014-second-region-pilot-light.md): a pilot light in us-west-2. It has been planned against a mocked AWS provider and never applied to an account. Nothing runs it yet, and the sweeper cannot see what it would create, so it is not to be applied before the steps of [the run plan](../../docs/region-loss-run.md) that teach the sweeper a second region.

## What it holds

| State | Variables | What exists |
|---|---|---|
| Off (default) | none | nothing |
| Standing | `second_region_enabled=true` | VPC and subnets, three KMS keys, the IAM roles and Karpenter's instance profile, the bucket S3 replicates into, the EKS control plane with access entries and Pod Identity associations, the three add-ons that need no node, the system node group at size zero |
| Recovery | also `recovery=true` | a NAT gateway and its route, two system nodes, coredns, metrics-server and the EBS CSI driver |

The cluster is region one's name with `-b` added, so region one's `cluster_name` may have at most 30 characters. It takes region one's hosted zone by ID and creates none.

Replication itself belongs to the main configuration, which owns the bucket and the secret it copies: `var.second_region` there, `terraform/replication.tf`.

## Order

0. **The bootstrap allows the region.** In an account where `terraform/bootstrap-aws` holds the guardrails, it has been applied with `second_region=us-west-2`; without that, the workflow's role is denied every regional call in us-west-2.
1. **Stand it up**, with every variable in one file, `terraform/region-two/run.tfvars.json` (git ignores the name), and the state in an S3 backend in us-west-2. Keep the file beside the state: the recovery needs exactly these values, and so does a destroy.

   ```bash
   terraform -chdir=terraform/region-two apply -var-file=run.tfvars.json
   ```

   `cluster_endpoint_public_access_cidrs` is the address of the machine you are on: a placeholder will not do, since [AWS says the list cannot include reserved addresses](https://docs.aws.amazon.com/eks/latest/userguide/config-cluster-endpoint.html), the documentation ranges among them. `admin_principal_arns` has to name whoever will apply the recovery: nothing here asks IAM who is running it.
2. **Turn replication on** with this configuration's `second_region` output:

   ```bash
   TF_VAR_second_region="$(terraform -chdir=terraform/region-two output -json second_region)" terraform -chdir=terraform apply
   ```

   Every later apply of `terraform/` needs `second_region` too: without it the replication, its role and the secret's replica are removed. S3 copies only objects written from then on.
3. **Check that the copies work**, since both applies end green whether or not they do. Write one object to the root of region one's bucket under the key `region-two-probe` (no `/` in it), then repeat until it passes:

   ```bash
   aws secretsmanager describe-secret --region us-east-1 --secret-id demo/message > secret.json
   aws s3api head-object --bucket "$(terraform -chdir=terraform output -raw velero_bucket)" --key region-two-probe > head.json
   python3 scripts/region-loss-check.py copies secret.json head.json
   ```

4. **When region one is lost**, apply with the file of step 1, `recovery=true`, the address of the machine you are on, and `-refresh=false`: a refresh reads IAM, whose control plane is in us-east-1, and would remove a deny added to the bucket's policy by hand. Every other value, `run_id` and `tags` among them, comes from the file unchanged: a different tag is a change to every IAM role.

   ```bash
   terraform -chdir=terraform/region-two plan -refresh=false -var-file=run.tfvars.json -var recovery=true -var "cluster_endpoint_public_access_cidrs=[\"$MY_ADDRESS/32\"]" -out=recovery.tfplan
   ```

   Read the plan before applying it: it must change nothing whose type starts with `aws_iam_`. A new address updates the cluster's configuration, and that time is part of the recovery.

   ```bash
   terraform -chdir=terraform/region-two apply recovery.tfplan
   ```

5. **Hand the cluster to Argo CD** with `./bootstrap/bootstrap.sh eks-region-two`, after the command of the `kubeconfig_command` output. It takes `CLUSTER_NAME`, `AWS_REGION` (the `region` output), `VPC_ID`, `DOMAIN`, `CLUSTER_ISSUER`, `VELERO_BUCKET`, `KARPENTER_INSTANCE_PROFILE` and `KARPENTER_INTERRUPTION_QUEUE`, each from the output of the same name. Restoring the data and moving DNS come after that and are not written yet.

## Checks

From `terraform/`:

```bash
terraform -chdir=region-two init -backend=false
terraform -chdir=region-two test
TERRAFORM_BIN=terraform python3 tests/inventory.py region-two
TERRAFORM_BIN=terraform python3 tests/plant_violations.py region-two
```

`tests/region-two.tftest.hcl` holds the properties, `tests/inventory.json` the exact set of resources in each state, and `tests/plants.tsv` one violation for each. All run in the Verification workflow, with no account. `scripts/check-second-region.py` renders the platform's AWS configuration for both regions and holds this one to the instance profile.

## Not verified

A mocked provider cannot show any of these: that EKS keeps the add-ons before a node group healthy with no node, that the group resizes from zero, that the recovery makes no IAM call, from Terraform or from inside the cluster, that the copies work with these rights, that the pinned add-on builds are offered in us-west-2, the quotas there, and how long any of it takes.
