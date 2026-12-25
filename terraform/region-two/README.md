# region-two

The second region of [ADR 14](../../docs/decisions/0014-second-region-pilot-light.md): a pilot light in us-west-2. It has been planned against a mocked AWS provider and never applied to an account. Nothing runs it yet, and the sweeper cannot see what it would create, so it is not to be applied before the steps of [the run plan](../../docs/region-loss-run.md) that teach the sweeper a second region.

## What it holds

| State | Variables | What exists |
|---|---|---|
| Off (default) | none | nothing |
| Standing | `second_region_enabled=true` | VPC and subnets, three KMS keys, the IAM roles, the bucket S3 replicates into, the EKS control plane with access entries and Pod Identity associations, the three add-ons that need no node, the system node group at size zero |
| Recovery | also `recovery=true` | a NAT gateway and its route, two system nodes, coredns, metrics-server and the EBS CSI driver |

The cluster is region one's name with `-b` added, so region one's `cluster_name` may have at most 30 characters. It takes region one's hosted zone by ID and creates none.

Replication itself belongs to the main configuration, which owns the bucket and the secret it copies: `var.second_region` there, `terraform/replication.tf`.

## Order

1. Apply this with `second_region_enabled=true`, its state in an S3 backend in us-west-2.
2. Apply `terraform/` again with this configuration's `second_region` output:

   ```bash
   TF_VAR_second_region="$(terraform -chdir=terraform/region-two output -json second_region)" terraform -chdir=terraform apply
   ```

   S3 copies only objects written from then on.
3. When region one is lost, apply this with `recovery=true` **and `-refresh=false`**, with the same variables as in step 1. A refresh reads IAM, whose control plane is in us-east-1, and would remove a deny added to the bucket's policy by hand.

`admin_principal_arns` has to name whoever applies the recovery: nothing here asks IAM who is running it.

## Checks

From `terraform/`:

```bash
terraform -chdir=region-two init -backend=false
terraform -chdir=region-two test
TERRAFORM_BIN=terraform python3 tests/inventory.py region-two
TERRAFORM_BIN=terraform python3 tests/plant_violations.py region-two
```

`tests/region-two.tftest.hcl` holds the properties, `tests/inventory.json` the exact set of resources in each state, and `tests/plants.tsv` one violation for each. All run in the Verification workflow, with no account.

## Not verified

A mocked provider cannot show any of these: that EKS keeps the add-ons before a node group healthy with no node, that the group resizes from zero, that the recovery plan makes no IAM call under the session policy of the run, that the pinned add-on builds are offered in us-west-2, the quotas there, and how long any of it takes.
