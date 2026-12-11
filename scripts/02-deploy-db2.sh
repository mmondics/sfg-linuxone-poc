#!/usr/bin/env bash
# Deploys Db2 Community Edition in the db2 namespace and creates SFGDB.
# Safe to re-run: skips database creation if SFGDB already exists.
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
need_cmd oc
require DB2_PASSWORD

oc get storageclass "$DB2_STORAGE_CLASS" >/dev/null 2>&1 || {
  echo "ERROR: storage class '$DB2_STORAGE_CLASS' not found. Set DB2_STORAGE_CLASS in .env to one of:" >&2
  oc get storageclass -o name | sed 's|.*/|  |' >&2
  exit 1
}

log "Namespace, service account and privileged SCC"
oc get namespace "$DB2_NS" >/dev/null 2>&1 || oc new-project "$DB2_NS" --skip-config-write >/dev/null
oc create serviceaccount db2-sa -n "$DB2_NS" --dry-run=client -o yaml | oc apply -f -
oc adm policy add-scc-to-user privileged -z db2-sa -n "$DB2_NS"

log "Db2 environment secret"
oc create secret generic db2-env -n "$DB2_NS" \
  --from-literal=LICENSE=accept \
  --from-literal=DB2INSTANCE=db2inst1 \
  --from-literal=DB2INST1_PASSWORD="$DB2_PASSWORD" \
  --from-literal=BLU=false \
  --from-literal=ENABLE_ORACLE_COMPATIBILITY=false \
  --from-literal=UPDATEAVAIL=NO \
  --from-literal=TO_CREATE_SAMPLEDB=false \
  --from-literal=REPODB=false \
  --from-literal=IS_OSXFS=false \
  --from-literal=PERSISTENT_HOME=true \
  --from-literal=HADR_ENABLED=false \
  --from-literal=ARCHIVE_LOGS=false \
  --dry-run=client -o yaml | oc apply -f -

log "Db2 StatefulSet (storage class: $DB2_STORAGE_CLASS)"
sed "s/STORAGE_CLASS/${DB2_STORAGE_CLASS}/" "$REPO_ROOT/db2/db2.yaml" | oc apply -f -

log "Waiting for db2-0 pod to be created"
for _ in $(seq 1 30); do
  if oc get pod/db2-0 -n "$DB2_NS" >/dev/null 2>&1; then break; fi
  sleep 2
done
oc get pod/db2-0 -n "$DB2_NS" >/dev/null 2>&1 \
  || { echo "ERROR: db2-0 was not created within 60 seconds; check the Db2 StatefulSet" >&2; exit 1; }

log "Waiting for db2-0 to finish first-time setup (several minutes)"
# The pod reports Ready even while setup is failing and the container restarts,
# so watch the Db2 log (current and previous container) for success or failure.
setup_failed="There was a problem configuring the instance"
setup_done=false
for _ in $(seq 1 120); do
  # grep reads from <(...), not a pipe: with pipefail, grep -q exiting early can fail the pipeline.
  if grep -q "Setup has completed" < <(oc logs db2-0 -n "$DB2_NS" 2>/dev/null); then
    setup_done=true; break
  fi
  if grep -q "$setup_failed" < <(oc logs db2-0 -n "$DB2_NS" 2>/dev/null; oc logs db2-0 -n "$DB2_NS" --previous 2>/dev/null); then
    echo "ERROR: Db2 instance setup failed. First errors from the log:" >&2
    grep -m1 -B2 -A4 -E "DBI[0-9]+E|is invalid|not owned" >&2 \
      < <(oc logs db2-0 -n "$DB2_NS" --previous 2>/dev/null || oc logs db2-0 -n "$DB2_NS") || true
    echo "A home directory 'not owned by the user db2inst1' means the storage squashes root (NFS root_squash)." >&2
    echo "Fix the storage, then delete the db2 StatefulSet and PVC db2vol-db2-0 before re-running;" >&2
    echo "files left by the failed attempt keep the wrong owner." >&2
    exit 1
  fi
  sleep 10
done
$setup_done \
  || { echo "ERROR: Db2 setup did not complete in 20 minutes; check: oc logs db2-0 -n $DB2_NS" >&2; exit 1; }

db2() { oc exec -i db2-0 -n "$DB2_NS" -- su - db2inst1 -c "$1"; }

if grep -qi "Database name *= *SFGDB" < <(db2 "db2 list db directory"); then
  log "SFGDB already exists; skipping creation"
else
  log "Creating SFGDB (32 KB pages, UTF-8) and sizing logs"
  oc exec -i db2-0 -n "$DB2_NS" -- bash -c 'cat > /tmp/create-sfgdb.sql && chmod 644 /tmp/create-sfgdb.sql' \
    < "$REPO_ROOT/db2/create-sfgdb.sql"
  # db2 CLP exits 1 or 2 for warnings; 4 or 8 are real errors
  set +e; db2 "db2 -tvf /tmp/create-sfgdb.sql"; rc=$?; set -e
  [[ $rc -le 2 ]] || { echo "ERROR: database creation failed (rc=$rc)" >&2; exit 1; }
  log "Restarting the instance so log settings take effect"
  db2 "db2stop force; db2start" || true
fi

log "Check"
db2 "db2 connect to SFGDB >/dev/null && db2 get db cfg for SFGDB | grep -E 'Database page size|LOGFILSIZ|LOGPRIMARY|LOGSECOND'"
echo "SFG will connect to db2.${DB2_NS}.svc.cluster.local:50000 as db2inst1"
