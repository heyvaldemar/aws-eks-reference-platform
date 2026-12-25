# 14. Losing the region: a pilot light in a second one

- Status: accepted 2026-12-23, with up to $10 for the first run; nothing here is applied or run yet. The section of 2026-12-25 records the Terraform and replaces two statements above it
- Date: 2026-12-23

## Context

The README says it plainly: one cluster, one region, no failover between regions. `docs/well-architected.md` adds that backups stay in the cluster's region. If that region goes, so does the platform, its data and every copy of the data.

This record decides how to close that gap, and what counts as proof. The proof is a measured run: the first region is gone, the platform and its data come up in a second one, and the run reports how long it took and what was lost. Until that run exists, nothing in this repository claims it. What the run costs and the steps to it are in [the run plan](../region-loss-run.md).

**What data the platform has today.** Almost none, and no database:

| State | Where | Carried to region two? |
|---|---|---|
| The demo backend's 1 GiB volume (`apps/demo/base/backend.yaml`) | EBS, backed up to S3 by Velero | yes, this is the data set |
| The secret `demo/message` (`terraform/storage.tf`) | Secrets Manager | yes |
| The commit the platform runs, `platform_revision` | an annotation on the Argo CD cluster Secret (`bootstrap/bootstrap.sh`) | yes |
| Prometheus, 15 days of metrics | EBS | no; reported as lost |
| Control plane audit logs, VPC flow logs | CloudWatch Logs | no; reported as lost |

