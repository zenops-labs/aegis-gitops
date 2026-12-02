#!/usr/bin/env bash
#
# Prove that NetworkPolicy is ENFORCED, not merely applied.
#
# ## Why this script exists
#
# For weeks this cluster had a default-deny policy in every environment
# namespace and no component enforcing it. `dev -> staging:50051` was reachable
# the whole time, and every document that described the cluster as
# network-isolated was describing an intention.
#
# A policy object that exists proves nothing. The VPC CNI shipped with
# `--enable-network-policy=false` and no policy agent, so iptables never saw a
# single rule. The only honest test is a packet.
#
# ## How "denied" is distinguished from "nothing listening"
#
# The naive version of this test asserts that the connection fails. That proves
# nothing: a refused connection and a dropped packet both "fail", and a missing
# server produces the same message as a correct policy.
#
# The distinction used here is in two parts:
#
#   1. The listener is proved FIRST, independently of the probe. A staging
#      `aegis-api` pod is Ready only when its `/readyz` gRPC call to
#      `aegis-shipment:50051` succeeds (src/routes.rs in aegis-api), so a Ready
#      target is a live listener, not an assumption. Its own 8080 is proved by
#      the kubelet's readiness probe.
#   2. The probe then connects from the source namespace, and the result is one
#      of: open (a policy gap), blocked (timeout), or refused (RST).
#
# Measured on this cluster: the VPC CNI policy agent rejects a denied TCP
# connection with RST rather than a silent drop, so `refused` is the NORMAL
# denial on this dataplane, not evidence of a missing server. The script reports
# which of the two it saw rather than collapsing them, because a silent drop and
# an active refusal are different behaviours and a reader should know which one
# the policy is producing.
#
# ## Why a probe pod rather than exec into a service pod
#
# Both service images are distroless: no shell, so no `/dev/tcp`. The probe is a
# bash image because bash is the smallest thing that can open a TCP socket with
# no package install. It is created and deleted by this script, in the source
# namespace, so it inherits that namespace's policies - which is the point.
#
# Usage:
#   ./tools/verify-network-policy.sh
#   SOURCE_NS=aegis-staging ./tools/verify-network-policy.sh
#
# Requires: kubectl against the EKS cluster, and capacity for one extra pod.

set -euo pipefail

readonly SOURCE_NS="${SOURCE_NS:-aegis-dev}"
readonly DATA_NS="${DATA_NS:-aegis-data}"
readonly PROBE="aegis-netprobe"
readonly PROBE_IMAGE="${PROBE_IMAGE:-public.ecr.aws/docker/library/bash:5.2}"
readonly CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-3}"

# Namespace/service pairs that must NOT be reachable from the source namespace.
# Each is a real listener in another environment, so a timeout is a policy drop.
readonly BLOCKED_TARGETS=(
  "aegis-staging:aegis-shipment:50051"
  "aegis-staging:aegis-api:8080"
)

# Reachable on purpose: the data plane every environment is allowed to use.
readonly OPEN_TARGETS=(
  "${DATA_NS}:postgres:5432"
  "${DATA_NS}:nats:4222"
)

failures=0
ok()   { printf '  \033[32mok\033[0m   %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; failures=$((failures + 1)); }
section() { printf '\n%s\n' "$*"; }

cleanup() {
  kubectl -n "${SOURCE_NS}" delete pod "${PROBE}" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

# Prints one of open|refused|blocked. The exit code is the distinction:
# kubectl exec propagates the container command's status.
connect_state() {
  local namespace="$1" host="$2" port="$3" rc=0
  kubectl -n "${namespace}" exec "${PROBE}" -- \
    timeout "${CONNECT_TIMEOUT}" bash -c "exec 3<>/dev/tcp/${host}/${port}" >/dev/null 2>&1 || rc=$?

  case "${rc}" in
    0)   printf 'open' ;;
    124) printf 'blocked' ;;
    *)   printf 'refused' ;;
  esac
}

require_context() {
  local context
  context="$(kubectl config current-context 2>/dev/null || true)"
  case "${context}" in
    *lab-aegis*) ;;
    *)
      printf 'current context is "%s", not the lab-aegis EKS cluster.\n' "${context:-<none>}" >&2
      printf 'This script proves things about that specific cluster; refusing to guess.\n' >&2
      exit 2 ;;
  esac
}

