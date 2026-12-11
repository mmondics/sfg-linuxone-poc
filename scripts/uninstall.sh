#!/usr/bin/env bash
# Removes the SFG Helm release. Leaves namespaces, secrets, Db2 and its data in place
# and prints the commands to remove them if you want a clean slate.
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
need_cmd oc helm
read -r -p "Uninstall Helm release '$RELEASE' from namespace '$SFG_NS'? [y/N] " ans
[[ "$ans" == [yY] ]] || exit 0
helm uninstall "$RELEASE" -n "$SFG_NS"
cat <<MSG

Release removed. To start completely fresh (this deletes the SFG database):
  oc delete project $SFG_NS
  oc delete project $DB2_NS
MSG
