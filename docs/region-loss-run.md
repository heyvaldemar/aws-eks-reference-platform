# The first region-loss run: price and steps

The plan behind [ADR 14](decisions/0014-second-region-pilot-light.md), written on 2026-12-23. Nothing here has run. Step 1, the checker, exists: `scripts/region-loss-check.py`. Step 2, the Terraform, is written and planned against a mocked provider only (`terraform/region-two/`). Every price is an estimate from AWS list prices read that day; every duration is taken from a named run or marked as an allowance.

## The price of the first run

### How long things exist

| Phase | Minutes | Basis |
|---|---|---|
| Apply region one and region two's standing part | 15 | 13m27s and 14m08s for a whole region ([51273608373](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/51273608373), [50579523345](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/50579523345)) |
| Install the platform in region one | 12 | 8m03s and 12m00s in the same runs |
| Checks, replication on, the copies checked, secret changed | 6 | allowance |
| Fault one: replication off, a backup refused, repair | 20 | allowance |
| Markers, with a backup every 5 minutes | 30 | chosen |
| Cut and recovery | 40 | upper end of the expected 25 to 40; the change of the API's address list is inside it, not measured |
| Record the result, faults two and three | 18 | allowance |
| Teardown, both regions at once | 19 | 13m11s and 13m24s for destroy, plus cleanup |
| **Total** | **160** | 2 h 40 min |

**The copies are checked right after replication is on, and the run stops if they fail.** An apply ends green whether or not they work: the provider does not wait for the secret's replica, and S3 accepts a rule without trying the key. The run writes one object to the root of region one's bucket (a name with no `/`, so Velero sees no folder of its own broken), then asks `aws secretsmanager describe-secret` and `aws s3api head-object` and gives both answers to `scripts/region-loss-check.py copies` until it says they are ready, for 15 minutes at the most. Fault one, the markers and the cut are not started before that.

**The recovery includes a change of the API's address list.** Region two's standing part is applied with the address of the machine that applies it, and the recovery passes the address of the machine that recovers, as a real one would have to: nobody knows that address before the loss. EKS updates the cluster's configuration before the node group grows. The update's time has not been measured; it is inside the 40 minutes allowed for the cut and recovery and inside the measured recovery time.

### What an hour costs

The list prices of us-east-1 and us-west-2 are the same for every line. Source: the AWS price list files, published 10 to 17 December 2026, for example [EKS in us-west-2](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonEKS/current/us-west-2/index.csv); the others differ only in the service name (`AmazonEC2`, `AmazonVPC`, `AWSELB`, `AmazonS3`, `AWSDataTransfer`, `AWSSecretsManager`, `awskms`, `AmazonCloudWatch`) and the region.

| Item | Per hour | Part |
|---|---|---|
| EKS control plane, standard support | $0.100 | standing |
| Three KMS keys ($1 a month each), one secret ($0.40 a month) | $0.005 | standing |
| Two t4g.large | $0.134 | switched on |
| NAT gateway, before traffic | $0.045 | switched on |
| Network Load Balancer, before capacity units | $0.0225 | switched on |
| Four public IPv4 addresses ($0.005 each): one for NAT, three for the load balancer | $0.020 | switched on |
| 151 GB of gp3 ($0.08 per GB-month): two 50 GB node disks, Prometheus 50 GB, the demo 1 GB | $0.017 | switched on |
| **Standing part alone** | **$0.105** | |
| **Whole region** | **$0.343** | |

### What the run costs

| Item | Quantity | List price |
|---|---|---|
| Region one, whole | 2.67 h | $0.92 |
| Region two, standing part | 2.67 h | $0.28 |
| Region two, switched-on part (from the cut to the end) | 1.28 h | $0.31 |
| Copies: transfer between regions ($0.02 per GB) plus Replication Time Control ($0.015 per GB), under 1 GB | | $0.04 |
| S3 requests, about 4,000 writes at $0.005 per 1,000 | | $0.02 |
| Replication metrics, control plane logs, Cost Explorer requests | allowance | $0.04 |
| Copies kept after the run | none: both buckets are emptied and deleted | $0.00 |
| **One run, list price** | | **$1.6** |

**The correction.** The bill is higher than such an estimate. The README measured it: $0.49 and $0.52 on the bill against $0.16 estimated, so $0.33 to $0.36 more, or about 3.1 to 3.3 times. Most of the difference is NAT data processing and transfer between zones, which the estimate leaves out. Pulling images at install is the likely cause, though it has not been measured. If so, it grows with the number of installs rather than with hours, so the expected price adds $0.36 for each of the two installs. Multiplying everything by 3.25 instead gives the cautious figure. Which of the two is right is one of the things the first run will show. Both regions left whole until the hard stop, plus an hour of teardown, would come to $2.8 at list price and $3.6 corrected, which is inside the worst case below.

