#!/usr/bin/env bash
# Applies changes in sfg/override.yaml to an existing release without reloading factory data.
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
need_cmd oc helm
DOMAIN=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')
mkdir -p "$REPO_ROOT/build"
sed "s/CLUSTER_DOMAIN/${DOMAIN}/g" "$REPO_ROOT/sfg/override.yaml" > "$REPO_ROOT/build/override.yaml"
render_k8s_api_egress
helm upgrade "$RELEASE" "$CHART_DIR" -n "$SFG_NS" -f "$REPO_ROOT/build/override.yaml" -f "$REPO_ROOT/build/k8s-api-egress.yaml" \
  --set dataSetup.enabled=false --timeout 60m "$@"
"$(dirname "$0")/status.sh"
