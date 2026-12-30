#!/usr/bin/env bash
# tests/e2e/run.sh - prove the running platform does what the README says.
#
# Runs against the cluster in the current kubeconfig, after
# scripts/wait-for-platform.sh has seen every Application Synced and Healthy.
# Each check states what it proves; together they are the claim "tested daily
# on kind". Every refusal is paired with a control that must be accepted, so
# a check cannot pass because something refuses everything.
#
#   1. every running image is pinned by digest
#   2. namespaces enforce the Pod Security level they declare
#   3. the Gateway serves demo.<domain> over HTTPS with the platform CA's
#      certificate, redirects HTTP, and shows a value from the secret store
#   4. admission refuses each planted violation in tests/e2e/plants and
#      admits the compliant control, and keeps refusing them with Kyverno's
#      admission controller scaled to zero (the policies are compiled into
#      native ValidatingAdmissionPolicies); Argo CD then brings Kyverno back
#   5. connections the network policies do not allow are refused, and the
#      object store takes none from a pod that is not one of its two clients
#   5b. a second tenant (apps/team-b, made from apps/_template) is served on
#      its own hostname, gets its own default-deny, and cannot read secrets
#      through the store the platform reserves for another tenant; its Argo
#      CD project refuses an Application aimed at kube-system, manifests
#      aimed at the demo namespace and a RoleBinding to admin; its syncs run
#      as an account the API server limits to the same kinds in team-b; and
#      its namespace belongs to the platform
#   6. metrics are scraped and traces arrive as span metrics; the demo's SLO
#      rules are loaded, its dashboard is in Grafana, and when the frontend
#      fails the fast-burn alert really fires
#   7. Velero backs up the demo tenant, the namespace and its volume are
#      deleted, and the restore brings back the marker written before the
#      backup
#   8. Argo CD resolves a release tag of this repository with the credential
#      the cluster holds
#
# Needs kubectl, curl and python3. Writes a summary to $GITHUB_STEP_SUMMARY
# when it is set.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
DOMAIN="${DOMAIN:-platform.test}"
HOST="demo.$DOMAIN"
HTTPS_PORT=28443 HTTP_PORT=28080
WORK="$(mktemp -d)"
PF_PID=""
results=()
failed=0

# shellcheck disable=SC2329  # called by the EXIT trap
cleanup() {
  # Never leave an Application with auto-sync off, whatever failed.
  for app in kyverno tenant-demo demo; do
    kubectl -n argocd patch application "$app" --type merge \
      -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}' >/dev/null 2>&1
  done
  [ -n "$PF_PID" ] && { kill "$PF_PID"; wait "$PF_PID"; } 2>/dev/null
  kubectl delete namespace e2e-probe --ignore-not-found --wait=false >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT

pass() { results+=("PASS  $1"); printf '  ok    %s\n' "$1"; }
fail() { results+=("FAIL  $1"); printf '  FAIL  %s\n' "$1"; failed=1; }
step() { printf '\n== %s\n' "$*"; }

# curl through a port-forward to the Envoy proxy, with the name resolving to it
# and the platform CA as the only trusted root. A port-forward can die under
# load or when the pod behind it goes away, and a dead one looks exactly like
# a broken platform, so every call checks it first and restarts it if needed.
tunnel_ok() {
  [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --resolve "$HOST:$HTTPS_PORT:127.0.0.1" \
    --cacert "$WORK/ca.crt" "https://$HOST:$HTTPS_PORT/healthz" 2>/dev/null)" != 000 ]
}
ensure_tunnel() { tunnel_ok || { start_port_forward && tunnel_ok; }; }
gw() {
  ensure_tunnel >/dev/null 2>&1
  curl -sS --max-time 10 --resolve "$HOST:$HTTPS_PORT:127.0.0.1" --cacert "$WORK/ca.crt" "$@"
}

start_port_forward() {
  local svc
  svc="$(kubectl -n envoy-gateway-system get svc \
    -l gateway.envoyproxy.io/owning-gateway-name=platform,gateway.envoyproxy.io/owning-gateway-namespace=gateway \
    -o jsonpath='{.items[0].metadata.name}')"
  [ -n "$svc" ] || return 1
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  kubectl -n envoy-gateway-system port-forward "svc/$svc" "$HTTPS_PORT:443" "$HTTP_PORT:80" >"$WORK/pf.log" 2>&1 &
  PF_PID=$!
  for _ in $(seq 1 30); do
    (exec 3<>"/dev/tcp/127.0.0.1/$HTTPS_PORT") 2>/dev/null && return 0
    sleep 1
  done
  return 1
}

