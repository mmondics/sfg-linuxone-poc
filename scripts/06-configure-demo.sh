#!/usr/bin/env bash
# Configures the File Gateway demo through the REST APIs on the API server:
#   community -> producer and consumer partners -> routing channel template -> routing channel.
# The partners are fictional: a bank sends its daily ACH payment batch to a clearing house.
# Safe to re-run: each object is created only if it does not exist.
#
#   scripts/06-configure-demo.sh               configure, and write a sample ACH file to build/
#                                              for the producer to upload in myFileGateway
#   scripts/06-configure-demo.sh --check FILE  after an upload: did FILE route and reach the consumer?
#
# The upload itself is done by hand as the producer: File Gateway takes the producer from the
# user who adds the file, so a file added through the API by SFG_API_USER fails to route
# ("producer" is null).
#
# Needs SFG_API_USER / SFG_API_PASSWORD. In this POC that can be admin: sfg/override.yaml sets
# user.allowSuperUserAccess=true on the API server. Without that setting (real environments) use a
# user that is not a superuser and holds the APIUser permission; see README step 06.
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
need_cmd oc curl jq
require SFG_API_USER SFG_API_PASSWORD DEMO_PARTNER_PASSWORD

CHECK_FILE=""
case "${1:-}" in
  "") ;;
  --check) CHECK_FILE="${2:-}"; [[ -n "$CHECK_FILE" ]] || { echo "usage: $0 --check FILE_NAME" >&2; exit 2; } ;;
  *) echo "usage: $0 [--check FILE_NAME]" >&2; exit 2 ;;
esac

COMMUNITY="${DEMO_COMMUNITY:-finserv_demo}"
PRODUCER="${DEMO_PRODUCER:-lakeshorebank}"        # Lakeshore Savings Bank (fictional)
CONSUMER="${DEMO_CONSUMER:-graniteclearing}"      # Granite Clearing House (fictional)
TEMPLATE="${DEMO_TEMPLATE:-ach_bank_to_clearing}" # letters, digits, spaces, underscores only
FILE_PATTERN="${DEMO_FILE_PATTERN:-.+\\.txt}"     # Java regex over the whole file name
[[ ${#DEMO_PARTNER_PASSWORD} -ge 6 ]] || { echo "ERROR: DEMO_PARTNER_PASSWORD needs 6+ characters" >&2; exit 1; }

HOST=$(oc get route "${RELEASE}-sfg-api-internal-route" -n "$SFG_NS" -o jsonpath='{.spec.host}')
B2B="https://${HOST}/B2BAPIs/svc"
SFGAPI="https://${HOST}/sfgapis"

# api METHOD URL [JSON]: sets HTTP_CODE and BODY. The password goes to curl on a file
# descriptor, not the command line. -k: the route uses the cluster's ingress certificate.
api() {
  local out data=()
  [[ -n "${3:-}" ]] && data=(-H 'Content-Type: application/json' --data-binary "$3")
  out=$(curl -sk -X "$1" -K <(printf 'user = "%s:%s"\n' "$SFG_API_USER" "$SFG_API_PASSWORD") \
    -H 'Accept: application/json' ${data[@]+"${data[@]}"} -w '\n%{http_code}' "$2")
  HTTP_CODE=${out##*$'\n'}
  BODY=${out%$'\n'*}
}
fail() { echo "ERROR: $1 (HTTP $HTTP_CODE): $BODY" >&2; exit 1; }
urlenc() { jq -rn --arg v "$1" '$v|@uri'; }

log "Checking API access as $SFG_API_USER at $HOST"
api GET "$B2B/communities/"
case "$HTTP_CODE" in
  200|404) ;;
  401) echo "ERROR: the B2B API refused $SFG_API_USER. Check the password (the dashboard forces a change at" >&2
       echo "first login). A superuser such as admin works only with user.allowSuperUserAccess=true (set in" >&2
       echo "sfg/override.yaml); otherwise use a non-superuser with the APIUser permission. See README step 06." >&2; exit 1 ;;
  *) fail "B2B API not available (is the API server pod ready?)" ;;
esac


# check FILE: report the arrived-file state, then the route to the consumer.
check() {
  local f=$1 state route
  log "Checking $f"
  api GET "$B2B/fgarrivedfiles/?fileName=$(urlenc "$f")"
  [[ $HTTP_CODE == 200 || $HTTP_CODE == 404 ]] || fail "reading arrived files"
  state=$(jq -r '[.[]?] | max_by(.createTs) | .arrivedFileState // empty' <<<"$BODY" 2>/dev/null || true)
  if [[ -z "$state" ]]; then
    echo "File Gateway has not seen $f. Upload it as $PRODUCER to \"/\" (not \"/Inbox\"), and check the name." >&2
    exit 1
  fi
  echo "arrived file: $state"
  if [[ "$state" != Routed ]]; then
    echo "Not routed. File Gateway > Routes > Activity shows the FG_ error for $f; after fixing it, Replay the file there." >&2
    exit 1
  fi
  api GET "$B2B/fgroutes/?fileName=$(urlenc "$f")"
  route=$(jq -r '[.[]?] | max_by(.createTs) | "\(.consOrgName // "?") \(.state // "?")"' <<<"$BODY" 2>/dev/null || true)
  echo "route: ${route:-none}"
  [[ "$route" == "$CONSUMER Complete" ]] \
    || { echo "Not delivered to $CONSUMER yet; see File Gateway > Routes > Activity" >&2; exit 1; }
  echo "Delivered: $CONSUMER sees $f under /Inbox in myFileGateway > Download Files."
}

if [[ -n "$CHECK_FILE" ]]; then check "$CHECK_FILE"; exit 0; fi

log "Community $COMMUNITY"
api GET "$B2B/communities/?commName=$(urlenc "$COMMUNITY")"
if [[ $HTTP_CODE == 200 ]] && jq -e --arg n "$COMMUNITY" 'any(.[]?; .name == $n)' <<<"$BODY" >/dev/null; then
  echo "exists"
else
  api POST "$B2B/communities/" "$(jq -n --arg n "$COMMUNITY" '{name: $n,
    partnersInitiateConnections: true, partnersListenForConnections: false,
    ftpListening: false, sshListening: false, cdListening: false, wsListening: false,
    s3listening: false, partnerNotificationsEnabled: false}')"
  [[ $HTTP_CODE == 201 ]] || fail "creating community $COMMUNITY"
  echo "created"
