#!/usr/bin/env bash
# diagnose.sh - print what a failed run needs to be understood without the
# cluster: Applications and their conditions, pods that are not running,
# recent warning events, and the logs of anything crash-looping. Read-only.
set -uo pipefail
section() { printf '\n===== %s\n' "$*"; }

section "Argo CD Applications"
kubectl -n argocd get applications.argoproj.io \
  -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,REVISION:.status.sync.revision
kubectl -n argocd get applications.argoproj.io -o json | python3 -c '
import json, sys
for a in json.load(sys.stdin)["items"]:
    st = a.get("status", {})
    # Orphaned-resource warnings are information, not a failure.
    msgs = [c.get("message", "") for c in st.get("conditions", []) if c.get("type") != "OrphanedResourceWarning"]
    op = st.get("operationState", {})
    if op.get("phase") not in (None, "Succeeded"):
        msgs.append("sync %s: %s" % (op.get("phase"), op.get("message", "")))
    bad = [r for r in st.get("resources", [])
           if r.get("status") == "OutOfSync" or r.get("health", {}).get("status") in ("Degraded", "Missing", "Progressing", "Suspended")]
    for r in bad[:10]:
        msgs.append("%s %s/%s: %s %s %s" % (r.get("kind"), r.get("namespace", ""), r.get("name"), r.get("status"),
                    r.get("health", {}).get("status", ""), r.get("health", {}).get("message", "")))
    if msgs:
        print("--", a["metadata"]["name"])
        for m in msgs:
            print("   ", m[:400])
'

# A sync that waits names the object, "waiting for healthy state of
# monitoring.coreos.com/Prometheus/x", and nothing else: Argo CD 3 keeps no
# per-resource health in the Application, so the loop above cannot show why.
# The object's own status can.
section "What the waiting syncs wait on"
kubectl -n argocd get applications.argoproj.io -o json | python3 -c '
import json, re, sys
seen = set()
for a in json.load(sys.stdin)["items"]:
    msg = a.get("status", {}).get("operationState", {}).get("message", "")
    for group, kind, name in re.findall(r"healthy state of ([^/\s]*)/([^/\s]+)/([^\s,]+)", msg):
        if (group, kind, name) not in seen:
            seen.add((group, kind, name))
            print("%s.%s" % (kind, group) if group else kind, name)
' | while read -r resource name; do
  kubectl get "$resource" -A --field-selector "metadata.name=$name" -o json 2>&1 | python3 -c '
import json, sys
raw = sys.stdin.read()
try:
    items = json.loads(raw)["items"]
except ValueError:
    print("---", sys.argv[1], sys.argv[2], "(not readable)"); print("   ", raw.strip()[:400]); sys.exit()
if not items:
    print("---", sys.argv[1], sys.argv[2], "not found")
for o in items:
    print("---", sys.argv[1], "%s/%s" % (o["metadata"].get("namespace", ""), o["metadata"]["name"]))
    st = o.get("status", {})
    for c in st.get("conditions", []):
        print("    %s=%s %s: %s" % (c.get("type"), c.get("status"), c.get("reason", ""), c.get("message", "")[:300]))
    rest = {k: v for k, v in st.items() if k != "conditions" and not isinstance(v, (dict, list))}
    if rest:
        print("   ", rest)
' "$resource" "$name"
done

section "Kyverno policies not ready"
# Argo CD 3.6 counts a Kyverno policy Healthy only when its status says
# ready, and keeps no per-resource health in the Application, so a Degraded
# policies Application names no policy above. Each policy's own conditions do.
for kind in validatingpolicies generatingpolicies mutatingpolicies imagevalidatingpolicies; do
  kubectl get "$kind.policies.kyverno.io" -o json 2>/dev/null | python3 -c '
import json, sys
for p in json.load(sys.stdin)["items"]:
    st = p.get("status", {}); cs = st.get("conditionStatus", {})
    if cs.get("ready") is True:
        continue
    bad = ["%s=%s: %s" % (c.get("type"), c.get("status"), c.get("message", "")) for c in cs.get("conditions", []) if c.get("status") != "True"]
    print("  %s %s: ready=%s generated=%s %s" % (p["kind"], p["metadata"]["name"], cs.get("ready"), st.get("generated"), "; ".join(bad) or "no conditions yet"))
'
done

section "APIServices not Available"
# One unavailable aggregated API is enough for Argo CD to fail every cache
# sync with "the server is currently unable to handle the request".
kubectl get apiservices -o jsonpath='{range .items[?(@.status.conditions[0].status!="True")]}{.metadata.name}{"  "}{.status.conditions[0].reason}{": "}{.status.conditions[0].message}{"\n"}{end}' 2>&1 || true

