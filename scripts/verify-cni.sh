#!/usr/bin/env bash
# Prove that Cilium is the only CNI and the only policy enforcer (AEGIS-061).
#
# Every check here is a negative: it fails if a second component is present.
# That direction matters, because the failure this guards against is silent.
# Flannel and Cilium can both be installed and the cluster still works, while a
# policy demonstration then proves nothing about which component refused a
# packet.
set -euo pipefail

readonly NAMESPACE="kube-system"
readonly SERVER_NODE="k3d-aegis-server-0"
failures=0

ok()   { printf '  \033[32mok\033[0m   %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; failures=$((failures + 1)); }
section() { printf '\n%s\n' "$*"; }

on_node() { docker exec "${SERVER_NODE}" sh -c "$1" 2>/dev/null || true; }

section "1. k3s is running with flannel and its policy controller disabled"
# The running process, not a config file: a file can be correct while the
# process was started before it was changed.
entrypoint_args="$(on_node 'cat /proc/1/cmdline | tr "\000" " "')"
case "${entrypoint_args}" in
  *--flannel-backend=none*) ok "--flannel-backend=none" ;;
  *) fail "flannel is not disabled in the running k3s command" ;;
esac
case "${entrypoint_args}" in
  *--disable-network-policy*) ok "--disable-network-policy" ;;
  *) fail "k3s's own network-policy controller is not disabled" ;;
esac
case "${entrypoint_args}" in
  *--disable=traefik*) ok "traefik disabled (D-103)" ;;
  *) fail "traefik is not disabled" ;;
esac
case "${entrypoint_args}" in
  *--disable=servicelb*) ok "servicelb disabled (D-103)" ;;
  *) fail "servicelb is not disabled" ;;
esac

section "2. the CNI configuration on the node names Cilium only"
# /etc/cni/net.d is what the kubelet reads. A leftover 10-flannel.conflist
# beside Cilium's file would be a second CNI by definition.
cni_files="$(on_node 'ls -1 /etc/cni/net.d' | grep -v '^$' || true)"
if [ -z "${cni_files}" ]; then
  fail "could not read /etc/cni/net.d from the node"
else
  others="$(printf '%s\n' "${cni_files}" | grep -v 'cilium' || true)"
  if [ -z "${others}" ]; then
    ok "only Cilium CNI config present: $(printf '%s' "${cni_files}" | tr '\n' ' ')"
  else
    fail "non-Cilium CNI configuration present: ${others}"
  fi
fi

section "3. no flannel, traefik or serviceLB workload exists"
workloads="$(kubectl -n "${NAMESPACE}" get ds,deploy -o name 2>/dev/null || true)"
for unwanted in flannel traefik svclb; do
  if printf '%s\n' "${workloads}" | grep -q "${unwanted}"; then
    fail "a ${unwanted} workload exists"
  else
    ok "no ${unwanted} workload"
  fi
done

section "4. no Ingress or Gateway: ADR-0006 is unaccepted"
ingress_count="$(kubectl get ingress -A --no-headers 2>/dev/null | wc -l | tr -d ' ')"
if kubectl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
  gateway_count="$(kubectl get gateway -A --no-headers 2>/dev/null | wc -l | tr -d ' ')"
else
  gateway_count=0
fi
if [ "${ingress_count}" = "0" ] && [ "${gateway_count}" = "0" ]; then
  ok "no Ingress and no Gateway objects"
else
  fail "found ${ingress_count} Ingress and ${gateway_count} Gateway objects"
fi

section "5. Cilium reports kube-proxy replacement and no CNI chaining"
status="$(kubectl -n "${NAMESPACE}" exec ds/cilium -- cilium-dbg status 2>/dev/null || true)"
if printf '%s' "${status}" | grep -qE 'KubeProxyReplacement:[[:space:]]+True'; then
  ok "kube-proxy replacement is True"
else
  fail "Cilium does not report kube-proxy replacement active"
fi
if printf '%s' "${status}" | grep -qE 'CNI Chaining:[[:space:]]+none'; then
  ok "CNI chaining is none"
else
  fail "Cilium reports CNI chaining, so another plugin is stacked"
fi

printf '\n'
if [ "${failures}" -ne 0 ]; then
  printf '\033[31m%d check(s) failed\033[0m\n' "${failures}"
  exit 1
fi
printf '\033[32mall checks passed\033[0m\n'
