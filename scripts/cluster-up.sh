#!/usr/bin/env bash
# Local k3d cluster for Project Aegis (AEGIS-061, ADR-0009).
#
# This is the Layer 1 cluster from D-101: k3s in Docker, no cloud resource, no
# cost. Cilium is the only CNI and the only policy enforcer, so the two
# controllers that would otherwise compete with it are disabled at creation
# time rather than deleted afterwards.
#
# Idempotent: running it twice neither fails nor destroys a running cluster, so
# any script that needs the cluster may simply call it.
set -euo pipefail

# k3s image pinned by tag AND digest. A tag alone is reproducible only while
# nobody re-pushes it; the digest is not. Resolved 2026-11-25 with
# `docker buildx imagetools inspect rancher/k3s:v1.35.5-k3s1`. The index digest
# is given to k3d so the container runtime selects the arm64 manifest itself.
readonly K3S_IMAGE="rancher/k3s:v1.35.5-k3s1@sha256:2074403abe1bded11ef3dde09d457e13be8e0b64c218b1c4f8269b4565cfbc65"

readonly CLUSTER_NAME="${CLUSTER_NAME:-aegis}"
readonly K3D_NETWORK="${K3D_NETWORK:-aegis}"

# The registry is created by this script and attached to the cluster, because a
# registry that exists only after cluster creation cannot be wired into k3s:
# k3d writes the insecure-registry entry into the node's registries.yaml at
# create time, and there is no supported way to add it afterwards. Without it
# k3s insists on HTTPS and every pull fails with "server gave HTTP response to
# HTTPS client".
#
# The port is bound to 127.0.0.1 deliberately. `k3d registry create` with a bare
# port publishes on 0.0.0.0, which this project forbids, and it does so silently.
readonly REGISTRY_NAME="${REGISTRY_NAME:-aegis-registry}"
readonly REGISTRY_PORT="${REGISTRY_PORT:-5111}"
readonly CILIUM_NAMESPACE="kube-system"
readonly CILIUM_HELM_REPO="https://helm.cilium.io/"

# Cilium chart pinned to an exact version. Never `--version latest`, never a
# range: a floating chart version makes a measurement of this cluster
# meaningless the moment it is repeated.
readonly CILIUM_CHART_VERSION="${CILIUM_CHART_VERSION:-1.20.5}"

# API server on loopback only. Binding 0.0.0.0 would expose it to the local
# network, which no lab requirement asks for.
readonly API_PORT="${API_PORT:-127.0.0.1:6550}"

# Traefik and ServiceLB are disabled deliberately (D-103): ingress is an unmade
# decision (ADR-0006), and a k3s LoadBalancer means svclb pods and a resource
# that would be billable in a cloud.
#
# metrics-server is deliberately NOT disabled. It is the only thing that makes
# `kubectl top` work, and measured memory is the number the rest of this phase
# depends on. Its footprint is bounded in infra/local/metrics-server.
#
# The disables are passed as individual --k3s-arg flags in create_cluster. There
# is deliberately no single string constant for them: a constant nothing reads is
# a second description of the flags that can drift from the ones actually passed.

# `readonly NAME=value` masks a failed command substitution (shellcheck SC2155).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly SCRIPT_DIR REPO_ROOT

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

require_tools() {
  local tool
  for tool in docker k3d kubectl helm; do
    command -v "${tool}" >/dev/null 2>&1 || die "${tool} is not installed"
  done
  docker info >/dev/null 2>&1 || die "the Docker daemon is not reachable; start colima first"
}

cluster_exists() {
  k3d cluster list --no-headers 2>/dev/null | awk 'NR>0 && $1 ~ /^[a-zA-Z]/ {print $1}' | grep -qx "${CLUSTER_NAME}"
}

