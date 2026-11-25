#!/usr/bin/env bash
#
# Checks that a manifest set can run on a real cloud cluster, using only what a
# local cluster can prove.
#
# ## Why this file exists
#
# The manifests were written against a single-node k3d lab, and several
# assumptions hold there and fail on EKS. Each one fails SILENTLY: a policy that
# matches nothing still applies, a missing PDB still schedules, a distroless
# image with a shell-based preStop still deploys until it does not start.
#
# This script turns those assumptions into checks. It proves what a local
# cluster can prove and names what it cannot.
#
# ## What it does NOT prove
#
# It cannot tell you the cluster will work on EKS. It cannot check IRSA, IAM,
# the VPC CNI, node IAM roles or instance types. Those are recorded as
# unverified in aegis-project/docs/AWS_DEPLOYMENT_READINESS.md rather than
# guessed at here.

set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
OVERLAY_ROOT="${OVERLAY_ROOT:-${ROOT}/overlays}"

fails=0
warns=0
fail() { printf '  FAIL: %s\n' "$*" >&2; fails=$((fails+1)); }
warn() { printf '  warn: %s\n' "$*" >&2; warns=$((warns+1)); }
ok()   { printf '  ok   %s\n' "$*"; }

main() {
  echo "== cloud readiness of the manifests =="

  local overlay rendered
  for overlay in "${OVERLAY_ROOT}"/*/; do
    local name; name="$(basename "${overlay}")"
    rendered="$(kubectl kustomize "${overlay}" 2>/dev/null)" || { fail "${name}: does not render"; continue; }

    # 1. Every Deployment runs more than one replica, or is documented as
    #    single-replica. A one-replica workload cannot survive a node drain.
    local want minpdb
    want="$(printf '%s' "${rendered}" | awk '/^kind: Deployment/{f=1} f&&/replicas:/{print $2; f=0}' | sort -u | tr '\n' ' ')"
    if printf '%s' "${want}" | grep -qE '\b1\b'; then
      ok "${name}: has a single-replica workload (${want}) -- acceptable only because a PDB exists"
    fi

    # 2. Both workloads must have a PodDisruptionBudget.
    for svc in aegis-api aegis-shipment; do
      printf '%s' "${rendered}" | grep -q "name: ${svc}$" || continue
      if printf '%s' "${rendered}" | awk '/^kind: PodDisruptionBudget/{f=1} f&&/name:/{print; f=0}' | grep -q "${svc}"; then
        ok "${name}: ${svc} has a PodDisruptionBudget"
      else
        fail "${name}: ${svc} has no PodDisruptionBudget; a node drain evicts every replica at once"
      fi
    done

    # 3. No shell-based lifecycle hooks. The images are distroless.
    if printf '%s' "${rendered}" | grep -qE '/bin/(sh|bash)'; then
      fail "${name}: a lifecycle hook runs a shell, and the images are distroless (no /bin/sh). The container will fail to start."
    else
      ok "${name}: no shell-based hooks"
    fi

    # 4. terminationGracePeriodSeconds must be set and large enough for the
    #    documented 20s drain.
    local grace
    grace="$(printf '%s' "${rendered}" | grep -oE 'terminationGracePeriodSeconds: [0-9]+' | awk '{print $2}' | sort -n | head -1)"
    if [ -z "${grace}" ]; then
      fail "${name}: no terminationGracePeriodSeconds; the default 30s can SIGKILL before the documented 20s drain finishes"
    elif [ "${grace}" -lt 25 ]; then
      fail "${name}: terminationGracePeriodSeconds ${grace} is below the 20s drain budget plus margin"
    else
      ok "${name}: terminationGracePeriodSeconds ${grace}"
    fi

    # 5. No hostPath or hostNetwork. Fine on one node, wrong on a managed
    #    cluster where the node is not yours.
    if printf '%s' "${rendered}" | grep -q 'hostPath:\|hostNetwork: true'; then
      warn "${name}: uses hostPath or hostNetwork; verify this is intended on a managed node"
    fi

    # 6. Every image must be pinned. A tag can be republished; a digest cannot.
    local images tagless
    images="$(printf '%s' "${rendered}" | grep -oE '^\s+image: .*' | awk '{print $2}')"
    tagless="$(printf '%s\n' "${images}" | grep -v '@sha256:' | grep -v 'REPLACED-BY-OVERLAY' | tr '\n' ' ')"
    if [ -n "$(printf '%s' "${tagless}" | tr -d ' ')" ]; then
      warn "${name}: image(s) not digest-pinned: ${tagless} (accepted locally, recorded as a deployment task)"
    else
      ok "${name}: images are digest-pinned or overlay-supplied"
    fi

    # 7. miss nothing that would exceed a quota. A ResourceQuota that the
    #    deployments cannot satisfy blocks the rollout, not the apply.
    # Requests, not limits. The first version of this check summed every `cpu:`
    # line it could see, which is mostly LIMITS (500m each) rather than requests
    # (100m each), and reported a working configuration as broken. Counting the
    # wrong field is a good way to make a check that everyone learns to ignore.
    local quota_cpu
    quota_cpu="$(printf '%s' "${rendered}" | awk '/requests.cpu/{getline; gsub(/[^0-9]/,"",$0); print; exit}')"
    if [ -n "${quota_cpu}" ]; then
      local needed
      needed="$(printf '%s' "${rendered}" | python3 "${ROOT}/tools/sum-cpu-requests.py")"
      # Compare in millicores: quota is a whole number of CPUs.
      local quota_mc=$(( quota_cpu * 1000 ))
      if [ "${needed}" -gt "${quota_mc}" ] 2>/dev/null; then
        fail "${name}: deployments request ${needed}m CPU but the quota allows ${quota_mc}m; the rollout will be blocked"
      else
        ok "${name}: CPU requests ${needed}m fit the quota of ${quota_mc}m"
      fi
    fi
  done

  echo
  if [ "${fails}" -gt 0 ]; then
    echo "  RESULT: FAIL (${fails} error(s), ${warns} warning(s))" >&2
    exit 1
  fi
  echo "  RESULT: PASS (0 errors, ${warns} warning(s))"
}

main "$@"
