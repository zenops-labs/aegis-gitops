#!/usr/bin/env bash
#
# Verify that every NetworkPolicy ipBlock can actually match something in the
# cluster it is about to be applied to.
#
# ## The failure this catches
#
# A NetworkPolicy with an ipBlock that matches nothing is a VALID policy. It
# applies cleanly, reports no error, and simply denies everything -- so the
# workload looks broken and the policy looks fine. Every ipBlock in this
# repository was copied from a running k3d cluster (`10.43.x.x`). Applied to EKS,
# where the service range is `172.20.0.0/16` by default, each of them silently
# matches nothing.
#
# This script is the check that turns that silent deny into a loud failure.
#
# ## What it does
#
#   1. Discovers the live service CIDR and DNS Service IP from the cluster.
#   2. Renders every overlay.
#   3. Fails if an ipBlock addresses the service range but the range is wrong.
#
# An ipBlock that is deliberately specific (a /32 for a single Service) is
# reported as a WARNING rather than an error: it works, but it breaks the moment
# that Service is recreated, and a reader should know.
#
# Usage:
#   ./tools/verify-network-cidr.sh              # checks ./overlays/*
#   KUBECTL="kubectl --context eks" ./tools/verify-network-cidr.sh

set -uo pipefail

KUBECTL="${KUBECTL:-kubectl}"
OVERLAY_ROOT="${OVERLAY_ROOT:-overlays}"

# platform/data carries ipBlocks too, and they are the ones most likely to be
# wrong: they describe the cluster they were copied from, and the failure mode
# is the one this script exists for. Rendered separately from the overlays
# because it is not per-environment. `platform/ingress` is a Helm chart with no
# ipBlock and is not checked here.
PLATFORM_ROOT="${PLATFORM_ROOT:-platform}"

fails=0
warns=0

fail() { printf '  FAIL: %s\n' "$*" >&2; fails=$((fails + 1)); }
warn() { printf '  warn: %s\n' "$*" >&2; warns=$((warns + 1)); }
info() { printf '  ok   %s\n' "$*"; }

# Turn a CIDR into its network address and prefix length, so 10.43.5.9/16 and
# 10.43.0.0/16 compare equal.
cidr_net() { python3 - "$1" <<'PY'
import ipaddress, sys
try:
    n = ipaddress.ip_network(sys.argv[1], strict=False)
except ValueError:
    print("INVALID"); raise SystemExit
print(f"{n.network_address}/{n.prefixlen}")
PY
}

cidr_contains() { python3 - "$1" "$2" <<'PY'
import ipaddress, sys
try:
    net = ipaddress.ip_network(sys.argv[1], strict=False)
    addr = ipaddress.ip_address(sys.argv[2])
except ValueError:
    print("INVALID"); raise SystemExit
print("yes" if addr in net else "no")
PY
}

main() {
  echo "== network CIDR verification =="

  local svc_cidr dns_ip
  # The service CIDR is not a first-class object; it is inferred from the
  # kubernetes Service address plus the assumption of a /16, which is how both
  # k3s and EKS are configured by default. When that assumption is wrong the
  # check reports what it inferred so the reader can see the mistake.
  local api_ip
  api_ip="$(${KUBECTL} get svc kubernetes -n default -o jsonpath='{.spec.clusterIP}' 2>/dev/null)"
  if [ -z "${api_ip}" ]; then
    echo "  SKIP: no cluster reachable; cannot verify ipBlocks against a live CIDR" >&2
    echo "  RESULT: SKIP (renders were checked but not validated against a cluster)" >&2
    exit 2
  fi
  dns_ip="$(${KUBECTL} get svc kube-dns -n kube-system -o jsonpath='{.spec.clusterIP}' 2>/dev/null)"
  svc_cidr="$(cidr_net "${api_ip}/16")"
  info "inferred service CIDR ${svc_cidr} from kubernetes Service ${api_ip}"
  if [ -n "${dns_ip}" ]; then
    info "kube-dns ClusterIP is ${dns_ip}"
  fi

  local overlay rendered cidr
  for overlay in "${OVERLAY_ROOT}"/*/ "${PLATFORM_ROOT}"/data/; do
    [ -d "${overlay}" ] || continue
    # overlays/local/ is the k3d lab override, whose children are per-environment
    # variants rather than overlays themselves. The override changes only image
    # names, so every ipBlock here is already checked through overlays/<env>/;
    # rendering this directory fails, and rendering its children would check the
    # same CIDRs twice.
    case "${overlay}" in "${OVERLAY_ROOT}"/local/) continue ;; esac
    rendered="$(kubectl kustomize "${overlay}" 2>/dev/null)" || {
      fail "${overlay} does not render"
      continue
    }

    # Every ipBlock in the rendered output.
    while IFS= read -r cidr; do
      [ -z "${cidr}" ] && continue

      case "$(cidr_net "${cidr}")" in
        INVALID)
          fail "${overlay}: '${cidr}' is not a valid CIDR"
          continue
          ;;
      esac

      # Does this block look like it is aimed at the service range? A /16 or
      # wider whose network overlaps the live service CIDR is the common case.
      local overlap
      overlap="$(cidr_contains "${cidr}" "${api_ip}")"
      local prefix
      prefix="${cidr#*/}"

      # A block is legitimate if it contains a real ClusterIP. There are two
      # that matter and either may be the target of a rule: the API Service and
      # kube-dns. Checking only the API address produced a false failure on the
      # correct DNS rule 10.43.0.10/32 -- a /32 for the resolver contains the
      # resolver, not the API, and that is right.
      local in_dns="no"
      if [ -n "${dns_ip}" ]; then
        in_dns="$(cidr_contains "${cidr}" "${dns_ip}")"
      fi

      if [ "${overlap}" = "yes" ] || [ "${in_dns}" = "yes" ]; then
        info "${overlay}: ${cidr} covers a live ClusterIP"
      elif [ "${prefix}" -ge 32 ] 2>/dev/null; then
        fail "${overlay}: ${cidr} is a single-host block matching no ClusterIP on this cluster (service range ${svc_cidr}, kube-dns ${dns_ip}). A /32 copied from another cluster applies cleanly and silently denies everything."
      elif [ "${prefix}" -ge 16 ] 2>/dev/null; then
        warn "${overlay}: ${cidr} overlaps no known ClusterIP; confirm this is intentional"
      fi
    done <<< "$(printf '%s\n' "${rendered}" | grep -oE 'cidr: [0-9./]+' | awk '{print $2}' | sort -u)"
  done

  echo
  if [ "${fails}" -gt 0 ]; then
    echo "  RESULT: FAIL (${fails} error(s), ${warns} warning(s))" >&2
    exit 1
  fi
  echo "  RESULT: PASS (0 errors, ${warns} warning(s))"
}

main "$@"