section "The API server's OpenAPI, as Argo CD reads it"
# Argo CD's cache sync starts with the cluster's OpenAPI; a 503 there is
# "the server is currently unable to handle the request" in its conditions.
kubectl version 2>&1 | sed 's/^/  /'
for path in /openapi/v2 /openapi/v3; do
  printf '  %s as JSON: ' "$path"
  if kubectl get --raw "$path" >/dev/null 2>&1; then echo answers; else kubectl get --raw "$path" 2>&1 | head -1; fi
done
# Through kubectl proxy on a unix socket in a private directory: a TCP port
# would hand the caller's credentials to anything that can reach it.
proxy_dir="$(mktemp -d)"
kubectl proxy --unix-socket="$proxy_dir/api.sock" >/dev/null 2>&1 &
proxy=$!
trap 'kill "$proxy" 2>/dev/null || true; rm -rf "$proxy_dir"' EXIT
for _ in $(seq 1 20); do [ -S "$proxy_dir/api.sock" ] && break; kill -0 "$proxy" 2>/dev/null || break; sleep 0.5; done
printf '  /openapi/v2 as protobuf, the way Argo CD reads it: HTTP %s\n' "$(curl -s --max-time 30 --unix-socket "$proxy_dir/api.sock" -o /dev/null -w '%{http_code}' \
  -H 'Accept: application/com.github.proto-openapi.spec.v2@v1.0+protobuf' http://localhost/openapi/v2 || true)"
kill "$proxy" 2>/dev/null || true
rm -rf "$proxy_dir"
trap - EXIT
kubectl get apiservices -o jsonpath='{range .items[?(@.spec.service)]}{.spec.group}/{.spec.version}{"\n"}{end}' 2>/dev/null |
  while read -r gv; do
    printf '  /apis/%s: ' "$gv"
    if kubectl get --raw "/apis/$gv" >/dev/null 2>&1; then echo answers; else kubectl get --raw "/apis/$gv" 2>&1 | head -1; fi
  done

section "Certificates, ACME orders and challenges, Gateways"
# An Application that stays Progressing after a clean sync is usually one of
# these: a certificate not issued, or a Gateway without an address.
kubectl get certificates.cert-manager.io -A -o wide 2>&1 | sed 's/^/  /'
kubectl get orders.acme.cert-manager.io,challenges.acme.cert-manager.io -A -o wide 2>&1 | sed 's/^/  /'
kubectl get certificates.cert-manager.io -A -o jsonpath='{range .items[?(@.status.conditions[0].status!="True")]}{.metadata.namespace}/{.metadata.name}{": "}{.status.conditions[0].reason}{" "}{.status.conditions[0].message}{"\n"}{end}' 2>&1 | sed 's/^/  not ready: /'
kubectl get challenges.acme.cert-manager.io -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{" "}{.spec.dnsName}{": "}{.status.state}{" "}{.status.reason}{"\n"}{end}' 2>&1 | sed 's/^/  challenge: /'
kubectl get gateways.gateway.networking.k8s.io -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{" address="}{.status.addresses[0].value}{" "}{range .status.conditions[*]}{.type}={.status}({.reason}) {end}{"\n"}{end}' 2>&1 | sed 's/^/  gateway: /'

section "Pods not Running or not Ready"
kubectl get pods -A --no-headers | awk '$4 != "Running" && $4 != "Completed" || $3 ~ /^0\//'

section "Warning events, last 40"
kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp 2>/dev/null | tail -40

section "Containers the kubelet stopped, and evictions"
# A pod replaced since it restarted shows no restarts below; these events
# still say whether a probe, an eviction or a rollout stopped it.
for reason in Killing Evicted; do
  kubectl get events -A --field-selector reason="$reason" --sort-by=.lastTimestamp 2>/dev/null | tail -20
done

section "Logs of restarting containers"
# How the last run ended comes first: a log that stops mid-line says nothing
# about an OOM kill or a failed liveness probe, and the reason does.
kubectl get pods -A -o json | python3 -c '
import json, sys
for p in json.load(sys.stdin)["items"]:
    for c in p.get("status", {}).get("containerStatuses", []):
        if c.get("restartCount", 0) > 0:
            t = (c.get("lastState") or {}).get("terminated") or {}
            print(p["metadata"]["namespace"], p["metadata"]["name"], c["name"], c["restartCount"],
                  t.get("reason", "-"), t.get("exitCode", "-"), t.get("finishedAt", "-"))
' | while read -r ns pod container restarts reason code at; do
  echo "--- $ns/$pod $container (previous run; $restarts restarts, last ended $reason, exit $code, at $at)"
  kubectl -n "$ns" logs "$pod" -c "$container" --previous --tail=40 2>&1
done

