# aws-eks-reference-platform

[![kind e2e](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/workflows/kind-e2e.yml/badge.svg)](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/workflows/kind-e2e.yml)
[![Verification](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/workflows/verification.yml/badge.svg)](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/workflows/verification.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/heyvaldemar/aws-eks-reference-platform/badge)](https://scorecard.dev/viewer/?uri=github.com/heyvaldemar/aws-eks-reference-platform)
[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/15462/badge)](https://www.bestpractices.dev/projects/15462)
[![e2e, last 30 days](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Fheyvaldemar%2Faws-eks-reference-platform%2Fstatus%2Fbadge-days.json)](https://github.com/heyvaldemar/aws-eks-reference-platform/blob/status/status.json)
[![checks](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Fheyvaldemar%2Faws-eks-reference-platform%2Fstatus%2Fbadge-checks.json)](https://github.com/heyvaldemar/aws-eks-reference-platform/blob/status/status.json)
[![EKS on AWS, last 30 days](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Fheyvaldemar%2Faws-eks-reference-platform%2Fstatus%2Feks%2Fbadge-days.json)](https://github.com/heyvaldemar/aws-eks-reference-platform/blob/status/eks/status.json)
[![EKS checks](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Fheyvaldemar%2Faws-eks-reference-platform%2Fstatus%2Feks%2Fbadge-checks.json)](https://github.com/heyvaldemar/aws-eks-reference-platform/blob/status/eks/status.json)
[![EKS run cost](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Fheyvaldemar%2Faws-eks-reference-platform%2Fstatus%2Feks%2Fbadge-run-cost.json)](https://github.com/heyvaldemar/aws-eks-reference-platform/blob/status/eks/status.json)

The second row of badges is not typed by hand: it is the last 30 days of the kind e2e workflow on main and of the EKS run on AWS (its checks, and its cost from the teardown's own report), rewritten after every run by [`.github/workflows/status.yml`](.github/workflows/status.yml) into the [`status`](https://github.com/heyvaldemar/aws-eks-reference-platform/tree/status) branch. A day counts as green by its last run; the run count beside it keeps the failed ones in view. The branch also counts the scheduled runs apart, and how many of them passed in a row: a cadence word rests on those, never on a run started by hand.

A reference Kubernetes platform for Amazon EKS: Terraform for the cluster, Argo CD for everything on it, and a test suite that proves what the platform does instead of describing it. It is a reference architecture, not a product, and it does not run in production anywhere.

The whole platform is **tested daily on kind**, on a GitHub runner, at no cloud cost. The EKS path is tested against a mocked AWS provider on every change, and **applied to a real AWS account**: the first run that passed, by hand on 2026-10-15, brought every Application up on EKS 1.37, passed 14 checks against AWS and destroyed everything it made ([EKS](#eks)). It also runs on AWS on a schedule: the first scheduled run, on 2026-10-21 ([run 39552880368](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/39552880368), commit [`aef3ae3`](https://github.com/heyvaldemar/aws-eks-reference-platform/commit/aef3ae3)), applied the same Terraform, passed 14 of 14 checks against AWS and cost about $0.14 by the teardown's own estimate ([ADR 9](docs/decisions/0009-kind-daily-eks-by-hand.md)), which leaves out data processing: on the AWS bill a passing run costs about $0.50 ([What it would cost](#what-it-would-cost)). The scheduled runs of 28 October and 4 November passed too. The run of 11 November 2026 ([run 42981638335](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/42981638335), commit [`71440e7`](https://github.com/heyvaldemar/aws-eks-reference-platform/commit/71440e7)) failed, the first scheduled run on v1.3.1's pins: they had brought an operator image whose index has no arm64, and every check before AWS runs on amd64 ([EKS](#eks)). A run started by hand that night on v1.3.3, which fixed the image ([run 43119033426](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/43119033426), commit [`3f2dff1`](https://github.com/heyvaldemar/aws-eks-reference-platform/commit/3f2dff1)), ran the fixed operator on the arm64 nodes and failed on a second defect, the load balancer controller's webhook certificate ([EKS](#eks)). A run started by hand the next day on v1.3.4, which fixed that ([run 43268704872](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/43268704872), commit [`10cc525`](https://github.com/heyvaldemar/aws-eks-reference-platform/commit/10cc525)), passed 14 of 14 checks with all 19 Applications Synced and Healthy. The scheduled run of 18 November 2026 ([run 44267765979](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/44267765979), commit [`04cbcc5`](https://github.com/heyvaldemar/aws-eks-reference-platform/commit/04cbcc5)) passed 14 of 14 checks, the first scheduled run since those fixes. The scheduled run of 2 December passed too ([run 46987655299](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/46987655299)). Three scheduled runs have failed since: 25 November ([run 45589271862](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/45589271862)), 13 of 14 checks, the Gateway's certificate Ready and the load balancer serving nothing for ten minutes, cause not known; 9 December ([run 48304804308](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/48304804308)), the Gateway without an address and the load balancer controller's webhook rejecting a call with "x509: certificate signed by unknown authority"; and 16 December ([run 49795351458](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/49795351458)), the same step and the same error, whose diagnostics showed two different CAs, one in the controller's Secret and one in all eight webhooks ([EKS](#eks)). A run started by hand on main after the fix ([run 50579523345](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/50579523345), 20 December, commit [`7482f88`](https://github.com/heyvaldemar/aws-eks-reference-platform/commit/7482f88)) passed 14 of 14 checks with all 19 Applications Synced and Healthy, at about $0.17 by the teardown's estimate. The scheduled run of 23 December ([run 51273608373](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/51273608373), commit [`3c8db39`](https://github.com/heyvaldemar/aws-eks-reference-platform/commit/3c8db39)) and the one of 30 December ([run 52706784720](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/52706784720), commit [`912ab2c`](https://github.com/heyvaldemar/aws-eks-reference-platform/commit/912ab2c)) each passed 14 of 14 checks, the first two scheduled runs since the fix: the scheduled runs that passed in a row stand at two, and a run started by hand is not counted in them.

## What is proven, and how

Every line below is a check that fails the build when the claim stops being true, and every check is shown the violation it exists for, on purpose, so a check that cannot fail is caught too.

| Claim | Proof | When |
|---|---|---|
| The platform installs from Git onto an empty cluster | kind cluster, `bootstrap.sh`, every Argo CD Application `Synced` and `Healthy` | every change, daily |
| Every image that runs is pinned by digest | rendered manifests scanned, then every running pod | every change, daily |
| HTTPS through the Gateway, with a certificate from the platform CA | `curl` with the CA as the only trusted root | daily |
| A secret reaches a pod from the secret store | the value External Secrets synced, read back through the Gateway | daily |
| Admission refuses a tag-only image, a container without limits, a Deployment without probes, a privileged pod, a tenant namespace without Pod Security | five planted manifests, each refused by the policy named in it, and one compliant control that must be admitted | daily |
| Admission stays closed when Kyverno is down | the same plants with Kyverno's admission controller scaled to zero | daily |
| Network policies deny what they do not allow | three connections that must fail, with a control that must succeed | daily |
| A team is onboarded by adding one directory, and tenants are isolated | `apps/team-b`, made from `apps/_template`, answers on its own hostname, gets its own default-deny, is refused the store that serves another tenant's secrets, and its own Argo CD project refuses an Application aimed at `kube-system`, manifests aimed at the `demo` namespace and a RoleBinding to `admin`; its syncs run as an account the API server limits to the same kinds in its own namespace; the namespace and its quota are the platform's, not the team's | daily |
| Metrics are scraped and traces arrive | PromQL for the demo's targets and its span metrics | daily |
| The demo's SLO pages when it should | burn-rate rules unit-tested with promtool (a burn pages, a normal error rate does not), then the frontend is made to fail in the cluster and the page must fire | every change, daily |
| A deleted namespace comes back with its data | Velero backup, `kubectl delete namespace`, restore, then a marker written before the backup is read back | daily |
| An upgrade from the previous release keeps data | previous release installed, marker written, cluster moved to the new commit, marker read | every change, from the first release after v1.0.0 |
| The EKS Terraform keeps its security posture | `terraform test` on a mocked plan; 40 planted violations, each must fail it | every change |
| Manifests are valid for Kubernetes 1.37 and use no removed API | kubeconform against the CRDs the platform installs, pluto; 47 planted violations across all static checks | every change |
| Every pinned image runs on the nodes it would land on | each digest's manifest, read from its registry (for `public.ecr.aws`, from a committed copy that hashes to the digest, while the registry says by `HEAD` that it still holds it), must list linux/amd64 for kind and, for EKS, the architecture of the system nodes' AMI and every one the Karpenter NodePools allow; planted: the operator image of the 11 November run, a NodePool allowing s390x, a pin with no copy, and a repository without its digest | every change |
| A value a chart makes on each render reaches the cluster once | each environment rendered a second time; every field that differs must be in its Application's `ignoreDifferences`, with `RespectIgnoreDifferences=true`. Today none differs: the load balancer controller's webhook CA and certificate come from cert-manager, not from the chart's `genCA`; planted: the controller back on `genCA` | every change |
| One webhook's outage cannot stop a whole kind | no rendered webhook that fails closed may match every Service, Pod, Secret, ConfigMap, Namespace, ServiceAccount or workload in the cluster unless objects opt in by label; planted: the load balancer controller's Service webhook turned back on | every change |
| Argo CD judges the policies' health rightly | Argo CD's own health command, in the pinned image with the rendered argocd-cm, on five policy statuses: a policy whose VAP was generated is Healthy, since Kyverno 1.20 marks its WebhookConfigured condition True (the fix for [kyverno#17088](https://github.com/kyverno/kyverno/issues/17088)); a policy missing permissions, or missing from the webhook without a VAP, is Degraded; and a health override that calls them all Healthy is caught | every change |
| No pin silently falls behind | every chart, image, tool and provider compared with upstream | weekly |
| A pin its own project calls critical or high is reported | each watched project's security advisories at its repository, against the pinned version, and not being able to ask fails too (`scripts/check-advisories.py`, `advisories.json`). kubectl, the kind node image and the rate limit service are not watched: there is nothing to read there, or no version to compare | daily |
| The hands-on guide works as written | its three break-and-fix exercises run with every symptom, diagnosis and fix checked | weekly, and on any change to the guide |

The e2e suite is [`tests/e2e/run.sh`](tests/e2e/run.sh); the static checks are [`scripts/validate.sh`](scripts/validate.sh).

## Architecture

```mermaid
flowchart LR
  git[(this repository<br/>at one commit)]
  subgraph cluster[EKS or kind]
    argocd[Argo CD]
    secret[cluster Secret<br/>labels and annotations]
    subgraph platform[add-ons, one ApplicationSet each]
      eg[Envoy Gateway]
      cm[cert-manager]
      eso[External Secrets]
      kyv[Kyverno]
      prom[Prometheus and Grafana]
      otel[OpenTelemetry Collector]
      vel[Velero]
      karp[Karpenter, EKS]
      lbc[LB Controller, EKS]
      edns[ExternalDNS, EKS]
    end
    subgraph demo[demo tenant]
      fe[frontend]
      be[backend + volume]
    end
  end
  user((client)) -->|HTTPS| eg -->|HTTPRoute| fe & be
  git --> argocd
  secret --> argocd --> platform & demo
  eso -.-> sm[(Secrets Manager<br/>or fake store)]
  vel -.-> s3[(S3<br/>or SeaweedFS)]
  fe & be -.->|OTLP| otel --> prom
```

**How a cluster is described.** One Argo CD cluster Secret per cluster. Its labels say which add-ons it gets (`enable_karpenter: "true"`), its annotations carry what differs between clusters (domain, region, bucket, the commit to run). Each add-on is an ApplicationSet that generates an Application for every cluster with its label, templated from those annotations. The files are [`platform/clusters/kind.env`](platform/clusters/kind.env) and [`eks.env`](platform/clusters/eks.env); `bootstrap/bootstrap.sh` turns one into the Secret.

**How a cluster is pinned.** The Secret's `platform_revision` annotation is a commit. Every Application reads this repository at that commit, and every chart at one exact version. Nothing follows a branch, and a check fails the build if anything tries.

**On EKS**, the same platform plus Karpenter (Graviton and Spot first), the AWS Load Balancer Controller (an NLB in front of Envoy), ExternalDNS and Let's Encrypt over Route 53. Each controller gets its AWS permissions through EKS Pod Identity, bound to one namespace and service account in Terraform; no role ARN appears in any Kubernetes manifest.

| | kind | EKS |
|---|---|---|
| Ingress | Envoy behind a ClusterIP, reached with `kubectl port-forward` | Envoy behind an internet-facing NLB |
| Certificates | the platform's own CA | Let's Encrypt, DNS-01 in Route 53 |
| Secret store | External Secrets' fake provider | AWS Secrets Manager |
| Backup target | SeaweedFS in the cluster | S3, KMS-encrypted, versioned |
| Capacity | one node | a Graviton system node group, then Karpenter |

## Quickstart on kind

You need Docker with about 4 CPUs and 8 GB of memory for its VM, `make`, `git`, `curl` and Python 3 with PyYAML. Everything else is downloaded into `.cache/bin` at a pinned version and verified by sha256 ([`tools.lock`](tools.lock)).

```bash
git clone https://github.com/heyvaldemar/aws-eks-reference-platform.git
cd aws-eks-reference-platform
make up      # kind cluster, Argo CD, then the platform from Git: 6 to 10 minutes
make test    # every e2e check against it
```

To look around:

```bash
make tunnel  # https://demo.platform.test:8443, trusting ./platform-ca.crt
make ui      # Argo CD at https://localhost:8080
```

To remove everything:

```bash
make down
```

`make up` installs from GitHub at the commit you have checked out, so that commit has to be pushed. On a fork, Argo CD reads the fork.

To add a team of your own, see [docs/onboarding-a-tenant.md](docs/onboarding-a-tenant.md): one directory, one pull request.

Then break it on purpose: [docs/hands-on.md](docs/hands-on.md) has three exercises (a policy change that blocks deploys, a 503 behind the Gateway, a restore that said Completed), each diagnosed and fixed with `kubectl`.

## EKS

The Terraform in [`terraform/`](terraform/) creates a VPC over three zones, EKS 1.37 with access entries only and KMS-encrypted Secrets, a Graviton system node group with IMDSv2 and a metadata hop limit of one, the managed add-ons, Pod Identity roles for six controllers, Karpenter's node role and interruption queue, the Velero bucket and the Route 53 zone. `terraform test` checks those properties against a mocked provider on every change.

**Validated on AWS.** On 2026-10-15, [run 38695231460](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/38695231460) on commit [`7040995`](https://github.com/heyvaldemar/aws-eks-reference-platform/commit/7040995) applied the Terraform (101 resources), installed the platform from that commit, waited until all 19 Applications were Synced and Healthy, and passed every check in [`tests/eks/run.sh`](tests/eks/run.sh): the admission plants refused and the control admitted, both system nodes IMDSv2-only with a hop limit of one, the Gateway's Let's Encrypt (staging) certificate issued by DNS-01 in the delegated zone and served by the network load balancer, Karpenter's NodePool and EC2NodeClass ready, a Velero backup completed into its S3 bucket. Then it destroyed everything, searched the account for anything tagged with its run ID or its cluster, found nothing, and estimated its own cost at about $0.20 for 0.81 hours (list prices, before data transfer). It runs every Wednesday, in a member account that holds nothing but validation runs: this platform's and, since October 2026, those of two other repositories of the maintainer's, under one $30 kill-switch, with a daily delete-only sweeper for this platform's runs ([ADR 10](docs/decisions/0010-aws-validation-runs.md)).

What the first seven runs found, none of which a mocked provider or kind could show, each fixed with a check that now catches it:

- **GitHub's OIDC subject changed.** Repositories created after 15 July 2026 get `repo:owner@ID/name@ID`; trust policies written for `repo:owner/name` refuse every run (`subject_repository` in the bootstrap).
- **A name past an AWS limit.** An EventBridge rule reached 74 characters once the cluster name carried a run ID; a test now checks every name at the longest cluster name allowed.
- **Argo CD could not read the cluster.** EKS 1.37's default metrics-server add-on is built with Go 1.27, and the cluster's OpenAPI document then fails as protobuf, the format Argo CD reads ([metrics-server#1868](https://github.com/kubernetes-sigs/metrics-server/issues/1868)). The add-on is held on its last Go 1.26 build, and the bootstrap checks the document the way Argo CD reads it.
- **Teardown order.** Deleting Argo CD's root Application removed the load balancer controller before the Gateway's Service, and a load balancer outlived the cluster. Teardown now stops Argo CD first and deletes from AWS's side, by the controllers' tags, whatever is left.

The scheduled run of 11 November 2026 ([run 42981638335](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/42981638335)) found one more. The pins of v1.3.1 (kube-prometheus-stack 93.1.0, commit [`8a5004a`](https://github.com/heyvaldemar/aws-eks-reference-platform/commit/8a5004a)) had brought prometheus-operator v0.95.1, whose image index lists five manifests, every one for linux/amd64 (upstream's own report: [prometheus-operator#8953](https://github.com/prometheus-operator/prometheus-operator/issues/8953)). The Graviton system nodes could not pull it, kube-prometheus-stack stayed OutOfSync and Degraded while the other 18 Applications were Synced and Healthy, and the run tore down what it had made. Every check before AWS had passed, because every runner here is amd64. The pin moved to v0.95.2, and `scripts/check-platforms.py` now reads each pinned digest's platforms from its registry on every change and fails when one lacks an architecture the nodes run.

A run started by hand that night on v1.3.3 ([run 43119033426](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/43119033426), on `3f2dff1`) showed the operator fixed, Running on both arm64 nodes, and found the next defect. The AWS Load Balancer Controller's chart makes its webhook CA, certificate and key anew on every render. A later sync applied a second render's Secret and `caBundle`, while the controller's pods, started on the first Secret, kept serving the first certificate; which sync it was, the run's evidence does not keep. Its Service webhook then rejected every Service in the cluster ("x509: certificate signed by unknown authority"), so cert-manager, external-secrets and Kyverno never got the Services their own webhooks answer on, and 13 of 19 Applications stayed OutOfSync. Every release so far is exposed to it: the chart has made its certificate this way since v1.0.0, and the runs that passed, on 15 and 21 October and on 28 October and 4 November, passed on the order things happened to start in. The Application now keeps the pair its first sync made (`ignoreDifferences` with `RespectIgnoreDifferences=true`), and `scripts/check-render-drift.py` renders each environment twice on every change and fails on any field that differs and is not held that way. The Service webhook is off as well: it only set the load balancer class, which the Gateway's Service now names itself, and `scripts/check-webhooks.py` fails if a rendered webhook that fails closed matches a whole kind again. kind runs no load balancer controller, so only AWS can show this fix. A run started by hand on v1.3.4 on 12 November ([run 43268704872](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/43268704872)) passed: the controller synced again three minutes after its first sync, as in the run that failed, and no webhook call failed. The scheduled run of 18 November ([run 44267765979](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/44267765979)), the first on schedule to carry it, passed 14 of 14 checks. It did not hold. The scheduled runs of 9 and 16 December stopped at the Gateway, which got no address, because the controller's webhook rejected the certificate with the same error. The diagnostics of 16 December ([run 49795351458](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/49795351458)) showed why: the Secret's CA (fingerprint `19:5B…`) and the CA in the `caBundle` of all eight webhooks (`90:A9…`) were two different CAs with one name, and the Secret and the webhook configurations had been created five seconds apart; the pods served the Secret's certificate and the webhooks did not trust it. The 9 December artifact has no certificate comparison, only the Gateway without an address and the same error. v1.3.5 takes the webhook's CA and certificate from cert-manager (`enableCertManager`, its cainjector copying the CA to the webhooks) and drops the `ignoreDifferences`: two renders of the chart are the same and hold no Secret. The run started by hand on main ([run 50579523345](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/50579523345), commit [`7482f88`](https://github.com/heyvaldemar/aws-eks-reference-platform/commit/7482f88), 20 December) shows one CA (`F9:7B…`) in the Secret and in all eight webhooks, each verifying the certificate the pod serves, and it passed 14 of 14 checks.

The targets exist and refuse to run without an explicit `CONFIRM_SPEND=yes`:

```bash
make eks-plan DOMAIN=platform.example.com                    # a plan, no spend
make eks-up   DOMAIN=platform.example.com CONFIRM_SPEND=yes
make eks-down CONFIRM_SPEND=yes
```

`eks-down` deletes what the cluster created in AWS (the load balancer, the volumes) before `terraform destroy` removes the network under them.

[`terraform/region-two/`](terraform/region-two/) holds the second region of [ADR 14](docs/decisions/0014-second-region-pilot-light.md), planned against a mocked provider and never applied. An account that turns its replication on (`second_region`) has to pass it on every later apply, `make eks-up` included (`TF_VAR_second_region`): without it the replication, its role and the secret's replica are removed.

### What it would cost

An estimate from AWS list prices for us-east-1, not a measured bill. Check the [AWS Pricing Calculator](https://calculator.aws/) before relying on it.

| Item | Per hour | Per month (730 h) |
|---|---|---|
| EKS control plane, standard support | $0.10 | $73 |
| 2 × t4g.large system nodes | $0.134 | $98 |
| 1 NAT gateway, before traffic | $0.045 | $33 |
| Network Load Balancer, before capacity units | $0.0225 | $16 |
| EBS gp3, KMS keys, Route 53 zone, one secret | | about $16 |
| **Before workloads, logs and traffic** | **about $0.32** | **about $235** |

Not in the table: Karpenter's nodes for workloads (Spot first), NAT and load balancer data processing, and CloudWatch Logs ingestion, where the control plane's audit log is usually the largest line. The cluster is pinned to standard support: when 1.37 leaves it, EKS will not move the cluster to extended support at six times the control plane price; it has to be upgraded.

**On the bill.** A run's teardown estimates its cost from resource-hours and list prices, and the bill is higher. On the two days a passing scheduled run was all that ran in the account, 28 October and 4 November 2026, the account's bill for the day, before credits, stood at $0.49 and $0.52 when the sweeper read it again on 13 November ([run 43447026743](https://github.com/heyvaldemar/aws-eks-reference-platform/actions/runs/43447026743)), a cent of each the sweeper's own Cost Explorer requests, against estimates of $0.16; the readings of the next day had been within a cent of that. Most of the difference is in the bill's "EC2 - Other" line, $0.36 and $0.39: NAT gateway data processing ($0.16 and $0.18) and regional data transfer ($0.09 and $0.11), which the estimate leaves out, and NAT gateway hours and volumes, which it counts. A passing run costs about $0.50 on the bill. A reading of the next day can still fall short of the bill, which is why the sweeper's summary also holds the last 30 days as the bill stands ([ADR 10](docs/decisions/0010-aws-validation-runs.md#the-bill-2026-11-13)).

## Known limitations

- **Proven daily on kind, run weekly on AWS, never at scale.** The full suite runs on a one-node kind cluster every day; the EKS run, scheduled since 2026-10-21 and by hand before a release, applies the real Terraform with two system nodes and the demo tenants, so nothing here is measured at production scale or under load.
- **One cluster, one region.** No multi-cluster fleet, no failover between regions; Argo CD and the platform add-ons run in the cluster they manage.
- **No runtime detection and no encryption between pods.** Admission and network policy decide what starts and what talks; nothing watches what a running container does, and traffic inside the cluster is plain.
- **No SSO.** Argo CD and Grafana are reached by port-forward with an admin password from the cluster.
- **Images are pinned, not verified.** Digests pin bytes; signatures, provenance and scans are checked by [kubernetes-supply-chain-admission](https://github.com/heyvaldemar/kubernetes-supply-chain-admission), not here.

The [threat model](docs/threat-model.md) lists each of these with what would close it.

## Repository

```text
platform/clusters/    one file per kind of cluster: labels and annotations
platform/appsets/     one ApplicationSet per add-on, plus the AppProject
platform/tenant/      what the platform owns per tenant: namespace, quota, Argo CD project
platform/values/      per add-on: images.yaml (pins), common.yaml, kind.yaml, eks.yaml
manifests/            the platform's own configuration (Gateway, issuers, secret store)
policies/             Kyverno policies, each with a test that shows it a violation
apps/                 tenants, one directory each: demo (every e2e check), team-b, _template
bootstrap/            installs Argo CD once and hands the cluster to it
terraform/            the EKS cluster and what it needs in AWS
tools/kubectl-tenant/ a kubectl plugin in Go: make a tenant from the template, check it before review
tests/e2e/            the checks against a running cluster
tests/static/         the planted violations for the static checks
scripts/              render, validate, freshness, diagnostics
docs/                 decisions, runbooks, the hands-on guide, the engagement pack
```

## Decisions and runbooks

[`docs/decisions/`](docs/decisions/) records why each choice was made and what was given up for it, from Karpenter over EKS Auto Mode to policies the API server enforces natively. Each ends with how the choice would be explained to a customer.

Runbooks: [upgrade](docs/runbooks/upgrade.md), [rollback](docs/runbooks/rollback.md), [restore](docs/runbooks/restore.md), [incident](docs/runbooks/incident.md).

The [engagement pack](docs/engagement/) is what a customer adopting the platform would be handed, written for one fictional customer: an executive summary, discovery questions, a success plan whose every acceptance criterion is a check in this repository, an adoption plan from Docker Compose to tenants, sizing with the arithmetic shown, and the handover.

The [threat model](docs/threat-model.md) lists every threat the platform defends against with the check that proves the control, and the residual risks it does not cover. The [Well-Architected review](docs/well-architected.md) reads the platform against the six AWS pillars, with the evidence and the gaps for each.

## Supply chain

Every container image, in the charts and in this repository, is pinned by digest, and the build fails on one that is not. GitHub Actions are pinned by commit SHA, CLI tools by sha256, Terraform providers by the lockfile. A weekly job compares every pin with upstream. Each release carries an archive of the tagged tree, a keyless Cosign signature over it and SLSA provenance; verifying one needs nothing from this repository:

```bash
cosign verify-blob aws-eks-reference-platform-<tag>.tar.gz \
  --bundle aws-eks-reference-platform-<tag>.tar.gz.sigstore.json \
  --certificate-identity-regexp '^https://github.com/heyvaldemar/aws-eks-reference-platform/' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

## Next to it

[kubernetes-ai-agent-sandbox](https://github.com/heyvaldemar/kubernetes-ai-agent-sandbox) narrows the same ideas to one question: what an AI agent that has been talked into something can reach. Agent pods run on gVisor, reach their tools only through an MCP server that knows which agent is calling and holds the credentials no agent pod may carry, and the API server refuses an agent workload that is not set up that way; a demo agent fooled on purpose proves it on every change.

[kubernetes-supply-chain-admission](https://github.com/heyvaldemar/kubernetes-supply-chain-admission) shows how to close the largest open risk in this platform's threat model; this platform does not run it. Its cluster runs an image only if that repository's own build signed it and attached provenance, an SBOM and a scan that lists its OS packages and found nothing critical. While Kyverno is down, the API server itself refuses every new pod in the verified namespace.

[kubernetes-postgres-recovery](https://github.com/heyvaldemar/kubernetes-postgres-recovery) is the database a tenant would run here, with the backups this platform's Velero cannot give it. A volume snapshot of a running PostgreSQL is crash-consistent at best and has nothing between two snapshots; CloudNativePG archives WAL to a bucket, and a daily drill restores to a second before a `DROP TABLE`, fails over under writes with no acknowledged write lost, and rebuilds from the bucket alone.

## Questions, bugs and changes

Open an [issue](https://github.com/heyvaldemar/aws-eks-reference-platform/issues) for a bug, a question or an idea. Security reports go privately, as [SECURITY.md](SECURITY.md) describes. Changes are welcome as pull requests: CI runs the same checks on them as on main, and a change ships with the check that proves it.

## How this is built

One maintainer and an AI agent. The agent writes most of the code; the decisions are mine, and so is the verification. Nothing merges on the agent's report that it works: it merges on the checks above, and each of those has been shown the failure it exists to catch. The rules the agent works under are in [AGENTS.md](AGENTS.md). Two of the platform's design choices came from checks failing during the build: a Velero restore that reported Completed with an empty volume, and Kyverno policies that let everything through while Kyverno was down.

## License

[MIT](LICENSE)
