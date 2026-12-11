#!/usr/bin/env bash
# Confirms every image the SFG chart pins (by digest) has an s390x build.
# Run after 00-get-chart.sh. Needs: skopeo, jq, yq (mikefarah v4)
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
need_cmd skopeo jq yq
require ENTITLEMENT_KEY
VALUES="${1:-$CHART_DIR/values.yaml}"
[[ -f "$VALUES" ]] || { echo "ERROR: $VALUES not found; run scripts/00-get-chart.sh" >&2; exit 1; }
DB2_IMAGE=$(yq -r 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].image' "$REPO_ROOT/db2/db2.yaml")

for path in .global.image .dataSetup.image .resourcesInit.image .purge.image .test.image; do
  repo=$(yq -r "${path}.repository" "$VALUES")
  digest=$(yq -r "${path}.digest // \"\"" "$VALUES")
  tag=$(yq -r "${path}.tag" "$VALUES")
  ref="${repo}@${digest}"; [ -z "$digest" ] && ref="${repo}:${tag}"
  arches=$(skopeo inspect --raw --creds "cp:${ENTITLEMENT_KEY}" "docker://${ref}" \
           | jq -r '[.manifests[]?.platform.architecture] | join(",")')
  if [[ ",${arches}," == *",s390x,"* ]]; then
    echo "OK    ${ref##*/}  [${arches}]"
  elif [ -z "$arches" ]; then
    echo "CHECK ${ref##*/}  single-arch manifest: blank its digest in the override so the tag is used"
  else
    echo "FAIL  ${ref##*/}  no s390x build [${arches}]"
  fi
done

# Db2 Community Edition image used by db2/db2.yaml (public, no credentials)
arches=$(skopeo inspect --raw "docker://${DB2_IMAGE}" | jq -r '[.manifests[]?.platform.architecture] | join(",")')
if [[ ",${arches}," == *",s390x,"* ]]; then echo "OK    ${DB2_IMAGE##*/}  [${arches}]"
else echo "FAIL  ${DB2_IMAGE##*/}  no s390x build [${arches:-single-arch}]: change the tag in db2/db2.yaml"; fi
