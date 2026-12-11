#!/usr/bin/env bash
# Adds SFTP to the File Gateway demo from 06-configure-demo.sh, through the B2B REST API:
#   SSH host key -> SFTP Server Adapter 2.0 on the AC node, reached through the AC backend
#   NodePort (sftp-1, 30201 in sfg/override.yaml).
# Run after 06-configure-demo.sh (it uses the same partners). Safe to re-run: each object is
# created only if it does not exist.
#
#   scripts/07-configure-sftp.sh          configure, write build/sftp/known_hosts, print the
#                                         sftp commands for the demo
#   scripts/07-configure-sftp.sh --test   also send a sample file over SFTP as the producer,
#                                         wait for delivery, download it as the consumer and
#                                         compare the two
#
# Unlike the myFileGateway upload, an SFTP upload is made by the partner itself, so --test runs
# the whole flow without a browser. It logs in with DEMO_PARTNER_PASSWORD through SSH_ASKPASS,
# which needs OpenSSH 8.4+ (or sshpass).
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
need_cmd oc curl jq ssh ssh-keygen ssh-keyscan sftp
require SFG_API_USER SFG_API_PASSWORD DEMO_PARTNER_PASSWORD

TEST=false
case "${1:-}" in
  "") ;;
  --test) TEST=true ;;
  *) echo "usage: $0 [--test]" >&2; exit 2 ;;
esac

PRODUCER="${DEMO_PRODUCER:-lakeshorebank}"
CONSUMER="${DEMO_CONSUMER:-graniteclearing}"
KEY_NAME="${DEMO_SFTP_KEY:-sfg_demo_sftp_host_key}"  # no spaces or special characters
ADAPTER="${DEMO_SFTP_ADAPTER:-DEMO_SFTP_SERVER}"
SFTP_DIR="$REPO_ROOT/build/sftp"
KNOWN_HOSTS="$SFTP_DIR/known_hosts"
mkdir -p "$SFTP_DIR"

api_init

log "Partners from 06-configure-demo.sh"
for u in "$PRODUCER" "$CONSUMER"; do
  api GET "$B2B/tradingpartners/?searchFor=$(urlenc "$u")"
  if ! { [[ $HTTP_CODE == 200 ]] && jq -e --arg u "$u" 'any(.[]?; .partnerName == $u or .username == $u)' <<<"$BODY" >/dev/null; }; then
    echo "ERROR: partner $u not found; run scripts/06-configure-demo.sh first" >&2; exit 1
  fi
  echo "$u ok"
done

# The B2B API has no host identity key resource, but host and user identity keys are the same
# kind of object in B2B Integrator (table SSH_KEY_PAIR), and the SFTP adapter accepts a key
# created as a user identity key as its host key. The private key is generated locally and kept
# in build/sftp (git-ignored); it is only needed until SFG has it.
log "SSH host key $KEY_NAME"
api GET "$B2B/sshuseridentitykeys/$(urlenc "$KEY_NAME")"
if [[ $HTTP_CODE == 200 ]]; then
  echo "exists"
else
  [[ -f "$SFTP_DIR/host_key" ]] \
    || ssh-keygen -q -t rsa -b 3072 -m PEM -N "" -C "$KEY_NAME" -f "$SFTP_DIR/host_key"
  api POST "$B2B/sshuseridentitykeys/" "$(jq -n --arg n "$KEY_NAME" \
    --arg k "$(base64 < "$SFTP_DIR/host_key" | tr -d '\n')" \
    '{keyName: $n, privateKeyData: $k, keyStatusEnabled: true}')"
  [[ $HTTP_CODE == 201 ]] || fail "creating SSH key $KEY_NAME"
  echo "created"
  api GET "$B2B/sshuseridentitykeys/$(urlenc "$KEY_NAME")"
  [[ $HTTP_CODE == 200 ]] || fail "reading SSH key $KEY_NAME"
fi
KEY_ID=$(jq -r '.keyId' <<<"$BODY")
KEY_FP=$(jq -r '.keyFingerPrint' <<<"$BODY")
echo "fingerprint $KEY_FP"

# The adapter listens inside the AC pod on the Service's targetPort; clients use the nodePort.
SVC="${RELEASE}-sfg-ac-backend-svc"
LISTEN_PORT=$(oc get svc "$SVC" -n "$SFG_NS" -o jsonpath='{.spec.ports[?(@.name=="sftp-1")].targetPort}')
NODE_PORT=$(oc get svc "$SVC" -n "$SFG_NS" -o jsonpath='{.spec.ports[?(@.name=="sftp-1")].nodePort}')
[[ -n "$LISTEN_PORT" && -n "$NODE_PORT" ]] \
  || { echo "ERROR: no port named sftp-1 on service $SVC (see ac.backendService in sfg/override.yaml)" >&2; exit 1; }