create_cluster() {
  log "creating k3d cluster ${CLUSTER_NAME} with k3s ${K3S_IMAGE}"
  # --k3s-arg is passed once per argument. `--flannel-backend=none` removes the
  # default CNI, and `--disable-network-policy` removes k3s's own policy
  # controller; either left in place would make Cilium a second enforcer and
  # make a blocked packet ambiguous about which component blocked it.
  #
  # k3d waits for the API server but not for a CNI, which is expected here: the
  # node will stay NotReady until Cilium is installed. That is the correct
  # intermediate state and it is why the readiness wait below follows the
  # Cilium install rather than preceding it.
  k3d cluster create "${CLUSTER_NAME}" \
    --image "${K3S_IMAGE}" \
    --network "${K3D_NETWORK}" \
    --api-port "${API_PORT}" \
    --servers 1 \
    --agents 0 \
    --registry-use "${REGISTRY_NAME}" \
    --k3s-arg "--flannel-backend=none@server:*" \
    --k3s-arg "--disable-network-policy@server:*" \
    --k3s-arg "--disable=traefik@server:*" \
    --k3s-arg "--disable=servicelb@server:*" \
    --k3s-arg "--disable=local-storage@server:*" \
    --wait
}

kube_api_address() {
  # With no kube-proxy there is nothing to programme the `kubernetes` ClusterIP
  # for the Cilium agent, so the agent needs the API server's real address.
  #
  # Both of the obvious sources are wrong from inside the node:
  #   - the kubeconfig server is `https://127.0.0.1:6550`, which is the host's
  #     loopback forwarded into the node by k3d, not an address the node holds;
  #   - 127.0.0.1 works only because k3s serves kube-apiserver on the node's own
  #     loopback, which is an accident of the single-node layout and not a
  #     property anything guarantees.
  # The node's InternalIP is the address Cilium's own status reports and the
  # one a second server or an agent node would also reach, so it is what is
  # used here.
  kubectl get node -l 'node-role.kubernetes.io/control-plane' \
    -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}'
}

install_cilium() {
  local host
  host="$(kube_api_address)"
  [ -n "${host}" ] || die "could not determine the node InternalIP for the API server"

  log "installing Cilium chart ${CILIUM_CHART_VERSION} (API server ${host}:6443)"
  helm repo add cilium "${CILIUM_HELM_REPO}" >/dev/null 2>&1 || true
  # No `helm repo update` here. It would let the index drift between two runs of
  # this script; the chart version is explicit and `--version` fetches that
  # version from the index regardless of how fresh it is.

  # The values file bounds every component. k8sServiceHost is supplied here, not
  # committed, because it is a property of this cluster's network.
  helm upgrade --install cilium cilium/cilium \
    --namespace "${CILIUM_NAMESPACE}" \
    --version "${CILIUM_CHART_VERSION}" \
    --set kubeProxyReplacement=true \
    --set k8sServiceHost="${host}" \
    --set k8sServicePort=6443 \
    -f "${REPO_ROOT}/infra/local/cilium/values.yaml" \
    --wait \
    --timeout 10m
}

wait_ready() {
  log "waiting for the node to become Ready"
  # 5 minutes is generous: the node cannot become Ready until the CNI it is
  # missing is installed, and `helm --wait` above has already ensured the agents
  # are up. A longer wait here masks a real failure rather than reporting it.
  kubectl wait --for=condition=Ready node --all --timeout=300s >/dev/null \
    || die "the node did not become Ready; check the cilium agent logs"
  kubectl -n "${CILIUM_NAMESPACE}" rollout status ds/cilium --timeout=300s >/dev/null
  kubectl -n "${CILIUM_NAMESPACE}" rollout status deploy/coredns --timeout=300s >/dev/null
  log "cluster ready"
}

registry_exists() {
  k3d registry list --no-headers 2>/dev/null | awk '{print $1}' | grep -qx "${REGISTRY_NAME}"
}

create_registry() {
  if registry_exists; then
    log "registry ${REGISTRY_NAME} already exists; leaving it alone"
  else
    log "creating registry ${REGISTRY_NAME} on 127.0.0.1:${REGISTRY_PORT}"
    k3d registry create "${REGISTRY_NAME}" --port "127.0.0.1:${REGISTRY_PORT}"
  fi
}

main() {
  require_tools

  # The registry must exist before the cluster, or k3s gets no
  # registries.yaml entry and every pull fails on the HTTPS/HTTP mismatch.
  create_registry

  if cluster_exists; then
    log "cluster ${CLUSTER_NAME} already exists; leaving it alone"
  else
    create_cluster
  fi

  install_cilium
  wait_ready

  printf '\n'
  kubectl get nodes -o wide
  printf '\n'
  kubectl -n "${CILIUM_NAMESPACE}" get pods \
    -l 'k8s-app in (cilium,cilium-operator,hubble-relay,hubble-ui)' -o wide
}

main "$@"
