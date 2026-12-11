#!/usr/bin/env bash
# Downloads and unpacks the ibm-sfg-prod chart into ./ibm-sfg-prod (git-ignored).
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
need_cmd helm
log "Fetching ibm-sfg-prod ${CHART_VERSION}"
helm repo add ibm-helm https://raw.githubusercontent.com/IBM/charts/master/repo/ibm-helm >/dev/null 2>&1 || true
helm repo update ibm-helm >/dev/null
rm -rf "$CHART_DIR"
helm pull ibm-helm/ibm-sfg-prod --version "$CHART_VERSION" --untar --untardir "$REPO_ROOT"
grep -E '^(version|appVersion):' "$CHART_DIR/Chart.yaml"
