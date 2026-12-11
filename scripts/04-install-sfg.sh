#!/usr/bin/env bash
# First install only. The DB setup job is a pre-install hook, so this blocks 20-30 minutes.
# For later changes use 05-upgrade-sfg.sh (it turns dataSetup off).
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
need_cmd oc helm
[[ -d "$CHART_DIR" ]] || { echo "ERROR: run scripts/00-get-chart.sh first" >&2; exit 1; }
if helm status "$RELEASE" -n "$SFG_NS" >/dev/null 2>&1; then
  echo "ERROR: release $RELEASE already exists; use scripts/05-upgrade-sfg.sh" >&2; exit 1
fi

DOMAIN=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')
mkdir -p "$REPO_ROOT/build"
sed "s/CLUSTER_DOMAIN/${DOMAIN}/g" "$REPO_ROOT/sfg/override.yaml" > "$REPO_ROOT/build/override.yaml"
log "Rendered build/override.yaml for apps domain ${DOMAIN}"
render_k8s_api_egress
log "Rendered build/k8s-api-egress.yaml (egress to the API server; works around a chart bug)"

log "Validating with helm template"
helm template "$RELEASE" "$CHART_DIR" -n "$SFG_NS" -f "$REPO_ROOT/build/override.yaml" -f "$REPO_ROOT/build/k8s-api-egress.yaml" >/dev/null
echo "valid"

log "Installing (watch progress in another terminal with scripts/status.sh)"
helm install "$RELEASE" "$CHART_DIR" -n "$SFG_NS" -f "$REPO_ROOT/build/override.yaml" -f "$REPO_ROOT/build/k8s-api-egress.yaml" --timeout 90m
"$(dirname "$0")/status.sh"
