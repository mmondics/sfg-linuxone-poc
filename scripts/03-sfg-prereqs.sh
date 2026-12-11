#!/usr/bin/env bash
# Creates the sfg namespace, the entitlement pull secret, the two SFG secrets and RBAC.
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
need_cmd oc
require ENTITLEMENT_KEY DB2_PASSWORD SYSTEM_PASSPHRASE

log "Namespace $SFG_NS"
oc get namespace "$SFG_NS" >/dev/null 2>&1 || oc new-project "$SFG_NS" --skip-config-write >/dev/null

log "Pull secret ibm-entitlement-key (the chart finds it by this name)"
oc create secret docker-registry ibm-entitlement-key -n "$SFG_NS" \
  --docker-server=cp.icr.io --docker-username=cp --docker-password="$ENTITLEMENT_KEY" \
  --dry-run=client -o yaml | oc apply -f -

log "SFG secrets"
oc create secret generic sfg-system-passphrase-secret -n "$SFG_NS" \
  --from-literal=SYSTEM_PASSPHRASE="$SYSTEM_PASSPHRASE" --dry-run=client -o yaml | oc apply -f -
oc create secret generic sfg-db-secret -n "$SFG_NS" \
  --from-literal=DB_USER=db2inst1 --from-literal=DB_PASSWORD="$DB2_PASSWORD" \
  --dry-run=client -o yaml | oc apply -f -

log "RBAC"
oc apply -f "$REPO_ROOT/sfg/rbac.yaml"
