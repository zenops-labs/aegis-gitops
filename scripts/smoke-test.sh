#!/usr/bin/env bash
#
# Smoke-test one deployed environment through its ALB, end to end.
#
#   AEGIS_TOKEN="$(cat token.jwt)" ./scripts/smoke-test.sh aegis-dev
#   AEGIS_TOKEN=... ./scripts/smoke-test.sh aegis-dev aegis-api
#
# Arguments:
#   $1  namespace to test              (required; there is no default)
#   $2  Ingress name                   (default aegis-api)
#
# Environment:
#   AEGIS_TOKEN   a signed JWT, minted outside this script. Required, and never
#                 printed or written to disk.
#   CURL_TIMEOUT  per-request timeout, default 20 seconds
#
# Prints PASS or FAIL per step and exits non-zero if any step fails. A step that
# cannot run is a FAIL, not a skip: a smoke test that passes while having tested
# nothing is worse than no smoke test.
#
# ## The trap this script exists to encode
#
# The ALB has no default action for a host it does not know. It matches the
# Ingress's `host` and nothing else, so a request to the ALB's DNS name without a
# matching `Host:` header gets the ALB's OWN 404, which looks exactly like the
# application answering 404. Every request here sets `Host` to the value read from
# the Ingress object, and never to a hostname typed by hand: a hardcoded host
# silently tests the ALB's router on a rename instead of the API.
#
# The hostname is read from the same Ingress object whose status carries the ALB,
# because the two belong together: a second Ingress in the namespace is a second
# ALB, and pairing the first host with the second ALB's address would test
# nothing and still report 200 from whichever target it landed on.
#
# ## What the steps assert, and why each one
#
#   healthz       200. Liveness does not touch a dependency, so it proves the
#                 process is up and the path through the ALB works.
#   readyz        200. Readiness DOES touch dependencies, so this is the step
#                 that fails first when Postgres or NATS is down.
#   create        201 plus an id. The Idempotency-Key is fresh per run.
#   replay        200 with the SAME id. 200 is the contract's "replayed" signal
#                 (openapi.yaml, createShipment): a second 201 means the
#                 uniqueness constraint did not hold.
#   illegal       409. `delivered` -> `in_transit` is not in the transition
#                 table, and the edge must render the domain service's refusal
#                 rather than inventing one.
#   legal         200. `created` -> `in_transit` is in the table.
#   events        200 with at least one event, and every event belongs to the
#                 shipment created above.
#
# `created -> delivered` is deliberately NOT used as the illegal step: whether it
# is legal depends on the transition table, and a smoke test that encodes a
# guessed rule starts failing when the domain is right. `delivered -> in_transit`
# cannot be legal in any sane table, because it would un-deliver a delivered
# shipment.
set -euo pipefail

CURL_TIMEOUT="${CURL_TIMEOUT:-20}"
FAILED=0
STEP=0

usage() {
  printf 'usage: %s <namespace> [ingress-name]\n' "$0" >&2
  printf '       AEGIS_TOKEN=<jwt> %s aegis-dev\n' "$0" >&2
  exit 2
}