fi

# partner USERNAME ROLE(producer|consumer) ORGANIZATION CONTACT_GIVEN CONTACT_SURNAME
partner() {
  local user=$1 role=$2 org=$3
  log "Partner $user ($org, $role)"
  api GET "$B2B/tradingpartners/?searchFor=$(urlenc "$user")"
  if [[ $HTTP_CODE == 200 ]] && jq -e --arg u "$user" 'any(.[]?; .partnerName == $u or .username == $u)' <<<"$BODY" >/dev/null; then
    echo "exists"; return
  fi
  api POST "$B2B/tradingpartners/" "$(jq -n --arg u "$user" --arg p "$DEMO_PARTNER_PASSWORD" \
    --arg c "$COMMUNITY" --arg org "$org" --arg g "$4" --arg s "$5" --arg role "$role" '{
      partnerName: $u, username: $u, password: $p, authenticationType: "Local", community: $c,
      givenName: $g, surname: $s, emailAddress: ($u + "@example.com"), phone: "555-0100",
      addressLine1: $org, isInitiatingProducer: ($role == "producer"), isListeningProducer: false,
      isInitiatingConsumer: ($role == "consumer"), isListeningConsumer: false,
      doesUseSSH: true, keyEnabled: false, useGlobalMailbox: false, textMode: false,
      doesRequireCompressedData: false, doesRequireEncryptedData: false, doesRequireSignedData: false}')"
  [[ $HTTP_CODE == 201 ]] || fail "creating partner $user"
  echo "created (myFileGateway login: $user)"
}
partner "$PRODUCER" producer "Lakeshore Savings Bank" "Payments" "Operations"
partner "$CONSUMER" consumer "Granite Clearing House" "Settlement" "Desk"

log "Routing channel template $TEMPLATE (pattern $FILE_PATTERN)"
api GET "$SFGAPI/routingchanneltemplates/?templateName=$(urlenc "$TEMPLATE")"
if [[ $HTTP_CODE == 200 ]]; then
  echo "exists"
else
  payload=$(jq --arg t "$TEMPLATE" --arg fp "$FILE_PATTERN" '
    walk(if . == "TEMPLATE_NAME" then $t elif . == "FILE_PATTERN" then $fp else . end)' \
    "$REPO_ROOT/sfg/demo-template.json")
  api POST "$SFGAPI/routingchanneltemplates/" "$payload"
  [[ $HTTP_CODE == 201 ]] || fail "creating template $TEMPLATE"
  echo "created"
fi

log "Routing channel $PRODUCER -> $CONSUMER"
api GET "$B2B/routingchannels/?searchByTemplate=$(urlenc "$TEMPLATE")&searchByProducer=$(urlenc "$PRODUCER")&searchByConsumer=$(urlenc "$CONSUMER")"
if [[ $HTTP_CODE == 200 ]] && jq -e 'length > 0' <<<"$BODY" >/dev/null 2>&1; then
  echo "exists"
else
  api POST "$B2B/routingchannels/" "$(jq -n --arg t "$TEMPLATE" --arg p "$PRODUCER" --arg c "$CONSUMER" \
    '{templateName: $t, producer: $p, consumer: $c}')"
  [[ $HTTP_CODE == 201 ]] || fail "creating routing channel"
  echo "created"
fi

FILE="ACH_LAKESHORE_$(date +%Y%m%d)_001.txt"
mkdir -p "$REPO_ROOT/build"
# A short NACHA-style payroll batch. Routing numbers start with 99, a prefix the ABA never
# assigns, so they belong to no real bank; account numbers and names are fictional.
cat > "$REPO_ROOT/build/$FILE" <<'ACH'
101 999999992 9999999901912100000A094101GRANITE CLEARING HOUSE LAKESHORE SAVINGS BANK
5220LAKESHORE SAVINGS1234567890PPDPAYROLL         261211   1999999990000001
62299999999212345678901    0000125000EMP0001        JORDAN RIVERS           0999999990000001
62299999999298765432109    0000098750EMP0002        CASEY MORGAN            0999999990000002
822000000201999999980000000000000000002237501234567890                         999999990000001
9000001000001000000020199999998000000000000000000223750
ACH

cat <<MSG

Demo configured. Sample file: build/$FILE

  1. myFileGateway (private window): https://${HOST/sfg-api/sfg-asi}/myfilegateway
     log in as $PRODUCER, Upload Files, Mailbox Path "/" (not "/Inbox"), send build/$FILE.
     Only names matching $FILE_PATTERN are routed.
  2. File Gateway as fg_sysadmin: Routes > Activity shows it Routed, then Delivered.
  3. myFileGateway as $CONSUMER: Download Files, /Inbox.
  4. Optional: $0 --check $FILE
MSG