# The AC server's B2B Integrator node name (node1AC1 for the first AC pod).
AC_POD=$(grep -m1 'ac-server' < <(oc get pods -n "$SFG_NS" -o name))
AC_NODE=$(oc exec -n "$SFG_NS" "$AC_POD" -c ac -- sh -c \
  'grep -rhoE "node[0-9]+AC[0-9]+" /ibm/b2bi/install/properties/sandbox.cfg /ibm/b2bi/install/properties/*.properties 2>/dev/null | head -1')
[[ -n "$AC_NODE" ]] || { echo "ERROR: could not read the AC node name from $AC_POD" >&2; exit 1; }

log "SFTP Server Adapter $ADAPTER (node $AC_NODE, port $LISTEN_PORT)"
api GET "$B2B/serviceinstances/?serviceName=$(urlenc "$ADAPTER")"
if [[ $HTTP_CODE == 200 ]] && jq -e 'length > 0' <<<"$BODY" >/dev/null 2>&1; then
  echo "exists ($(jq -r '.[0] | "node \(.targetEnv), " + (if .activeStatus == 1 then "enabled" else "DISABLED" end)' <<<"$BODY"))"
else
  parms=""
  add() { parms+="'$1':'$2',"; }
  add ServerListenPort "$LISTEN_PORT"
  add PServerAndClusterNodeNames "$AC_NODE|local"   # the AC node's local perimeter server
  add LocalHostKeyId "$KEY_ID"
  add RequiredAuthentication EITHER                 # password or public key
  add Protocols SFTP
  add IOProvider NIO2
  add PayloadRepository mailbox
  add DocumentStorageType db                        # appDocumentsPVC is disabled: documents in Db2
  add IdleConnectionTimeout 5
  add ResumptionTimeout 48
  add TransferThreadPoolSize 400
  add NIOWorker 8
  add CopyBufferSize 32768
  add RestrictUsers false
  add ChangeDirectory false
  add EnableDistributedMailbox false
  # definitionName takes the service type name although the API documents an integer. The
  # description may not contain spaces.
  api POST "$B2B/serviceinstances/" "$(jq -n --arg s "$ADAPTER" --arg e "$AC_NODE" --arg p "$parms" \
    '{definitionName: "SFTPServerAdapter20", serviceName: $s, targetEnv: $e, instParms: $p,
      description: "File_Gateway_demo_SFTP_server", Status: true}')"
  # Starting the adapter can outlast the router's 30 s timeout (HTTP 504); the create goes on.
  [[ $HTTP_CODE == 201 || $HTTP_CODE == 504 ]] || fail "creating adapter $ADAPTER"
  for _ in $(seq 1 24); do
    api GET "$B2B/serviceinstances/?serviceName=$(urlenc "$ADAPTER")"
    [[ $HTTP_CODE == 200 ]] && jq -e 'length > 0' <<<"$BODY" >/dev/null 2>&1 && break
    sleep 5
  done
  jq -e 'length > 0' <<<"$BODY" >/dev/null 2>&1 || fail "adapter $ADAPTER not found after create"
  echo "created"
fi

# Any node's IP reaches a NodePort; DEMO_SFTP_HOST overrides (for example a load balancer).
SFTP_HOST="${DEMO_SFTP_HOST:-$(oc get nodes -l node-role.kubernetes.io/worker \
  -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')}"

# scan_sftp TRIES: sets scan to the host key the NodePort presents, trying every 5 s.
scan_sftp() {
  scan=""
  for _ in $(seq 1 "$1"); do
    scan=$(ssh-keyscan -p "$NODE_PORT" -T 5 -t rsa "$SFTP_HOST" 2>/dev/null || true)
    [[ -n "$scan" ]] && return 0
    sleep 5
  done
  return 1
}

log "Waiting for SFTP on ${SFTP_HOST}:${NODE_PORT}"
if ! scan_sftp 12; then
  # Seen once: an adapter created right after a same-named one was deleted was saved and enabled
  # but never started on the AC node. Disabling and re-enabling it through the API starts it.
  # The update needs every field (a partial body fails with a NullPointerException, HTTP 500).
  echo "not answering after 60 s; disabling and re-enabling $ADAPTER"
  api GET "$B2B/serviceinstances/?serviceName=$(urlenc "$ADAPTER")"
  current=$(jq -c '.[0]' <<<"$BODY")
  id=$(jq -r '.serviceId' <<<"$current")
  for enable in false true; do
    api PUT "$B2B/serviceinstances/$id" "$(jq -c --argjson e "$enable" \
      '{serviceName, description, targetEnv, instParms, Enable: $e}' <<<"$current")"
    [[ $HTTP_CODE == 200 ]] || fail "setting Enable=$enable on $ADAPTER"
  done
  scan_sftp 24 || { echo "ERROR: nothing answers on ${SFTP_HOST}:${NODE_PORT}; see the AC log (oc logs ${AC_POD#pod/} -n $SFG_NS | grep -i sftp) and: oc get networkpolicy -n $SFG_NS" >&2; exit 1; }
fi
seen_fp=$(ssh-keygen -lf <(echo "$scan") | awk '{print $2}')
[[ "$seen_fp" == "$KEY_FP" ]] \
  || { echo "ERROR: ${SFTP_HOST}:${NODE_PORT} presents $seen_fp, not $KEY_NAME ($KEY_FP)" >&2; exit 1; }