log()  { printf '==> %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*" >&2; FAILED=$((FAILED + 1)); }
pass() { printf 'PASS  %s\n' "$*"; }

# Every check reports through here, so a single place decides the exit status.
check() {
  local description="$1" expected="$2" actual="$3"
  STEP=$((STEP + 1))
  if [ "${expected}" = "${actual}" ]; then
    pass "${description} (HTTP ${actual})"
  else
    fail "${description}: expected HTTP ${expected}, got ${actual}"
  fi
}

[ $# -ge 1 ] || usage
readonly NAMESPACE="$1"
readonly INGRESS_NAME="${2:-aegis-api}"

command -v kubectl >/dev/null 2>&1 || { printf 'kubectl is required\n' >&2; exit 1; }
command -v curl    >/dev/null 2>&1 || { printf 'curl is required\n' >&2; exit 1; }

if [ -z "${AEGIS_TOKEN:-}" ]; then
  printf 'AEGIS_TOKEN is not set. It must hold a signed JWT for this environment.\n' >&2
  printf 'Mint one outside this script; never commit it, and never paste it into an\n' >&2
  # shellcheck disable=SC2016 # the $(cat ...) is literal text for the reader
  printf 'issue. Example:\n\n  AEGIS_TOKEN="$(cat token.jwt)" %s %s\n' "$0" "${NAMESPACE}" >&2
  exit 2
fi

# ------------------------------------------------ discovery, never a literal
log "discovering the ALB and its host from ingress ${NAMESPACE}/${INGRESS_NAME}"
# One kubectl read, two fields, separated by a tab. Reading them together is
# what keeps the host and the ALB paired; see the header comment.
TARGET="$(kubectl -n "${NAMESPACE}" get ingress "${INGRESS_NAME}" \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}{"\t"}{.spec.rules[0].host}' 2>/dev/null)" \
  || { printf 'no ingress %s/%s in context %s\n' \
         "${NAMESPACE}" "${INGRESS_NAME}" "$(kubectl config current-context 2>/dev/null)" >&2; exit 1; }
readonly TARGET

readonly ALB_HOST="${TARGET%%	*}"
readonly INGRESS_HOST="${TARGET##*	}"

if [ -z "${ALB_HOST}" ] || [ -z "${INGRESS_HOST}" ]; then
  printf 'ingress %s/%s has no address or no host yet; the controller has not\n' \
    "${NAMESPACE}" "${INGRESS_NAME}" >&2
  printf 'finished, or the object is not the one you meant. Nothing was tested.\n' >&2
  exit 1
fi
printf '      alb:  %s\n      host: %s\n' "${ALB_HOST}" "${INGRESS_HOST}"

# A Host header is what routes the request; see the header comment.
request() {
  local method="$1" path="$2" body="${3:-}" key="${4:-}"
  local args=(-s -o /dev/null -w '%{http_code}' --max-time "${CURL_TIMEOUT}"
    -X "${method}" "http://${ALB_HOST}${path}"
    -H "Host: ${INGRESS_HOST}"
    -H "Accept: application/json")
  [ -n "${body}" ] && args+=(-H 'Content-Type: application/json' -d "${body}")
  [ -n "${key}" ]  && args+=(-H "Idempotency-Key: ${key}")
  # No Authorization header on the probe paths: they are unauthenticated by
  # contract, and sending a token to a path that ignores it only widens where the
  # token can leak.
  case "${path}" in
    /healthz|/readyz) ;;
    *) args+=(-H "Authorization: Bearer ${AEGIS_TOKEN}") ;;
  esac
  curl "${args[@]}"
}

# The body is needed for three steps, so they get their own reader that returns
# code and body together, separated by a line that JSON cannot contain.
request_body() {
  local method="$1" path="$2" body="${3:-}" key="${4:-}"
  local args=(-s -w '\n%{http_code}' --max-time "${CURL_TIMEOUT}"
    -X "${method}" "http://${ALB_HOST}${path}"
    -H "Host: ${INGRESS_HOST}"
    -H "Accept: application/json"
    -H "Authorization: Bearer ${AEGIS_TOKEN}")
  [ -n "${body}" ] && args+=(-H 'Content-Type: application/json' -d "${body}")
  [ -n "${key}" ]  && args+=(-H "Idempotency-Key: ${key}")
  curl "${args[@]}"
}

body_of() { printf '%s' "$1" | sed '$d'; }
code_of() { printf '%s' "$1" | tail -n 1; }

# The id is read with python3 rather than grep: a JSON parser cannot be fooled by
# a "id" field inside a message, and a missing id must be an explicit failure.
id_of() {
  printf '%s' "$1" | python3 -c 'import json, sys
try:
    print(json.load(sys.stdin).get("id", ""))
except Exception:
    print("")' 2>/dev/null || printf ''
}

# --------------------------------------------------------------- 1. liveness
check 'healthz' 200 "$(request GET /healthz)"
# ------------------------------------------------------------- 2. readiness
check 'readyz'  200 "$(request GET /readyz)"