start_probe() {
  kubectl -n "${SOURCE_NS}" delete pod "${PROBE}" --ignore-not-found >/dev/null 2>&1 || true

  # The environment namespaces enforce Pod Security `restricted`. A bare
  # `kubectl run` is rejected there with four violations, and the script used to
  # fail at the first check for a reason that had nothing to do with policy:
  #
  #   violates PodSecurity "restricted:latest": allowPrivilegeEscalation != false,
  #   unrestricted capabilities, runAsNonRoot != true, seccompProfile
  #
  # Exempting the namespace would have been the wrong fix: the probe needs no
  # privilege at all. It opens a TCP socket with bash's /dev/tcp and reads
  # nothing. Declaring that explicitly is both what the standard requires and an
  # accurate description of the container.
  kubectl -n "${SOURCE_NS}" run "${PROBE}" \
    --image="${PROBE_IMAGE}" \
    --restart=Never \
    --labels='app.kubernetes.io/name=aegis-netprobe,app.kubernetes.io/part-of=aegis' \
    --overrides='{
      "spec": {
        "securityContext": {
          "runAsNonRoot": true,
          "runAsUser": 65534,
          "seccompProfile": {"type": "RuntimeDefault"}
        },
        "containers": [{
          "name": "aegis-netprobe",
          "image": "'"${PROBE_IMAGE}"'",
          "command": ["sleep", "900"],
          "securityContext": {
            "allowPrivilegeEscalation": false,
            "capabilities": {"drop": ["ALL"]},
            "runAsNonRoot": true,
            "runAsUser": 65534,
            "seccompProfile": {"type": "RuntimeDefault"}
          }
        }]
      }
    }' >/dev/null

  # A pod that never schedules makes every check below report `blocked` for the
  # wrong reason, so this wait is load-bearing, not politeness.
  if ! kubectl -n "${SOURCE_NS}" wait --for=condition=Ready "pod/${PROBE}" --timeout=120s >/dev/null 2>&1; then
    printf 'probe pod did not become Ready in %s; check pod capacity and the default-deny egress rules\n' "${SOURCE_NS}" >&2
    kubectl -n "${SOURCE_NS}" describe pod "${PROBE}" 2>/dev/null | tail -15 >&2 || true
    exit 1
  fi
}

main() {
  require_context

  section "0. the targets must be listening before a denial means anything"
  for target in "${BLOCKED_TARGETS[@]}"; do
    IFS=: read -r ns svc port <<<"${target}"
    endpoints="$(kubectl -n "${ns}" get endpoints "${svc}" \
      -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null || true)"
    if [ -n "${endpoints}" ]; then
      ok "${ns}/${svc}:${port} has a ready endpoint (${endpoints%% *})"
    else
      fail "${ns}/${svc} has no ready endpoint, so a denial below would prove nothing"
    fi
  done
  # The strongest listener proof available without a shell in the target: the
  # staging API is Ready only if its /readyz gRPC call to shipment:50051
  # succeeded, and the kubelet's probe of the API's own 8080 succeeded.
  ready_api="$(kubectl -n aegis-staging get deploy aegis-api \
    -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
  if [ "${ready_api:-0}" -ge 1 ] 2>/dev/null; then
    ok "aegis-staging/aegis-api has ${ready_api} Ready replica(s): its /readyz call to shipment:50051 is working"
  else
    fail "aegis-staging/aegis-api has no Ready replica, so 50051 is unproven and a denial below would prove nothing"
  fi

  section "1. a probe pod can start in ${SOURCE_NS}"
  start_probe
  ok "probe ${PROBE} is Ready"

  section "2. cross-environment traffic must be DENIED"
  for target in "${BLOCKED_TARGETS[@]}"; do
    IFS=: read -r ns svc port <<<"${target}"
    state="$(connect_state "${SOURCE_NS}" "${svc}.${ns}.svc.cluster.local" "${port}")"
    # Both denial behaviours are accepted; `open` is the only failure. See the
    # header: this dataplane refuses with RST, so insisting on a timeout would
    # report a working policy as broken.
    case "${state}" in
      blocked) ok "${SOURCE_NS} -> ${ns}/${svc}:${port} denied (no reply, dropped)" ;;
      refused) ok "${SOURCE_NS} -> ${ns}/${svc}:${port} denied (RST, refused)" ;;
      *)       fail "${SOURCE_NS} -> ${ns}/${svc}:${port} is ${state}, expected denied" ;;
    esac
  done

  section "3. the data plane must still be OPEN"
  for target in "${OPEN_TARGETS[@]}"; do
    IFS=: read -r ns svc port <<<"${target}"
    state="$(connect_state "${SOURCE_NS}" "${svc}.${ns}.svc.cluster.local" "${port}")"
    if [ "${state}" = "open" ]; then
      ok "${SOURCE_NS} -> ${ns}/${svc}:${port} open"
    else
      fail "${SOURCE_NS} -> ${ns}/${svc}:${port} is ${state}, expected open"
    fi
  done

  section "4. DNS resolution must still work"
  # A name, not an address: a policy that allows :53 to the DNS IP but breaks
  # resolution would pass a raw connect test and fail every real caller.
  if kubectl -n "${SOURCE_NS}" exec "${PROBE}" -- \
       timeout 5 bash -c 'exec 3<>/dev/tcp/postgres.'"${DATA_NS}"'.svc.cluster.local/5432' >/dev/null 2>&1; then
    ok "cluster DNS resolves a service name from ${SOURCE_NS}"
  else
    fail "cluster DNS did not resolve postgres.${DATA_NS}.svc.cluster.local from ${SOURCE_NS}"
  fi

  printf '\n'
  if [ "${failures}" -ne 0 ]; then
    printf '\033[31m%d check(s) failed\033[0m\n' "${failures}"
    exit 1
  fi
  printf '\033[32mall network-policy checks passed\033[0m\n'
}

main "$@"
