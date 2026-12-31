#!/usr/bin/env bash
# wait-for-platform.sh [timeout-seconds] - wait until every Application the
# platform generates is Synced and Healthy, and say which ones are not.
#
# The expected set is what scripts/render.py would generate for the cluster
# (its _applications.yaml), plus the root Application; an Application that
# never appears counts as not ready, so a broken ApplicationSet cannot pass
# by generating nothing. When the whole platform is waited for (Velero is in
# the expected set), it restarts Velero's server once; see velero_relist.
#
# It stops early when the root Application has not read the repository for
# ROOT_GRACE seconds (sync status Unknown: Argo CD could not fetch or render
# it), since nothing below it can appear. Either way it ends by printing
# each pending Application's conditions, which is where Argo CD says why,
# and the resources in it that say what it waits on (scripts/pending-resources.py).
set -euo pipefail
TIMEOUT="${1:-1200}"
ROOT_GRACE="${ROOT_GRACE:-600}"
EXPECTED="${EXPECTED_APPS:-}"
start=$(date +%s)
deadline=$(( start + TIMEOUT ))

conditions() {   # conditions <app>...: what Argo CD says about each
  local app
  for app in "$@"; do
    kubectl -n argocd get applications.argoproj.io "$app" \
      -o jsonpath='{range .status.conditions[*]}{"  "}{.type}{": "}{.message}{"\n"}{end}' 2>/dev/null \
      | sed "s/^/  $app /" >&2 || true
    # Its resources that say why: out of sync, or a readiness condition not
    # True, read from each resource itself. Argo CD 3 does not keep resource
    # health in the Application, so .status.resources alone says nothing.
    python3 "$(dirname "$0")/pending-resources.py" "$app" 2>/dev/null | sed "s/^/  $app /" >&2 || true
  done
}
# Velero lists the cluster's API kinds when its server starts and every five
# minutes after (velero-io/velero#3471). It starts here while other components
# are still installing their CRDs, and a backup taken before its next listing
# leaves those kinds out and still says Completed: the demo's HTTPRoute, so the
# restored site answered 404. With everything up, it is restarted once, and the
# wait goes on until everything is Synced and Healthy again.
velero_relist() {
  local old
  old="$(kubectl -n velero get pod -l name=velero -o name)"
  echo "restarting Velero's server, so that it lists the API kinds installed since it started"
  kubectl -n velero rollout restart deployment/velero
  kubectl -n velero rollout status deployment/velero --timeout=300s
  # The old server must be gone, or it may still take the first backup.
  # shellcheck disable=SC2086  # one name per word
  kubectl -n velero wait --for=delete $old --timeout=120s
}

relisted=""
while :; do
  status="$(kubectl -n argocd get applications.argoproj.io \
    -o jsonpath='{range .items[*]}{.metadata.name} {.status.sync.status} {.status.health.status}{"\n"}{end}' 2>/dev/null || true)"
  pending=""
  for app in platform $EXPECTED; do
    line="$(grep -E "^$app " <<<"$status" || true)"
    [ "$line" = "$app Synced Healthy" ] || pending+="  ${line:-$app (not generated yet)}"$'\n'
  done
  if [ -z "$EXPECTED" ]; then
    pending+="$(grep -vE ' Synced Healthy$' <<<"$status" | sed 's/^/  /' || true)"
  fi
  # Only a caller that waits for the whole platform expects "velero".
  if [ -z "${pending//[[:space:]]/}" ] && [ -z "$relisted" ] && [[ " $EXPECTED " == *" velero "* ]]; then
    velero_relist
    relisted=1
    continue
  fi
  if [ -z "${pending//[[:space:]]/}" ]; then
    echo "all Applications Synced and Healthy:"
    while IFS= read -r l; do echo "  $l"; done <<<"$status"
    exit 0
  fi
  if grep -q '^platform Unknown ' <<<"$status" && [ "$(( $(date +%s) - start ))" -ge "$ROOT_GRACE" ]; then
    echo "the root Application has not read the repository in ${ROOT_GRACE}s; nothing below it can appear:" >&2
    conditions platform
    exit 1
  fi
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "timed out after ${TIMEOUT}s; not ready:" >&2
    printf '%s\n' "$pending" >&2
    echo "what Argo CD says about them:" >&2
    # shellcheck disable=SC2046  # one name per word
    conditions $(awk 'NF >= 3 && $2 != "(not" {print $1}' <<<"$pending")
    exit 1
  fi
  printf '%s waiting on:\n%s\n' "$(date -u +%H:%M:%S)" "$pending"
  sleep 20
done
