#!/usr/bin/env bash
# Snapshot of the SFG and Db2 deployments.
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
need_cmd oc
log "Helm";        helm status "$RELEASE" -n "$SFG_NS" 2>/dev/null | sed -n '1,8p' || echo "no release yet"
log "Jobs";        oc get jobs -n "$SFG_NS" 2>/dev/null || true
log "Pods";        oc get pods -n "$SFG_NS" -o wide
log "Routes";      oc get routes -n "$SFG_NS" -o custom-columns=NAME:.metadata.name,HOST:.spec.host,PATH:.spec.path 2>/dev/null || true
log "Services";    oc get svc -n "$SFG_NS" | grep -E 'NAME|backend' || true
log "Db2";         oc get pods -n "$DB2_NS" -o wide 2>/dev/null || true
echo
echo "Follow the schema load: oc logs -f -n $SFG_NS \$(oc get pods -n $SFG_NS -o name | grep db-setup | head -1)"