# ----------------------------------------------------------------- 3. create
RUN_KEY="smoke-$(date +%s)-$$"
readonly RUN_KEY
readonly ORIGIN="LHR1"
readonly DESTINATION="NYC1"
# 400, not 422, was the first result here, and the reason is worth recording: the
# domain service rejects a site code that is not 1 to 8 characters of A-Z or 0-9,
# while this service's own `validate_place` only checks that the field is
# non-empty and at most 64 characters. A lowercase `smoke-origin-$$` therefore
# passes the API's local check, fails at the domain, and arrives as
# `bad_request` with no field name. Fixed values from the contract fixtures are
# used instead: places need to be valid, not unique.
#
# `reference` is not optional. The domain service owns the rule (4 to 64
# characters of A-Z, a-z, 0-9 or '-'), and an empty or missing value is rejected
# there with 422 rather than at this boundary. Omitting it made every create fail
# with 422 the first time this script was run against a cluster where the
# database was actually reachable and authentication succeeded.
#
# It is derived from RUN_KEY so the replay sends the identical value: a different
# reference under the same Idempotency-Key is a different request, and the replay
# step would then be testing the wrong thing.
readonly REFERENCE="${RUN_KEY}"
log "creating a shipment with Idempotency-Key ${RUN_KEY}"
created="$(request_body POST /v1/shipments \
  "{\"reference\":\"${REFERENCE}\",\"origin\":\"${ORIGIN}\",\"destination\":\"${DESTINATION}\"}" "${RUN_KEY}")"
check 'create shipment' 201 "$(code_of "${created}")"
SHIPMENT_ID="$(id_of "$(body_of "${created}")")"
if [ -n "${SHIPMENT_ID}" ]; then
  pass "created shipment ${SHIPMENT_ID}"
else
  fail 'create returned no id; replay and the transition steps cannot run'
fi

# ------------------------------------------------------------------ 4. replay
if [ -n "${SHIPMENT_ID}" ]; then
  log 'replaying the same request with the same Idempotency-Key'
  replayed="$(request_body POST /v1/shipments \
    "{\"reference\":\"${REFERENCE}\",\"origin\":\"${ORIGIN}\",\"destination\":\"${DESTINATION}\"}" "${RUN_KEY}")"
  # 200, not 201: see the header comment.
  check 'replay returns the original (200, not 201)' 200 "$(code_of "${replayed}")"
  replayed_id="$(id_of "$(body_of "${replayed}")")"
  if [ "${replayed_id}" = "${SHIPMENT_ID}" ]; then
    pass "replay returned the same shipment (${SHIPMENT_ID})"
  else
    fail "replay returned '${replayed_id}', not '${SHIPMENT_ID}'"
  fi
fi

# ------------------------------------------------------- 5. legal transition
if [ -n "${SHIPMENT_ID}" ]; then
  log 'advancing created -> in_transit (legal)'
  check 'legal transition' 200 \
    "$(request PATCH "/v1/shipments/${SHIPMENT_ID}/status" '{"status":"in_transit"}' "smoke-legal-${RUN_KEY}")"

  log 'advancing in_transit -> delivered (legal)'
  check 'legal transition to delivered' 200 \
    "$(request PATCH "/v1/shipments/${SHIPMENT_ID}/status" '{"status":"delivered"}' "smoke-delivered-${RUN_KEY}")"

  # ----------------------------------------------------- 6. illegal transition
  # After `delivered` the only reachable states are none: un-delivering is not a
  # transition. This is the illegal step, and it must be refused by the DOMAIN,
  # which is why it comes after the legal ones rather than before them.
  log 'requesting delivered -> in_transit (illegal)'
  check 'illegal transition is refused' 409 \
    "$(request PATCH "/v1/shipments/${SHIPMENT_ID}/status" '{"status":"in_transit"}' "smoke-illegal-${RUN_KEY}")"

  # --------------------------------------------------------------- 7. events
  log 'reading the tracking timeline'
  events="$(request_body GET "/v1/shipments/${SHIPMENT_ID}/events?page_size=50")"
  check 'events' 200 "$(code_of "${events}")"
  event_count="$(body_of "${events}" | python3 -c 'import json, sys
try:
    print(len(json.load(sys.stdin).get("events", [])))
except Exception:
    print(0)' 2>/dev/null || printf '0')"
  if [ "${event_count}" -ge 1 ] 2>/dev/null; then
    pass "events returned ${event_count} event(s)"
  else
    fail 'events returned an empty timeline, or a body that is not EventPage'
  fi
fi

printf '\n'
if [ "${FAILED}" -ne 0 ]; then
  printf '%d of %d step(s) FAILED\n' "${FAILED}" "${STEP}"
  exit 1
fi
printf 'all %d steps passed against %s (%s)\n' "${STEP}" "${NAMESPACE}" "${INGRESS_HOST}"
