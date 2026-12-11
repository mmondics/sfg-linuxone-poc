# shellcheck shell=bash disable=SC2034
# Sourced by the other scripts. Loads .env from the repo root and sets defaults.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -f "$REPO_ROOT/.env" ]]; then
  set -a; # shellcheck disable=SC1091
  source "$REPO_ROOT/.env"; set +a
fi
CHART_VERSION="${CHART_VERSION:-3.2.5}"
RELEASE="${RELEASE:-sfg}"
DB2_STORAGE_CLASS="${DB2_STORAGE_CLASS:-ocs-storagecluster-ceph-rbd}"
SFG_NS=sfg      # fixed: sfg/rbac.yaml and sfg/override.yaml assume these names
DB2_NS=db2
CHART_DIR="$REPO_ROOT/ibm-sfg-prod"

require() {
  local missing=0
  for v in "$@"; do
    if [[ -z "${!v:-}" ]]; then echo "ERROR: $v is not set (see .env.example)" >&2; missing=1; fi
  done
  [[ $missing -eq 0 ]] || exit 1
}
need_cmd() {
  for c in "$@"; do command -v "$c" >/dev/null || { echo "ERROR: '$c' not found in PATH" >&2; exit 1; }; done
}
log() { printf '\n==> %s\n' "$*"; }