prom() {  # prom <PromQL> -> the first sample's value, or empty
  local q
  q="$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1], safe=""))' "$1")"
  kubectl get --raw "/api/v1/namespaces/monitoring/services/http:kube-prometheus-stack-prometheus:9090/proxy/api/v1/query?query=$q" 2>/dev/null |
    python3 -c 'import json,sys
r=json.load(sys.stdin)["data"]["result"]
print(r[0]["value"][1] if r else "")' 2>/dev/null
}

controller() {  # restarts and last termination of Argo CD's application controller
  kubectl -n argocd get pods -l app.kubernetes.io/name=argocd-application-controller -o jsonpath='{range .items[*]}{.metadata.name}: {.status.containerStatuses[0].restartCount} restarts, last ended {.status.containerStatuses[0].lastState.terminated.reason} {.status.containerStatuses[0].lastState.terminated.finishedAt}{" "}{end}' 2>/dev/null
}

controller_history() {  # starts and back-offs of the controller's pods, as far as events go back
  kubectl -n argocd get events -o json 2>/dev/null | python3 -c '
import json, sys
started = backoff = 0
for e in json.load(sys.stdin)["items"]:
    if not e["involvedObject"].get("name", "").startswith("argocd-application-controller-"):
        continue
    n = e.get("count") or (e.get("series") or {}).get("count") or 1
    if e["reason"] == "Started":
        started += n
    elif e["reason"] == "BackOff":
        backoff += n
print("started %d times and backed off %d times in the last hour of events" % (started, backoff))' 2>/dev/null
}

# Not a check: how Argo CD's controller came through the install or the
# upgrade before this. On 27 October an upgrade took 21 minutes to converge
# where a fresh install of the same commit took 7, and a passing run said
# nothing about whether the controller had been killed on the way. Its pod is
# replaced during an upgrade, so the events count what the pod no longer can.
printf 'Argo CD application controller: %s; %s\n' "$(controller)" "$(controller_history)"

# --- 1 -----------------------------------------------------------------------
step "1. every running image is pinned by digest"
# kube-system and local-path-storage come with the kind node image, which is
# itself pinned by digest in kind/cluster.yaml.
unpinned="$(kubectl get pods -A -o json | python3 -c '
import json,sys
skip={"kube-system","local-path-storage"}
for p in json.load(sys.stdin)["items"]:
    ns=p["metadata"]["namespace"]
    if ns in skip: continue
    for c in p["spec"].get("initContainers",[])+p["spec"]["containers"]:
        if "@sha256:" not in c["image"]: print(ns, p["metadata"]["name"], c["image"])')"
if [ -z "$unpinned" ]; then pass "running images: all pinned by digest"; else fail "running images without a digest:"$'\n'"$unpinned"; fi

# --- 2 -----------------------------------------------------------------------
step "2. Pod Security levels"
for pair in demo=restricted team-b=restricted gateway=restricted argocd=restricted monitoring=restricted \
            kyverno=restricted cert-manager=restricted external-secrets=restricted \
            envoy-gateway-system=restricted object-store=restricted velero=privileged; do
  ns="${pair%%=*}" want="${pair#*=}"
  got="$(kubectl get namespace "$ns" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}' 2>/dev/null)"
  if [ "$got" = "$want" ]; then pass "namespace $ns enforces $want"; else fail "namespace $ns enforces '${got:-nothing}', expected $want"; fi
done

# --- 3 -----------------------------------------------------------------------
step "3. the Gateway, its certificate and the secret store"
kubectl -n cert-manager get secret platform-ca -o jsonpath='{.data.ca\.crt}' | base64 -d >"$WORK/ca.crt"
if ! start_port_forward; then
  fail "could not port-forward to the Envoy proxy"
else
  body="$(gw "https://$HOST:$HTTPS_PORT/" 2>"$WORK/curl.err")"
  if [ -n "$body" ]; then
    pass "https://$HOST answers, with a certificate the platform CA signed"
  else
    fail "https://$HOST did not answer: $(cat "$WORK/curl.err")"
  fi
  want="$(kubectl -n demo get secret demo-message -o jsonpath='{.data.message}' | base64 -d)"
  got="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("message",""))' "$body" 2>/dev/null)"
  if [ -n "$want" ] && [ "$got" = "$want" ]; then
    pass "the frontend shows the message External Secrets synced from the store"
  else
    fail "the frontend's message is '$got', the store holds '$want'"
  fi
  code="$(curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 10 \
    --resolve "$HOST:$HTTP_PORT:127.0.0.1" "http://$HOST:$HTTP_PORT/")"
  case "$code" in
    "301 https://$HOST"*) pass "plain HTTP answers with a redirect to HTTPS" ;;
    *) fail "plain HTTP answered '$code', expected a 301 to https://$HOST" ;;
  esac
fi