section "AWS Load Balancer Controller: does its webhook certificate chain to the caBundle"
# The Service webhook (and the TargetGroupBinding one the Gateway's load
# balancer needs) fails with "certificate signed by unknown authority" when the
# CA in a webhook's caBundle is not the CA that signed the certificate the
# controller serves. The chart made both with genCA on each render (this
# section first ran in the EKS run of 16 December 2026, which showed two CAs); since v1.3.5 cert-manager makes them, and this
# section shows whether the two still agree.
# Only public certificate facts are printed: fingerprints, subjects, issuers,
# creation times and verify results. Never a key, and never raw Secret data.
lbc_dir=$(mktemp -d)
kubectl -n kube-system get secret aws-load-balancer-tls -o jsonpath='{.metadata.creationTimestamp}' 2>&1 | sed 's/^/  secret created: /'; echo
for kind in mutatingwebhookconfiguration validatingwebhookconfiguration; do
  kubectl get "$kind" aws-load-balancer-webhook -o jsonpath='{.metadata.creationTimestamp}' 2>&1 | sed "s/^/  $kind created: /"; echo
done
kubectl -n kube-system get secret aws-load-balancer-tls -o jsonpath='{.data.ca\.crt}' 2>/dev/null | base64 -d > "$lbc_dir/secret-ca.pem" 2>/dev/null
kubectl -n kube-system get secret aws-load-balancer-tls -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d > "$lbc_dir/secret-tls.pem" 2>/dev/null
openssl x509 -in "$lbc_dir/secret-ca.pem" -noout -fingerprint -sha256 -subject 2>&1 | sed 's/^/  secret ca.crt: /'
openssl x509 -in "$lbc_dir/secret-tls.pem" -noout -fingerprint -sha256 -issuer -dates 2>&1 | sed 's/^/  secret tls.crt: /'
openssl verify -CAfile "$lbc_dir/secret-ca.pem" "$lbc_dir/secret-tls.pem" 2>&1 | sed 's/^/  secret ca.crt verifies secret tls.crt: /'
i=0
for kind in mutatingwebhookconfiguration validatingwebhookconfiguration; do
  while read -r name bundle; do
    [ -n "$name" ] || continue
    i=$((i + 1))
    printf '%s' "$bundle" | base64 -d > "$lbc_dir/bundle-$i.pem" 2>/dev/null
    fp=$(openssl x509 -in "$lbc_dir/bundle-$i.pem" -noout -fingerprint -sha256 -subject -startdate 2>&1 | tr '\n' ' ')
    ok=$(openssl verify -CAfile "$lbc_dir/bundle-$i.pem" "$lbc_dir/secret-tls.pem" 2>&1 | tr '\n' ' ' | sed "s#$lbc_dir/##g")
    echo "  $kind $name caBundle: $fp"
    echo "    openssl verify of the Secret's tls.crt against this caBundle: $ok"
  done < <(kubectl get "$kind" aws-load-balancer-webhook -o jsonpath='{range .webhooks[*]}{.name}{" "}{.clientConfig.caBundle}{"\n"}{end}' 2>/dev/null)
done
# What the controller pod serves right now, which can differ from the Secret
# if the pod started before the Secret last changed.
kubectl -n kube-system port-forward deploy/aws-load-balancer-controller 19443:9443 >/dev/null 2>&1 &
lbc_pf=$!
sleep 3
echo | openssl s_client -connect 127.0.0.1:19443 2>/dev/null | openssl x509 -noout -fingerprint -sha256 -issuer 2>&1 | sed 's/^/  served by the pod: /'
echo | openssl s_client -connect 127.0.0.1:19443 -CAfile "$lbc_dir/secret-ca.pem" 2>&1 | grep -E 'Verify return code|verify error' | head -2 | sed 's/^/  served by the pod, against the Secret ca.crt: /'
kill "$lbc_pf" 2>/dev/null
rm -rf "$lbc_dir"
kubectl -n kube-system get pods -l app.kubernetes.io/name=aws-load-balancer-controller -o wide 2>&1 | sed 's/^/  /'
kubectl -n kube-system logs deploy/aws-load-balancer-controller --tail=400 2>&1 | grep -iE 'error|webhook|certificate|forbidden|denied' | tail -25 | sed 's/^/  controller log: /'

section "Velero"
kubectl -n velero get backupstoragelocations 2>/dev/null
kubectl -n velero get backups.velero.io,restores.velero.io \
  -o custom-columns='KIND:.kind,NAME:.metadata.name,PHASE:.status.phase,ERRORS:.status.errors,WARNINGS:.status.warnings,WHY:.status.failureReason,INVALID:.status.validationErrors' 2>/dev/null
kubectl -n velero get podvolumebackups.velero.io,podvolumerestores.velero.io \
  -o custom-columns='KIND:.kind,NAME:.metadata.name,POD:.spec.pod.name,VOLUME:.spec.volume,PHASE:.status.phase,MESSAGE:.status.message' 2>/dev/null