The volume is the smallest honest data set. It is written through the public hostname (`POST /store` returns a hash, `GET /store/<hash>` reads it back), it is what the kind drill restores every day (`tests/e2e/run.sh`, step 7), and losing it is visible. Adding a database only to have something to lose would test the database, not the platform; [kubernetes-postgres-recovery](https://github.com/heyvaldemar/kubernetes-postgres-recovery) is where that is tested.

Two facts limit what can be promised now. The backup runs once a night (`platform/values/velero/common.yaml`), so today's data loss would be up to a day even with a copy elsewhere. And a restore has never run on EKS: `tests/eks/run.sh` step 7 takes a backup and stops there.

## What counts as losing the region

Running `terraform destroy` on region one is not an outage. It is orderly: it took 13 minutes in [run 51273608373](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/51273608373), controllers clean up first, writes finish, and the secret's replica has to be removed before the secret. A recovery timed from a tidy shutdown measures something else.

In this run region one is **cut**, at a moment called T0, while markers are being written:

1. **The network goes.** The allow rules of the VPC's default network ACL are deleted, inbound and outbound. No subnet in `terraform/network.tf` has an ACL of its own, so nothing enters or leaves any of them. [Network ACLs are stateless](https://docs.aws.amazon.com/vpc/latest/userguide/vpc-network-acls.html), so open connections stop too.
2. **Late copies are refused.** Region two's bucket policy denies the replication role, and a listing of the bucket is taken at T0. Only what that listing holds may be used.
3. **The recovery cannot reach back.** The recovery job takes its role with a session policy that denies region one, every IAM call (except `iam:PassRole`, which is [a permission and not an API call](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_use_passrole.html)), creating or configuring a bucket, and creating a cluster.

Region one is destroyed after the result is recorded.

**How this differs from a real failure of an AWS region**, and the write-up has to say it as plainly:

- The cut is instant and complete. A real failure can be partial: slow, some services up, some down. Deciding to fail over is then the hard part, and this run does not measure it. The clock starts at the cut, not at an alarm.
- Region one's AWS services keep working. S3 and Secrets Manager there are fine; the run only refuses to use them.
- Region one is us-east-1, where [the control planes of IAM and Route 53 are](https://docs.aws.amazon.com/whitepapers/latest/aws-fault-isolation-boundaries/global-services.html). The session policy stands in for losing IAM. It cannot stand in for losing Route 53, because the recovery needs a DNS change (see "What stays open").
- Nobody else is failing over at the same time. In a real event others would be asking region two for the same instances.

## What has to cross

Region one is us-east-1, as now. Region two is us-west-2: the same list prices for everything used here, [T4g instances](https://docs.aws.amazon.com/ec2/latest/instancetypes/ec2-instance-regions.html), [no opt-in needed](https://docs.aws.amazon.com/global-infrastructure/latest/regions/aws-regions.html), and the other side of the country.

| What | How it crosses |
|---|---|
| Database | There is none. |
| Objects (Velero's bucket: the Kopia repository and the backup records) | [S3 Cross-Region Replication](https://docs.aws.amazon.com/AmazonS3/latest/userguide/replication.html) to a versioned bucket in region two, with [Replication Time Control](https://docs.aws.amazon.com/AmazonS3/latest/userguide/replication-time-control.html): most objects in seconds, 99.9% within 15 minutes. Objects encrypted with KMS are [not replicated unless the rule says so](https://docs.aws.amazon.com/AmazonS3/latest/userguide/replication-config-for-kms-objects.html), and this bucket is KMS-encrypted. |
| Secrets | A [Secrets Manager replica](https://docs.aws.amazon.com/secretsmanager/latest/userguide/replicate-secrets.html) of `demo/message`. Terraform must not also create that name in region two. |
| KMS keys | Nothing crosses. Each region has its own three keys; S3 and Secrets Manager encrypt the copy again with region two's key. |
| Argo CD state | Only `platform_revision`, written as a small object into the replicated bucket. The rest is rebuilt: the cluster Secret from Terraform outputs, the admin login new. |
| Images | Nothing. Every image is pinned by digest and pulled from public registries. |
| DNS | The hosted zone is global and already there. Its records are rewritten (below). |
| Certificate | Not carried. cert-manager requests a new one in region two. |
| Everything else | From Git at `platform_revision`: add-ons, policies, tenants, dashboards. |

Three traps, each of which would give a wrong result quietly:

- **A gap in replication breaks later backups too.** Velero's file-system backups are [incremental](https://velero.io/docs/v1.18/file-system-backup/), so a new backup leans on objects written by old ones. Objects written while a rule is off are [not copied when it is turned on again](https://docs.aws.amazon.com/AmazonS3/latest/userguide/disable-replication.html). So after each backup the run writes a **manifest**: every object in the Velero bucket, with its size and version ID (replicas [keep version IDs](https://docs.aws.amazon.com/AmazonS3/latest/userguide/replication.html)). A backup may be restored only if every object of its manifest was in region two at T0.
- **DNS must not move before the data is there.** Region two comes up with an empty demo volume. ExternalDNS in region two leaves `demo.<domain>` alone, because region one's cluster owns the record (`txtOwnerId` in `platform/appsets/external-dns.yaml`). That is the right default. Ownership moves only after the restored markers have been read through region two's load balancer, with ExternalDNS's [`--migrate-from-txt-owner`](https://kubernetes-sigs.github.io/external-dns/latest/docs/registry/txt/), naming region one's cluster. A region one that comes back then no longer owns the record, so it should leave it alone; that needs a test.
- **The backups' own encryption protects nothing by itself.** Velero uses [one common key for every repository it makes](https://velero.io/docs/v1.18/file-system-backup/). So no key of Velero's has to cross, and anyone who can read either bucket can read the backups. The second bucket needs every control the first one has.

## Options

Idle prices are list prices for 730 hours, so estimates. Times are expectations built from the measured steps of run 51273608373, not results: creating the cluster took 10m34s, a NAT gateway 1m23s, the node group 1m47s, the add-ons that need nodes 35s, the bootstrap 1m18s, and Argo CD bringing every Application to Healthy 6m45s (10m27s in [run 50579523345](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/50579523345)). The restore and the DNS change have no measurement on EKS yet; the ranges leave room for both.

| Option | Idle in region two, per month | RTO expected | RPO expected |
|---|---|---|---|
| **Restore from backups.** Only the copies stand: bucket, one key, secret replica | about $2 | 35 to 55 min if us-east-1's control planes answer; no bound if they do not | 3 to 8 min |
| **Pilot light.** Also the network, keys, roles and an empty EKS control plane. No NAT gateway, no nodes, no load balancer | about $77 | 25 to 40 min | 3 to 8 min |
| **Warm standby.** The whole platform running, small, without traffic | about $250 (the README's $235 plus four public IPv4 addresses) | 10 to 15 min | 3 to 8 min |
| **Active-active.** Both regions serve | about $250, plus a data store that takes writes in both | a few minutes: a health check and a [60-second TTL](https://docs.aws.amazon.com/elasticloadbalancing/latest/userguide/how-elastic-load-balancing-works.html) | set by that data store |

The first three lose the same amount of data, because they carry it the same way. A shorter RPO comes from the backup interval and replication, not from a bigger standby. The RPO column assumes a backup every 5 minutes; with the nightly schedule all three lose up to a day.

## Decision

**Pilot light, with the EKS control plane standing.**

- **Why not restore from backups.** It is $75 a month cheaper, and it would create a cluster, IAM roles and buckets on the worst day. Those calls lean on us-east-1. AWS lists [EKS among the services whose create, update or delete actions depend on the Route 53 control plane there](https://docs.aws.amazon.com/whitepapers/latest/aws-fault-isolation-boundaries/global-services.html), without the mark for using the standby in us-west-2, and advises against relying on a global service's control plane for recovery. A plan for losing us-east-1 should not start by calling it.
- **Why not warm standby.** It saves about 15 to 25 minutes for about $173 a month more. That is a fair trade for someone who can say what 20 minutes cost them, and it is the same code with the switched-on part left on.
- **Why not active-active.** The one stateful workload is a single replica writing to one disk. Two copies taking writes would need a data store this platform does not have.
- **Pod Identity makes this possible.** Trust is in `pods.eks.amazonaws.com`, not in an OIDC provider per cluster ([ADR 3](0003-pod-identity-and-access-entries.md)), so every role and association can stand before the loss, and the recovery makes no IAM call.

Region two is split in two parts:

- **Standing:** VPC and subnets, three KMS keys, IAM roles, the replicated bucket, the secret replica, the EKS control plane with its access entries and Pod Identity associations, the three add-ons that need no nodes (`before_nodes` in `terraform/addons.tf`), and the system node group at size zero, [which the EKS API accepts](https://docs.aws.amazon.com/eks/latest/APIReference/API_NodegroupScalingConfig.html).
- **Switched on at recovery:** NAT gateway, two nodes, the add-ons that need them, the platform from Git, the restore, the DNS change.

The switched-on part needs a Terraform root of its own, with its state in region two. Today's root reads IAM on every plan (`data.aws_iam_session_context` in `terraform/cluster.tf`), and its state bucket is in region one. `nat_gateway_count` and `system_node_count` also refuse zero today (`terraform/variables.tf`). Those are changes for the next stage; this one changes no Terraform.

**Order of the recovery:** network and nodes; bootstrap at the recovered `platform_revision`; every Application Healthy; pick the newest complete backup; restore `demo` by the steps in `docs/runbooks/restore.md`, with the backup location [read-only](https://velero.io/docs/v1.18/disaster-case/); read the markers through region two's load balancer; move DNS.

**Proposed targets:** RTO 60 minutes, RPO 30 minutes, with a backup every 5 minutes during the run. The RPO target is arithmetic: 5 minutes between backups, 1 for the backup (13 seconds in run 51273608373), 15 for replication, and 5 more if one backup fails, which is 26.

## How it is measured

One job on a GitHub runner, outside both regions, is the **witness**. It owns the only clock that counts and checks it against the `Date` header of AWS's answers.

- **Markers.** From before the first counted backup until region one stops answering, the witness sends a numbered marker every 5 seconds to `https://demo.<domain>/store`, the way a user would. Each goes into a **ledger**: number, time sent, time acknowledged, hash. A marker without an answer is recorded as unknown, never as written.
- **RTO** starts when the witness sends the first call of the cut. It ends at the first of three answers in a row, from outside, on the same hostname through ordinary DNS, that come from region two with a newly issued certificate and return the newest recovered marker. The times between are recorded too: nodes ready, Applications Healthy, volume restored, DNS moved.
- **RPO** is the time of the last acknowledged marker minus the time of the newest marker read back in region two, and the count of acknowledged markers between them. It is read from the data. It is never derived from the backup schedule, a replication setting or a replication metric.
- **A hole is corruption, not data loss.** Every acknowledged marker older than the newest recovered one must come back with its exact content. One missing fails the run, whatever the RPO is.
- **A second stream measures replication alone:** small objects written straight to the bucket. It is reported as replication lag and never as the platform's RPO, because a user's data does not travel that way.
- **The secret.** Its value is changed a few minutes before T0. The banner in region two must show the new value.
- **Raw data.** The ledger, the bucket listings, the manifests and the timeline are kept as the run's artifact (90 days, as today's evidence is) and committed beside the write-up, so anyone can compute the two numbers again.

## Planted faults

Each has to make the check fail, and the same check has to pass without it. All three are shown first on fixtures, then on kind, then on AWS.

| Fault | How it is planted | What must fail |
|---|---|---|
| Replication switched off | the rule is disabled and a backup is taken, before the counted part of the run | the backup's manifest is not complete in region two, so it is refused. Then the rule goes back on, the missed objects are written again, and a new backup must be accepted |
| A marker lost | one file is deleted from the middle of the restored volume | the hole check, although the newest marker, and so the RPO, is unchanged |
| An old copy restored | an older complete backup is restored | the newest marker must be at least as new as the start of the newest complete backup. The 30-minute limit alone would not notice a copy 5 minutes older |

The last two run after the result is recorded, so they cannot change it.

## Cleanup and collisions

- **Both regions, whatever happens.** One teardown job per region, `if: always()`, then `scripts/aws-residue.sh` in each. The network ACL rules go back first, or region one's controllers cannot delete their load balancer. The secret's replica goes before the secret, because [a replicated secret cannot be deleted](https://docs.aws.amazon.com/secretsmanager/latest/userguide/manage_delete-secret.html).
- **The sweeper is blind to region two today.** `scripts/aws-sweep.sh` takes one region and one state bucket. It has to read each run's region from its saved variables and list both buckets, and it has to be seen removing a leftover from region two **before** the first run. Without that, a failed teardown there has no limit in time.
- **The kill-switch does not stop a run in progress.** AWS Budgets updates [up to three times a day](https://docs.aws.amazon.com/cost-management/latest/userguide/budgets-managing-costs.html), and the teardown uses the creation role that the kill-switch blocks (`down` in `.github/workflows/eks-validation.yml`). So the run reads the month's bill before it starts.
- **Names.** IAM roles are global, so region two's cluster needs its own name: the run's name plus `-b`. With today's 11-digit run IDs that is exactly 32 characters, the limit in `terraform/variables.tf`, and the longest EventBridge rule name comes to exactly 64. When GitHub's run IDs reach 12 digits it no longer fits, and the variable's validation will say so.
- **Quotas.** Each region has its own. The defaults are [5 VPCs and 5 Elastic IPs](https://docs.aws.amazon.com/vpc/latest/userguide/amazon-vpc-limits.html), and [5 vCPUs of On-Demand Standard instances](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-on-demand-instances.html); two t4g.large need 4. What this account has in us-west-2 has not been read. The run reads it first and stops if it is too low.
- **Other runs.** The run shares the `eks-validation` concurrency group, and is not started on a day when another repository's scheduled run uses the account.

## Permissions

No new account, role, key or OIDC subject. The two roles in `terraform/bootstrap-aws/main.tf` would change, and the maintainer applies that by hand:

- **`OneRegion` becomes two regions.** That statement denies everything outside us-east-1 except a short list of global services, and it is also in the permissions boundary of every role a run creates, so the replication role would carry it too. The creation role is shared by three repositories (ADR 10), so the other two could then create in us-west-2 as well. That is the real cost of this change.
- **A second state bucket**, in region two, with the first one's protection.
- **The delete-only role gets more deletes.** Reading its policy against what `terraform destroy` calls, it lacks `s3:DeleteBucketPolicy`, `s3:PutLifecycleConfiguration`, `s3:PutEncryptionConfiguration`, `s3:PutBucketPublicAccessBlock`, `s3:PutBucketOwnershipControls`, `s3:PutBucketVersioning`, `sqs:SetQueueAttributes` and `eks:DisassociateAccessPolicy`. Region two adds `s3:PutReplicationConfiguration` and `secretsmanager:RemoveRegionsFromReplication`. This comes from reading, not from a sweep seen to fail; if it is right, it matters today too, with one region.

## Consequences

- A cluster that keeps this standing pays about $77 a month for the second region. This repository does not: each run builds the standing part, uses it and removes it.
- Backups every 5 minutes are for the run. Which interval to ship as the default is a separate decision.
- The platform gets a second bucket, a replication role and a second place where backups can be read. The threat model gets a row for each.
- A passing run proves one recovery, on one day, from a clean cut, with a small volume. It does not prove that a larger volume restores in the same time.

## Alternatives

- **AWS Backup for EKS**, which [can copy to another region](https://docs.aws.amazon.com/aws-backup/latest/devguide/eks-backups.html). Rejected for the reason in [ADR 7](0007-velero-file-system-backup.md): kind cannot run it, so the daily drill would test another path.
- **Two backup locations in Velero** instead of replication. It avoids S3 replication, but it doubles every backup, and region one's cluster would then hold rights to change the copy.
- **Multi-Region KMS keys.** Not needed: nothing is decrypted across regions, and one key per region keeps a mistake in one away from the other.
- **AWS Fault Injection Service to pause replication.** Its page says existing objects [may go on replicating for up to one hour](https://docs.aws.amazon.com/fis/latest/userguide/fis-actions-reference.html), so it is no use for a cut at a known second.

## What stays open

- **DNS when us-east-1 is really gone.** Route 53 goes on answering, but changing a record needs its control plane. With [accelerated recovery](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/accelerated-recovery.html) turned on for the zone beforehand, changes resume within about 60 minutes of AWS detecting the failure. So the 60-minute RTO is **not** promised for a real loss of us-east-1. It is a target for this run. With region one anywhere else, the DNS change would not depend on the region that was lost.
- **Which EKS calls depend on us-east-1.** AWS's table names the service, not the calls. The recovery still resizes a node group and installs add-ons through EKS.
- **Public images.** The load balancer controller, Argo CD's Redis and Karpenter's chart come from public.ecr.aws. Whether anonymous pulls survive the loss of us-east-1 is not verified. Copies in region two would remove the question.
- **Capacity.** Nothing reserves two t4g.large in region two.
- **Going back** to region one is not designed.
- **Audit logs and metrics** of region one are lost with it. For someone with an audit duty that is a gap to close first.
- **Who writes the manifest** outside a test run. In the run the workflow does; a cluster would need a job of its own.

## How to explain this to a customer

If an entire AWS region fails, today this platform and its data are gone until the region returns. The plan keeps a copy of the data and a small, mostly switched-off version of the platform in a second region, for about $77 a month. When the first region is lost, we switch the second one on, restore the latest complete copy, check that the data is really there, and only then send users to it. The aim is to be back within an hour and to lose at most half an hour of data. Those are targets, not results: they become results when we have cut off the first region on purpose and measured both. If you need to be back faster, the same design can be left running for about $250 a month.

## 2026-12-25: the Terraform, planned against a mock and never applied

Step 2 of the run plan. The Terraform below is checked by `terraform test` on a mocked provider, with planted violations. None of it has met an AWS account.

**Two statements above are replaced.** Under "Decision", "the switched-on part needs a Terraform root of its own": it shares one root with the standing part. And "the recovery makes no IAM call" was not true of the design as written, for the reason below. "This one changes no Terraform" speaks of the record of 2026-12-23.

**Where the two parts live.** `terraform/region-two/` is one root for both: the standing part with `second_region_enabled=true`, the switched-on part with `recovery=true` on top. One root, because a recovery resizes the standing node group and adds routes to the standing route tables; two roots would have to share those. What copies the data belongs to the main configuration, which owns the bucket and the secret: `var.second_region` there, null by default. The order is the bootstrap with `second_region`, region-two, the main configuration with its output, a check of the copies, and at recovery region-two again with `-refresh=false`.

**Karpenter would have called IAM.** Pod Identity covers the controllers' own roles. It did not cover what Karpenter does with `spec.role` in its EC2NodeClass: it makes an instance profile for that role itself, through IAM, whose control plane is in us-east-1. With the region really lost it would have launched no node, and the run would not have shown it, because its session policy holds the recovery job's role and not Karpenter's. Now the profile is Terraform's and stands before the loss, the second region's cluster file (`platform/clusters/eks-region-two.env`) makes the node class name it with `spec.instanceProfile`, and `scripts/check-second-region.py` fails if `spec.role` is left there. Region one is as it was. In Karpenter's source (v1.15.3) a node class with `spec.instanceProfile` is ready and launches nodes without an IAM call; deleting such a class still asks IAM, and so does a clean-up of Karpenter's own profiles every half hour.

**Other calls that lean on us-east-1.** What else in the cluster, or in an AWS service on its behalf, calls IAM (a service-linked role made on first use, for one) is not checked. The new certificate also leans on it, which "What stays open" does not say: cert-manager's DNS-01 writes a record through Route 53, so with us-east-1 really gone there would be no certificate until Route 53 takes changes again.

**What the recovery passes.** The variables the standing part was applied with, unchanged, since a different tag is a change to every IAM role; `recovery=true`; and the address of the machine that recovers, which nobody knows before the loss, so the API's address list changes during the recovery and that time counts. The EBS CSI driver's Pod Identity association stands on its own, so installing the add-on passes no role. The admins of the second cluster are listed by hand, since the configuration does not ask IAM who is running it, and its hosted zone is taken by ID, so no plan calls Route 53.

**A green apply does not mean the copies work.** The provider does not wait for the secret's replica, and S3 takes a replication rule without trying the key. So the run asks for both right after replication is on and stops there if they are not ready (`scripts/region-loss-check.py copies`). Both buckets use a bucket key, and S3 then asks for `kms:Decrypt` on the destination's key too; its example policies leave that out.

**What the copy does not protect against.** "Alternatives" rejects two backup locations partly because region one's cluster would hold rights to change the copy. Replication does not take that away: a deletion in region one travels to region two as a delete marker, and after 30 days both buckets drop the version. The copy is against losing the region, not against deleting the data. This is left as it is for now.

**The delete-only role needs more than "Permissions" above lists.** Terraform refreshes a secret version by reading its value and destroys it by moving its stages, and AWS's `ReadOnlyAccess` allows neither `secretsmanager:GetSecretValue` nor the `kms:Decrypt` behind it. The role gets both for `demo/*` only. Read from the provider's source (v6.75.0) and from the text of the managed policy, not observed. If it is right, today's sweeper could not destroy a leftover run in one region either.

**The limit to two regions.** The main configuration refuses a copy unless region one is us-east-1 and the second is us-west-2; without a copy it takes any region, as before. The second root refuses every region but us-west-2; the bootstrap's guardrail and permissions boundary allow those two and no third.

**Still only AWS can say:** that EKS keeps the add-ons before a node group healthy with no node and resizes the group from zero; that the recovery makes no IAM call, from Terraform or from inside the cluster; that replication of KMS objects and the secret's replica work with these rights; that the pinned add-on builds are offered in us-west-2 and the quotas are enough; and whether the sweeper's new rights are all it lacks. The sweeper still reads one region, so nothing here is to be applied before step 3.