# --- 4 -----------------------------------------------------------------------
step "4. admission: each planted violation is refused, the control is admitted"
plants() {  # plants <label>: every plant refused as expected, the control admitted
  local plant name expect out rc
  for plant in "$HERE"/plants/*.yaml; do
    name="$(basename "$plant" .yaml)"
    expect="$(sed -n 's/^# expect: //p' "$plant")"
    out="$(kubectl apply --dry-run=server -f "$plant" 2>&1)"
    rc=$?
    if [ "$expect" = admitted ]; then
      if [ $rc -eq 0 ]; then pass "$1$name: admitted"; else fail "$1$name was refused: $out"; fi
    elif [ $rc -ne 0 ] && grep -q "$expect" <<<"$out"; then
      pass "$1$name: refused by $expect"
    else
      fail "$1$name: expected a refusal by '$expect', got (rc=$rc): $out"
    fi
  done
}

plants ""

step "4b. the same refusals with Kyverno's admission controller stopped"
for vp in $(kubectl get validatingpolicies.policies.kyverno.io -o jsonpath='{.items[*].metadata.name}'); do
  if kubectl get validatingadmissionpolicy "vpol-$vp" >/dev/null 2>&1; then
    pass "$vp is compiled into a ValidatingAdmissionPolicy the API server enforces"
  else
    fail "$vp has no ValidatingAdmissionPolicy; only a Kyverno webhook enforces it"
  fi
done
kubectl -n argocd patch application kyverno --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}' >/dev/null
kubectl -n kyverno scale deployment kyverno-admission-controller --replicas=0 >/dev/null
kubectl -n kyverno wait --for=delete pod -l app.kubernetes.io/component=admission-controller --timeout=180s >/dev/null 2>&1
if kubectl get validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg >/dev/null 2>&1; then
  echo "  (Kyverno's resource webhook is still registered)"
else
  echo "  (Kyverno removed its resource webhook when it stopped)"
fi
plants "Kyverno down: "
kubectl -n argocd patch application kyverno --type merge \
  -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}' >/dev/null
back=""
for _ in $(seq 1 60); do
  back="$(kubectl -n kyverno get deployment kyverno-admission-controller -o jsonpath='{.status.availableReplicas}' 2>/dev/null)"
  [ "${back:-0}" -ge 1 ] && break
  sleep 5
done
if [ "${back:-0}" -ge 1 ]; then pass "Argo CD brought Kyverno's admission controller back from zero"; else
  fail "Kyverno's admission controller is still at zero after auto-sync was turned back on"
fi
for _ in $(seq 1 30); do
  kubectl get validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg >/dev/null 2>&1 && break
  sleep 5
done

# --- 5 -----------------------------------------------------------------------
step "5. network policies: what is not allowed is refused"
kubectl apply -f "$HERE/probe.yaml" >/dev/null
kubectl -n e2e-probe wait pod/probe --for=condition=Ready --timeout=120s >/dev/null
try() {  # try <namespace> <workload> <url>: exit 0 when the call succeeds
  kubectl -n "$1" exec "$2" -- podcli check http "$3" --timeout=3s --retry=0 >/dev/null 2>&1
}
if try e2e-probe probe "http://kube-prometheus-stack-prometheus.monitoring.svc.cluster.local:9090/-/ready"; then
  pass "control: the probe pod can make HTTP calls to a namespace without policies"
  if try e2e-probe probe "http://backend.demo.svc.cluster.local:9898/healthz"; then
    fail "a pod in another namespace reached the demo backend"
  else
    pass "a pod in another namespace cannot reach the demo backend"
  fi
else
  fail "control: the probe pod cannot make any HTTP call, so the refusals below would prove nothing"
fi
if try demo deploy/frontend "http://backend.demo.svc.cluster.local:9898/healthz"; then
  fail "the frontend reached the backend, which no policy allows"
else
  pass "the frontend cannot reach the backend (no policy allows it)"
fi
if try demo statefulset/backend "https://github.com"; then
  fail "the backend reached the internet"
else
  pass "the backend cannot reach the internet"
fi

# The object store (manifests/object-store) is Velero's and nothing else's.
# The probe dials the pod itself, on the ports SeaweedFS opens whether they are
# used or not: S3, Iceberg, Lance, filer, master and volume. Step 7's backup
# and restore are the proof that Velero still gets in.
store_ip="$(kubectl -n object-store get pod -l app.kubernetes.io/name=seaweedfs -o jsonpath='{.items[0].status.podIP}')"
store_ports="8333 8181 9101 8888 9333 8080"
reached() {  # the ports of the object store the probe pod can connect to
  local port open=""
  for port in $store_ports; do
    kubectl -n e2e-probe exec probe -- podcli check tcp "$store_ip:$port" --timeout=3s --retry=0 >/dev/null 2>&1 &&
      open="$open $port"
  done
  echo "${open# }"
}
open="$(reached)"
if [ -n "$store_ip" ] && [ -z "$open" ]; then
  pass "a pod in another namespace cannot reach the object store on any of $store_ports"
else
  fail "a pod in another namespace reached the object store (pod ${store_ip:-not found}) on: ${open:-nothing}"
fi
# The control: with a second policy that lets the probe in, the same calls go
# through on every port, so each one was listening and the refusal was the
# policy's. Without it a closed port would read as refused.
kubectl apply -f - >/dev/null <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: e2e-admit-the-probe
  namespace: object-store
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: seaweedfs
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: e2e-probe
EOF
for _ in $(seq 1 10); do
  open="$(reached)"
  [ "$open" = "$store_ports" ] && break
  sleep 3
done
kubectl -n object-store delete networkpolicy e2e-admit-the-probe >/dev/null
if [ "$open" = "$store_ports" ]; then
  pass "control: once a policy admits it, the same pod reaches the object store on every one of those ports"
else
  fail "control: with a policy admitting it the probe reached only '${open}', so the refusal above proves nothing"
fi

step "5b. tenants: onboarding from the template, and isolation between tenants"
# The same tunnel as every other call: checked first, restarted if it died.
code_b=""
for _ in $(seq 1 6); do
  ensure_tunnel >/dev/null 2>&1
  code_b="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 --resolve "team-b.$DOMAIN:$HTTPS_PORT:127.0.0.1" \
    --cacert "$WORK/ca.crt" "https://team-b.$DOMAIN:$HTTPS_PORT/" 2>/dev/null)"
  [ "$code_b" != 000 ] && break
  sleep 5
done
if [ "$code_b" = 200 ]; then pass "team-b, made from apps/_template, answers on https://team-b.$DOMAIN"; else
  fail "team-b's route answered '$code_b', expected 200"; fi
if kubectl -n team-b get networkpolicy default-deny >/dev/null 2>&1; then pass "team-b got its own generated default-deny"; else
  fail "team-b has no default-deny"; fi
kubectl apply -f - >/dev/null <<EOF
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: e2e-borrowed-secret
  namespace: team-b
spec:
  refreshInterval: 1m
  secretStoreRef:
    kind: ClusterSecretStore
    name: platform
  target:
    name: e2e-borrowed-secret
  data:
    - secretKey: message
      remoteRef:
        key: demo/message
EOF
borrowed=""
for _ in $(seq 1 12); do
  borrowed="$(kubectl -n team-b get externalsecret e2e-borrowed-secret -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
  [ -n "$borrowed" ] && break
  sleep 5
done
if [ "$borrowed" = False ] && ! kubectl -n team-b get secret e2e-borrowed-secret >/dev/null 2>&1; then
  pass "team-b cannot read demo's secret through the platform store (demo can, step 3)"
else
  fail "an ExternalSecret in team-b through the platform store is Ready='${borrowed:-unknown}'"
fi
kubectl -n team-b delete externalsecret e2e-borrowed-secret --ignore-not-found >/dev/null

# A tenant's project is made by the platform, and its one destination is the
# tenant's own namespace. Three ways out, all refused by Argo CD before the
# API server sees anything: an Application aimed at a platform namespace,
# manifests that name another tenant's namespace (here through Kustomize's
# namespace override, which a team could equally write in its own
# kustomization.yaml), and a RoleBinding that would make the team admin of
# its namespace (not a kind on its project's allow-list).
# Argo CD words a refusal two ways: a destination outside the project "does
# not match any of the allowed destinations"; a resource the project does not
# allow "is not permitted".
refused='not permitted|do not match any of the allowed destinations'
repo="$(kubectl -n argocd get application platform -o jsonpath='{.spec.source.repoURL}')"
rev="$(kubectl -n argocd get application platform -o jsonpath='{.spec.source.targetRevision}')"
# The refusal is written into the Application by Argo CD's application
# controller, so a controller that is not running reads as "no message". On
# 2026-10-27 (run 40524076167, first attempt) it was in restart back-off while
# the third escape waited, and the check failed on that, not on the project.
# Each escape starts once the controller is rolled out and Ready, and still
# has to be refused within the same two minutes; a missing refusal names the
# controller's restarts and how its last run ended.
escape() {  # escape <name> <path> <destination namespace> <namespace in the manifests>: what Argo CD said
  if ! kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=300s >/dev/null 2>&1; then
    echo "Argo CD's application controller was not Ready within 5 minutes; $(controller)"
    return
  fi
  kubectl apply -f - >/dev/null <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: $1
  namespace: argocd
spec:
  project: tenant-team-b
  source:
    repoURL: $repo
    targetRevision: $rev
    path: $2
    kustomize:
      namespace: $4
  destination:
    name: in-cluster
    namespace: $3
  syncPolicy:
    automated: {}
EOF
  local msg=""
  for _ in $(seq 1 24); do
    msg="$(kubectl -n argocd get application "$1" -o json 2>/dev/null | python3 -c '
import json,sys
s=json.load(sys.stdin).get("status",{})
out=[c.get("message","") for c in s.get("conditions",[])]
op=s.get("operationState") or {}
out.append(op.get("message",""))
out+=[r.get("message","") for r in (op.get("syncResult") or {}).get("resources",[])]
print(" | ".join(m for m in out if m))' 2>/dev/null)"
    grep -qiE "$refused" <<<"$msg" && break
    sleep 5
  done
  kubectl -n argocd delete application "$1" --ignore-not-found --wait=false >/dev/null
  grep -qiE "$refused" <<<"$msg" || msg="${msg:-no message}; application controller: $(controller)"
  echo "$msg"
}
msg="$(escape e2e-tenant-escape apps/team-b/overlays/kind kube-system kube-system)"
if grep -qiE "$refused" <<<"$msg" && [ -z "$(kubectl -n kube-system get deployment app -o name 2>/dev/null)" ]; then
  pass "an Application of team-b's aimed at kube-system is refused by its project"
else
  fail "an Application of team-b's aimed at kube-system was not refused: '${msg:-no message}'"
fi
msg="$(escape e2e-tenant-crossing apps/team-b/overlays/kind team-b demo)"
if grep -qiE "$refused" <<<"$msg" && [ -z "$(kubectl -n demo get deployment app -o name 2>/dev/null)" ]; then
  pass "team-b's manifests pointed at the demo namespace are refused by its project"
else
  fail "team-b's manifests pointed at the demo namespace were not refused: '${msg:-no message}'"
fi
msg="$(escape e2e-tenant-escalate tests/e2e/tenant-escape team-b team-b)"
if grep -qiE "$refused" <<<"$msg" && ! kubectl -n team-b get rolebinding e2e-escalate >/dev/null 2>&1; then
  pass "a RoleBinding that would make team-b admin of its namespace is refused by its project"
else
  fail "team-b's RoleBinding to admin was not refused: '${msg:-no message}'"
fi
# The project is one wall; the API server is the second. team-b's syncs run
# as argocd:tenant-team-b-deployer (sync impersonation, enforced), and that
# account may write the allow-listed kinds in team-b and nothing else.
as_b=system:serviceaccount:argocd:tenant-team-b-deployer
imp="$(kubectl -n argocd get configmap argocd-cm -o jsonpath='{.data.application\.sync\.impersonation\.enabled}/{.data.application\.sync\.impersonation\.enforced}')"
can() { kubectl auth can-i "$@" --as="$as_b" 2>/dev/null; }
if [ "$imp" = true/true ] && [ "$(can patch deployments -n team-b)" = yes ] \
   && [ "$(can create rolebindings -n team-b)" = no ] && [ "$(can create secrets -n team-b)" = no ] \
   && [ "$(can patch resourcequotas -n team-b)" = no ] && [ "$(can patch deployments -n demo)" = no ]; then
  pass "team-b's syncs run as an account the API server limits to its allow-list in team-b"
else
  fail "team-b's sync account: impersonation '$imp', deployments in team-b '$(can patch deployments -n team-b)', rolebindings '$(can create rolebindings -n team-b)', secrets '$(can create secrets -n team-b)', quota '$(can patch resourcequotas -n team-b)', deployments in demo '$(can patch deployments -n demo)'"
fi
quota="$(kubectl -n team-b get resourcequota tenant -o jsonpath='{.spec.hard.services\.loadbalancers}' 2>/dev/null)"
owner="$(kubectl get namespace team-b -o jsonpath='{.metadata.annotations.argocd\.argoproj\.io/tracking-id}' 2>/dev/null)"
if [ "$quota" = 0 ] && [[ "$owner" == tenant-team-b:* ]]; then
  pass "team-b's namespace and quota belong to the platform (tenant-team-b), not to the team"
else
  fail "team-b's namespace is tracked by '${owner:-nothing}', its quota allows '${quota:-no quota}' load balancers"
fi

# --- 6 -----------------------------------------------------------------------
step "6. metrics and traces"
for _ in $(seq 1 20); do gw -o /dev/null "https://$HOST:$HTTPS_PORT/" 2>/dev/null; done
up=""
for _ in $(seq 1 12); do
  up="$(prom 'sum(up{namespace="demo"})')"
  [ "${up%.*}" = 3 ] && break
  sleep 10
done
if [ "${up%.*}" = 3 ]; then pass "Prometheus scrapes all three demo pods"; else fail "Prometheus sees ${up:-no} demo targets up, expected 3"; fi
calls=""
for _ in $(seq 1 12); do
  calls="$(prom 'sum(traces_spanmetrics_calls_total{service_name="frontend"})')"
  [ -n "$calls" ] && [ "${calls%.*}" -gt 0 ] 2>/dev/null && break
  sleep 10
done
if [ -n "$calls" ] && [ "${calls%.*}" -gt 0 ] 2>/dev/null; then
  pass "traces from the frontend reach the collector ($calls spans counted)"
else
  fail "no span metrics for the frontend: traces are not arriving"
fi

step "6b. the SLO: rules loaded, dashboard present, and the page fires on a failure"
promapi() { kubectl get --raw "/api/v1/namespaces/monitoring/services/http:kube-prometheus-stack-prometheus:9090/proxy/api/v1/$1" 2>/dev/null; }
# A rule Prometheus has loaded but not yet evaluated reports health "unknown",
# and the rules are evaluated every 30 s. On 22 November 2026 (kind e2e
# 44984126527) this step read all eight that way seconds after step 6, and the
# page fired on the same rules three minutes later. So it waits, up to 120 s,
# until all eight are loaded and each has been evaluated once, and only then
# judges: all eight "ok" passes; one "err" fails, with Prometheus' message.
slo_rules() {  # count, ok, not yet evaluated, failing, the first error
  promapi rules | python3 -c '
import json,sys
groups=[g for g in json.load(sys.stdin)["data"]["groups"] if g["name"].startswith("demo-slo")]
rules=[r for g in groups for r in g["rules"]]
health=[r.get("health") for r in rules]
error=next((r.get("lastError") or "" for r in rules if r.get("health")=="err"), "")
print(len(rules), health.count("ok"), health.count("unknown"), health.count("err"), " ".join(error.split())[:200])' 2>/dev/null
}
slo_state=""
for _ in $(seq 1 24); do
  slo_state="$(slo_rules)"
  read -r n_rules _ n_unknown _ <<<"${slo_state:-0 0 0 0}"
  [ "$n_rules" = 8 ] && [ "$n_unknown" = 0 ] && break
  sleep 5
done
read -r n_rules n_ok n_unknown n_err slo_error <<<"${slo_state:-0 0 0 0}"
if [ "$n_rules" = 8 ] && [ "$n_ok" = 8 ]; then pass "Prometheus evaluates all 8 SLO rules without errors"; else
  fail "SLO rules after up to 120 s (count, ok, not yet evaluated, failing): '$n_rules $n_ok $n_unknown $n_err'${slo_error:+: $slo_error}"; fi

kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 23000:80 >"$WORK/grafana-pf.log" 2>&1 &
GF_PID=$!
for _ in $(seq 1 30); do (exec 3<>/dev/tcp/127.0.0.1/23000) 2>/dev/null && break; sleep 1; done
found=""
for _ in $(seq 1 12); do
  # The password is read into curl's stdin config, never onto a command line.
  found="$(printf 'user = "admin:%s"\n' "$(kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d)" |
    curl -s --max-time 10 --config - "http://127.0.0.1:23000/api/dashboards/uid/demo-slo" |
    python3 -c 'import json,sys; print(json.load(sys.stdin)["dashboard"]["title"])' 2>/dev/null)"
  [ -n "$found" ] && break
  sleep 10
done
{ kill "$GF_PID"; wait "$GF_PID"; } 2>/dev/null
if [ "$found" = "Demo service level objectives" ]; then pass "Grafana serves the SLO dashboard"; else
  fail "Grafana does not serve the demo-slo dashboard"; fi

# Make the frontend fail: podinfo answers /status/500 with a 500. A few
# minutes of steady errors on top of the light traffic so far is far beyond a
# 14.4x burn; the alert has `for: 2m`, so it should fire within about four.
firing() { promapi alerts | python3 -c '
import json,sys
a=[x for x in json.load(sys.stdin)["data"]["alerts"] if x["labels"].get("alertname")=="DemoErrorBudgetBurnFast" and x["labels"].get("job")=="frontend"]
print(a[0]["state"] if a else "none")' 2>/dev/null; }
# The failing requests come from a pod inside the cluster, through the Envoy
# Service: eight minutes of load through a port-forward killed the forward in
# CI, and then no request reached the frontend at all.
envoy_ip="$(kubectl -n envoy-gateway-system get svc -l gateway.envoyproxy.io/owning-gateway-name=platform -o jsonpath='{.items[0].spec.clusterIP}')"
kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: e2e-fail-the-frontend
  namespace: e2e-probe
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 100
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: load
      image: docker.io/curlimages/curl:8.22.0@sha256:58adaa4e8dca9c988bae2aba4ab3434a0bb2da16bbe3f92dec39ec7785166777
      command: [sh, -c]
      args:
        - |
          end=\$(( \$(date +%s) + 480 ))
          while [ "\$(date +%s)" -lt "\$end" ]; do
            curl -sk -o /dev/null --max-time 5 --resolve $HOST:443:$envoy_ip https://$HOST/status/500
            sleep 0.2
          done
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 64Mi}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: [ALL]
EOF
state="none"
for _ in $(seq 1 48); do
  state="$(firing)"
  [ "$state" = firing ] && break
  sleep 10
done
kubectl -n e2e-probe delete pod e2e-fail-the-frontend --wait=false >/dev/null 2>&1
if [ "$state" = firing ]; then pass "a failing frontend makes DemoErrorBudgetBurnFast fire"; else
  fail "the frontend failed for eight minutes and the fast-burn alert is '$state', not firing"; fi

# --- 7 -----------------------------------------------------------------------
step "7. backup, delete the tenant, restore"
marker="e2e-marker-$(date +%s)-$RANDOM"
hash="$(gw -X POST --data "$marker" "https://$HOST:$HTTPS_PORT/store" | python3 -c 'import json,sys; print(json.load(sys.stdin)["hash"])' 2>/dev/null)"
if [ -z "$hash" ] || [ "$(gw "https://$HOST:$HTTPS_PORT/store/$hash")" != "$marker" ]; then
  fail "could not write the marker through the Gateway"
else
  pass "marker written to the backend's volume through the Gateway"
  name="e2e-$(date +%s)"
  # Argo CD would recreate the namespace the moment it is deleted; a restore
  # is done with both of the tenant's Applications paused (the namespace is
  # tenant-demo's, what runs in it is demo's), as docs/runbooks/restore.md says.
  for app in tenant-demo demo; do
    kubectl -n argocd patch application "$app" --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}' >/dev/null
  done
  kubectl apply -f - >/dev/null <<EOF
apiVersion: velero.io/v1
kind: Backup
metadata:
  name: $name
  namespace: velero
spec:
  includedNamespaces: [demo]
  defaultVolumesToFsBackup: true
  ttl: 2h0m0s
EOF
  phase=""
  for _ in $(seq 1 60); do
    phase="$(kubectl -n velero get backup "$name" -o jsonpath='{.status.phase}')"
    case "$phase" in Completed|Failed|PartiallyFailed|FailedValidation) break ;; esac
    sleep 5
  done
  volumes="$(kubectl -n velero get podvolumebackups -l velero.io/backup-name="$name" -o name | wc -l | tr -d ' ')"
  if [ "$phase" = Completed ] && [ "$volumes" -gt 0 ]; then
    pass "backup $name Completed with $volumes pod volume(s)"
    # The volume has to be gone too: then the marker that comes back can
    # only have come from the backup, whatever the reclaim policy.
    pv="$(kubectl -n demo get pvc data-backend-0 -o jsonpath='{.spec.volumeName}')"
    kubectl delete namespace demo --wait=true --timeout=5m >/dev/null
    kubectl wait --for=delete "pv/$pv" --timeout=180s >/dev/null 2>&1
    if kubectl get namespace demo >/dev/null 2>&1 || kubectl get pv "$pv" >/dev/null 2>&1; then
      fail "namespace demo or its volume $pv is still there after delete"
    else
      pass "namespace demo deleted, and its volume $pv with it"
      kubectl apply -f - >/dev/null <<EOF
apiVersion: velero.io/v1
kind: Restore
metadata:
  name: $name
  namespace: velero
spec:
  backupName: $name
  includedNamespaces: [demo]
EOF
      phase=""
      for _ in $(seq 1 60); do
        phase="$(kubectl -n velero get restore "$name" -o jsonpath='{.status.phase}')"
        case "$phase" in Completed|Failed|PartiallyFailed|FailedValidation) break ;; esac
        sleep 5
      done
      if [ "$phase" = Completed ]; then pass "restore $name Completed"; else
        fail "restore $name ended $phase: $(kubectl -n velero get restore "$name" -o jsonpath='{.status}')"
      fi
      # The restore is Completed before the volume data is back: Velero's
      # node agent copies it into the new volume while the pod's restore
      # helper waits. Wait for every PodVolumeRestore, then for the pod.
      pvr=""
      for _ in $(seq 1 60); do
        pvr="$(kubectl -n velero get podvolumerestores -l velero.io/restore-name="$name" -o jsonpath='{.items[*].status.phase}')"
        [ -n "$pvr" ] && ! grep -qvE '^(Completed ?)+$' <<<"$pvr " && break
        sleep 5
      done
      echo "  pod volume restores: ${pvr:-none}"
      # `kubectl wait` on a pod that does not exist yet returns at once.
      for _ in $(seq 1 60); do kubectl -n demo get pod backend-0 >/dev/null 2>&1 && break; sleep 5; done
      kubectl -n demo wait --for=condition=Ready pod/backend-0 --timeout=300s >/dev/null 2>&1
      kubectl -n demo rollout status deployment/frontend --timeout=300s >/dev/null 2>&1
      got="" code=""
      for _ in $(seq 1 24); do
        kill -0 "$PF_PID" 2>/dev/null || start_port_forward
        code="$(gw -o "$WORK/marker" -w '%{http_code}' "https://$HOST:$HTTPS_PORT/store/$hash" 2>"$WORK/curl.err")"
        got="$(cat "$WORK/marker" 2>/dev/null)"
        [ "$got" = "$marker" ] && break
        sleep 5
      done
      if [ "$got" = "$marker" ]; then
        pass "the marker written before the backup is served again after the restore"
      else
        fail "after the restore /store/$hash answered HTTP ${code:-none} '${got:0:200}' $(cat "$WORK/curl.err"), expected '$marker' (pod volume restores: ${pvr:-none})"
      fi
    fi
  else
    fail "backup $name ended '$phase' with $volumes pod volume(s)"
  fi
  for app in tenant-demo demo; do
    kubectl -n argocd patch application "$app" --type merge \
      -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}' >/dev/null
  done
  if EXPECTED_APPS="tenant-demo demo" "$HERE/../../scripts/wait-for-platform.sh" 300 >/dev/null; then
    pass "Argo CD finds the restored tenant identical to Git"
  else
    fail "after the restore Argo CD does not report tenant-demo and demo Synced and Healthy"
  fi
fi

# --- 8 -----------------------------------------------------------------------
step "8. Argo CD reads this repository at a release tag"
# The root Application reads a commit. A tag is resolved by listing the
# remote's refs, and that listing is where v1.0.0's bootstrap failed: it stored
# the repository token with a trailing newline, and Argo CD sent it as stored.
# This Application reads the latest release with whatever credential the
# cluster holds (none for a public repository) and renders nothing: docs/ has
# no manifests. It is never synced.
repo="$(kubectl -n argocd get application platform -o jsonpath='{.spec.source.repoURL}')"
tag="$(git ls-remote --tags --refs "$repo" 'v*' 2>/dev/null | awk -F/ '{print $3}' | sort -V | tail -1)"
if [ -z "$tag" ]; then
  printf '  skip  %s has no release tag this machine can list\n' "$repo"
else
  kubectl apply -f - >/dev/null <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: e2e-tag-read
  namespace: argocd
spec:
  project: platform
  source:
    repoURL: $repo
    targetRevision: $tag
    path: docs
  destination:
    name: in-cluster
    namespace: argocd
EOF
  got=""
  for _ in $(seq 1 36); do
    got="$(kubectl -n argocd get application e2e-tag-read -o jsonpath='{.status.sync.revision}{"|"}{.status.conditions[*].message}' 2>/dev/null)"
    [[ "${got%%|*}" =~ ^[0-9a-f]{40}$ ]] && break
    sleep 5
  done
  kubectl -n argocd delete application e2e-tag-read --wait=false >/dev/null 2>&1
  if [[ "${got%%|*}" =~ ^[0-9a-f]{40}$ ]]; then
    pass "Argo CD resolves $tag to a commit with the credential it holds"
  else
    fail "Argo CD could not read $tag: ${got#*|}"
  fi
fi

# A copy the status workflow reads (scripts/status.py), when one is asked for.
if [ -n "${E2E_RESULTS:-}" ]; then
  { printf 'R\t%s\n' "${results[@]}"; } | python3 -c '
import json, sys
checks, measured = [], []
for line in sys.stdin:
    kind, _, text = line.rstrip("\n").partition("\t")
    if kind == "R" and text:
        state, _, name = text.partition("  ")
        checks.append({"state": state.strip(), "name": name.strip()})
    elif kind == "M" and text:
        measured.append(text)
json.dump({"checks": checks, "measured": measured}, sys.stdout)
' >"$E2E_RESULTS"
fi

# --- summary -------------------------------------------------------------------
printf '\n'
printf '%s\n' "${results[@]}"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### kind e2e"
    echo
    echo '```'
    printf '%s\n' "${results[@]}"
    echo '```'
  } >>"$GITHUB_STEP_SUMMARY"
fi
exit "$failed"