| | Expected | Worst case | What stops it |
|---|---|---|---|
| One run that passes | $1.6 + 2 × $0.36 = **$2.3** | $1.6 × 3.25 = $5.2 | a hard stop: teardown starts 3 hours after the start at the latest |
| Allowance for one failed run, as dear as a passing one | $2.3 | $5.2 | a second attempt needs its own start by hand |
| **First run, with the allowance** | **about $5** | **about $10** | the check before the start: the month's bill so far plus $15 must stay under the $30 kill-switch |
| A teardown that fails, both regions left whole, someone watching | | + $2.7 (4 hours at $0.69) | a person starts the teardown again; the sweeper takes only what is older than 3 hours |
| The same with nobody watching | | + $24 (35 hours) | the sweeper's next run. It is daily, but the longest gap between two of its runs since 24 November was 32 hours |

Three things about the last lines:

- They hold only if the sweeper can see region two. Today it cannot, so that comes first (step 3 below). Without it, region two would cost about $8 a day with no end.
- The kill-switch does not limit them. It blocks new resources and deletes nothing.
- $24 on top of a normal month would pass the $30 line. So the first run has a person watching until both residue searches are empty.

The 3-hour stop has a second reason: the sweeper destroys a run whose state was last written 3 hours ago, even a live one. The creation role's session is 2 hours at most, so the run also has to take its role again at least once.

## Steps

What a mocked provider or kind can prove is proven there first. AWS is asked only what nothing else can answer.

| # | By | Step | Proven without a cloud | Only AWS can prove |
|---|---|---|---|---|
| 1 | 2027-01-08 | The checker: ledger, manifest, RTO and RPO arithmetic, and the three faults as fixtures | all of it | nothing |
| 2 | 2027-01-08 | Terraform: the standing part, the switched-on part, replication, the secret's replica, two regions in the bootstrap's guardrail, the delete-only role's added rights | `terraform test` with a mocked provider, and a planted violation for each new rule: replication without KMS objects, a third region allowed, a node group standing above zero | that the IAM policies are enough, that the add-ons install, the real times |
| 3 | 2027-01-15 | The sweeper and the residue search read both regions. The maintainer applies the bootstrap change and reads the quotas in both regions | the region is read from a run's saved variables; both buckets are listed (with a stubbed `aws`) | the sweeper removing a small leftover from region two: a VPC and a key, put there on purpose for that |
| 4 | 2027-01-15 | The rehearsal on kind: two clusters, two SeaweedFS buckets, a copy job in place of S3 replication. Cluster one is cut from the network while markers are written, cluster two restores | the order of recovery, that incomplete backups are refused, holes, all three faults, that the demo comes back from the *other* bucket | S3's replication and its lag, Secrets Manager, Pod Identity, the load balancer, Route 53, Let's Encrypt |
| 5 | 2027-01-13 | A restore on EKS, added to `tests/eks/run.sh`. It rides on the scheduled run of that day, so there is no extra run to pay for; the one of 2027-01-20 is the reserve | the same steps pass on kind daily | that a volume restores onto EBS at all, and how long it takes |
| 6 | **2027-01-22** | **The first run, started by the maintainer.** In the week of 18 January, not on the day of a scheduled run, and early enough to leave a day for a second attempt | the workflow's syntax and its order | the two numbers |
| 7 | 2027-01-29 | The bill for the day, read from the 30-day table once it has settled, against the estimate above | nothing | the real price |
| 8 | **2027-02-05** | **The write-up:** both numbers, the raw data, how the cut differs from a real failure, what failed on the way. ADR 14 gets a dated section and its new status; the README's limitation is rewritten to what was measured | that the numbers follow from the committed raw data, by running the checker on it | nothing |

**Before step 6 starts, all of these are true**, and the workflow checks the ones it can:

1. The sweeper has been seen deleting in region two.
2. The rehearsal on kind passes, and each planted fault has been seen to fail it.
3. A restore has passed on EKS in region one.
4. Both regions offer the pinned add-on builds and t4g.large, and have room for 4 vCPUs, one VPC and one Elastic IP.
5. The month's bill so far plus $15 is under $30: the worst case, and one teardown that has to be repeated.
6. The maintainer has approved ADR 14 and this price: done on 2026-12-23, up to $10.

If the date and one of these disagree, the date moves.

**If the first run fails**, it is still a result: the write-up says what failed and at which minute. If it recovers later than 60 minutes, the measured time is published and the target is not changed to fit it.

## Not verified

- The quotas this account has in us-west-2, and in us-east-1 today.
- Whether the pinned EKS add-on builds, metrics-server v0.9.0-eksbuild.13 among them, are offered in us-west-2.
- How long a volume restore takes on EKS, and how long the DNS change takes. Neither has been measured here.
- How fast deleting a network ACL rule takes effect. AWS's page gives no time. The markers that still get through count as written, so a slow cut makes the RPO longer, not shorter.
- How much traffic one install pulls. The correction above comes from the bill, not from a measurement of gigabytes.
- Whether the delete-only role's missing rights really stop a sweep.