echo "$scan" > "$KNOWN_HOSTS"
echo "host key matches; written to build/sftp/known_hosts"

SFTP_OPTS=(-P "$NODE_PORT" -o "UserKnownHostsFile=$KNOWN_HOSTS" -o StrictHostKeyChecking=yes)

if $TEST; then
  # sftp_as USER BATCHFILE: non-interactive password login. The password reaches ssh through
  # an askpass helper reading the environment, never the command line.
  sftp_as() {
    # shellcheck disable=SC2054  # the comma belongs to the ssh option value
    local opts=("${SFTP_OPTS[@]}" -o PubkeyAuthentication=no -b "$2"
                -o PreferredAuthentications=password,keyboard-interactive)
    if command -v sshpass >/dev/null; then
      SSHPASS="$DEMO_PARTNER_PASSWORD" sshpass -e sftp "${opts[@]}" "$1@$SFTP_HOST"
    else
      # shellcheck disable=SC2016  # $SFTP_DEMO_PASSWORD is expanded by the helper, not here
      printf '#!/bin/sh\nprintf "%%s\\n" "$SFTP_DEMO_PASSWORD"\n' > "$SFTP_DIR/askpass.sh"
      chmod 700 "$SFTP_DIR/askpass.sh"
      SFTP_DEMO_PASSWORD="$DEMO_PARTNER_PASSWORD" SSH_ASKPASS="$SFTP_DIR/askpass.sh" \
        SSH_ASKPASS_REQUIRE=force DISPLAY="${DISPLAY:-:0}" sftp -o BatchMode=no "${opts[@]}" "$1@$SFTP_HOST"
    fi
  }
  if ! command -v sshpass >/dev/null; then
    ver=$(ssh -V 2>&1 | sed -nE 's/^OpenSSH_([0-9]+)\.([0-9]+).*/\1 \2/p')
    read -r major minor <<<"${ver:-0 0}"
    (( major > 8 || (major == 8 && minor >= 4) )) \
      || { echo "ERROR: --test needs OpenSSH 8.4+ (SSH_ASKPASS_REQUIRE) or sshpass" >&2; exit 1; }
  fi

  FILE="ACH_LAKESHORE_$(date +%Y%m%d)_SFTP_$(date +%H%M%S).txt"
  sample=$(find "$REPO_ROOT/build" -maxdepth 1 -name 'ACH_LAKESHORE_*_001.txt' | sort | tail -1)
  [[ -n "$sample" ]] || { echo "ERROR: no sample file in build/; run scripts/06-configure-demo.sh" >&2; exit 1; }
  cp "$sample" "$SFTP_DIR/$FILE"

  log "Sending $FILE over SFTP as $PRODUCER"
  printf 'put %s\n' "$SFTP_DIR/$FILE" > "$SFTP_DIR/put.batch"
  sftp_as "$PRODUCER" "$SFTP_DIR/put.batch"

  log "Waiting for delivery to $CONSUMER"
  delivered=false
  for _ in $(seq 1 24); do
    if "$(dirname "$0")/06-configure-demo.sh" --check "$FILE" >/dev/null 2>&1; then delivered=true; break; fi
    sleep 5
  done
  $delivered || { "$(dirname "$0")/06-configure-demo.sh" --check "$FILE"; exit 1; }
  echo "routed and delivered"

  log "Downloading it over SFTP as $CONSUMER"
  rm -rf "$SFTP_DIR/download"; mkdir -p "$SFTP_DIR/download"
  printf 'get /Inbox/%s %s/\n' "$FILE" "$SFTP_DIR/download" > "$SFTP_DIR/get.batch"
  sftp_as "$CONSUMER" "$SFTP_DIR/get.batch"
  cmp -s "$SFTP_DIR/$FILE" "$SFTP_DIR/download/$FILE" \
    || { echo "ERROR: the downloaded file differs from the one sent" >&2; exit 1; }
  echo "PASS: $FILE went $PRODUCER -> SFG -> $CONSUMER over SFTP, byte for byte"
fi

cat <<MSG

SFTP configured: ${SFTP_HOST}:${NODE_PORT}, host key fingerprint $KEY_FP
Partner passwords are DEMO_PARTNER_PASSWORD from .env.

  1. Send as the producer (to its home directory "/", not "/Inbox"):
       sftp -P $NODE_PORT -o UserKnownHostsFile=build/sftp/known_hosts $PRODUCER@$SFTP_HOST
       sftp> put build/<file>.txt
  2. File Gateway as fg_sysadmin: Routes > Activity shows it Routed, then Delivered.
  3. Receive as the consumer:
       sftp -P $NODE_PORT -o UserKnownHostsFile=build/sftp/known_hosts $CONSUMER@$SFTP_HOST
       sftp> get Inbox/<file>.txt
  4. Optional: scripts/06-configure-demo.sh --check <file>.txt
MSG
