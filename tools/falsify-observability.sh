#!/usr/bin/env bash
# Prove that tools/verify-observability.sh actually fails.
#
# A check that has never been seen to fail is a check nobody should trust: it may
# be asserting nothing, matching nothing, or exiting 0 unconditionally. This
# script breaks each rule deliberately, runs the verifier, and asserts it returns
# 1. Every mutation is made to a copy in a temporary directory, so a successful
# falsification run never leaves the working tree modified.
#
# Exit 0 = every rule failed when violated (the verifier is load-bearing).
# Exit 1 = at least one rule did not fail when broken (the verifier has a gap).
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

runbook_dir="${AEGIS_RUNBOOK_DIR:-}"
if [ -z "$runbook_dir" ]; then
  for c in "$root/../aegis-project/docs/sre/runbooks" \
           "$root/../../aegis-project/docs/sre/runbooks" \
           "$root/../../../aegis-project/docs/sre/runbooks" \
           "$root/../../../../aegis-project/docs/sre/runbooks"; do
    [ -d "$c" ] && { runbook_dir="$(cd "$c" && pwd)"; break; }
  done
fi
if [ -z "$runbook_dir" ] || [ ! -d "$runbook_dir" ]; then
  printf 'CANNOT RUN: runbook directory not found; set AEGIS_RUNBOOK_DIR.\n' >&2
  exit 2
fi

# One clean copy of the tree the verifier reads, restored before each case.
pristine="$work/pristine"
mkdir -p "$pristine/platform"
cp -R "$root/platform/observability" "$pristine/platform/observability"
cp -R "$root/tools" "$pristine/tools"

failures=0
total=0

# usage: case_ "<description>" "<file, relative to the copy>" "<perl -0777 s/// or sed script applied>"
verify_case() {
  local desc="$1" file="$2" old="$3" new="$4"
  total=$((total + 1))
  rm -rf "$work/tree"
  cp -R "$pristine" "$work/tree"

  local target="$work/tree/$file"
  if [ ! -f "$target" ]; then
    printf '  SKIP: %s (no such file %s)\n' "$desc" "$file"
    failures=$((failures + 1))
    return
  fi
  # Plain string replacement, done in Ruby so multi-line and regex-special
  # characters in the old/new text are not interpreted.
  OLD="$old" NEW="$new" ruby -e '
    path = ARGV[0]
    body = File.read(path)
    old = ENV.fetch("OLD")
    unless body.include?(old)
      warn "  MUTATION DID NOT APPLY to #{path}"
      exit 3
    end
    File.write(path, body.sub(old, ENV.fetch("NEW")))
  ' "$target"
  if [ $? -ne 0 ]; then
    printf '  FAIL: %s (mutation could not be applied, so nothing was proven)\n' "$desc"
    failures=$((failures + 1))
    return
  fi

  local out status
  out="$(cd "$work/tree" && AEGIS_RUNBOOK_DIR="$runbook_dir" ./tools/verify-observability.sh 2>&1)"
  status=$?
  if [ "$status" -eq 1 ]; then
    # Name the assertion that caught it, so the evidence is specific.
    local caught
    caught="$(printf '%s\n' "$out" | grep '  FAIL:' | head -1 | sed 's/^ *FAIL: //' | cut -c1-100)"
    printf '  PASS: %s -> exit 1\n         caught by: %s\n' "$desc" "${caught:-<no FAIL line>}"
  else
    printf '  FAIL: %s -> exit %s (expected 1)\n' "$desc" "$status"
    failures=$((failures + 1))
  fi
}

printf '== baseline ==\n'
if ! (cd "$pristine" && AEGIS_RUNBOOK_DIR="$runbook_dir" ./tools/verify-observability.sh >/dev/null 2>&1); then
  printf 'CANNOT RUN: the unmodified tree does not pass, so falsification would be meaningless.\n' >&2
  exit 2
fi
printf '  unmodified tree passes (exit 0)\n\n'

printf '== 1. resource requests and limits removed ==\n'
verify_case "drop the memory limit on prometheus" \
  "platform/observability/prometheus/prometheus.yaml" \
  '          resources:
            requests:
              cpu: 100m
              memory: 256Mi
            limits:
              cpu: 500m
              memory: 512Mi' \
  '          resources:
            requests:
              cpu: 100m
              memory: 256Mi'

printf '\n== 2. mutable image tag ==\n'
verify_case "replace loki's digest with :latest" \
  "platform/observability/loki/loki.yaml" \
  'image: docker.io/grafana/loki@sha256:9d1c70d0ba3baf7e656262a802c329817c0b019fac48c2d9cde7aec93c5dd29e' \
  'image: docker.io/grafana/loki:latest'

printf '\n== 3. alert rule without a runbook_url ==\n'
verify_case "delete the runbook_url from PodCrashLooping" \
  "platform/observability/prometheus/rules/alerts.yaml" \
  '          runbook_url: aegis-project/docs/sre/runbooks/pod-crash-looping.md
' \
  ''

verify_case "point a runbook_url at a file that does not exist" \
  "platform/observability/prometheus/rules/alerts.yaml" \
  'runbook_url: aegis-project/docs/sre/runbooks/pod-crash-looping.md' \
  'runbook_url: aegis-project/docs/sre/runbooks/does-not-exist.md'

printf '\n== 4. an alert on a raw resource threshold ==\n'
verify_case "add a CPU-percentage alert" \
  "platform/observability/prometheus/rules/alerts.yaml" \
  '  - name: aegis-delivery' \
  '  - name: aegis-invented
    rules:
      - alert: HighCpuUsage
        expr: sum(rate(container_cpu_usage_seconds_total[5m])) > 0.8
        for: 5m
        labels:
          severity: warning
        annotations:
          summary: "cpu high"
          runbook_url: aegis-project/docs/sre/runbooks/pod-crash-looping.md

  - name: aegis-delivery'

printf '\n== 5. retention not explicit or not numeric ==\n'
verify_case "drop Prometheus --storage.tsdb.retention.time" \
  "platform/observability/prometheus/prometheus.yaml" \
  '            - --storage.tsdb.retention.time=6h
' \
  ''

verify_case "make Loki retention non-numeric" \
  "platform/observability/loki/config/loki.yaml" \
  '  retention_period: 24h' \
  '  retention_period: forever'

verify_case "make Tempo retention non-numeric" \
  "platform/observability/tempo/config/tempo.yaml" \
  '    block_retention: 24h' \
  '    block_retention: always'

printf '\n== 6. dashboard referenced but not committed as a file ==\n'
verify_case "remove a dashboard from the generated ConfigMap" \
  "platform/observability/grafana/kustomization.yaml" \
  '      - dashboards/request-latency.json
' \
  ''

verify_case "point the home dashboard at a file that is not provisioned" \
  "platform/observability/grafana/grafana.yaml" \
  'value: /var/lib/grafana/dashboards/service-overview.json' \
  'value: /var/lib/grafana/dashboards/never-committed.json'

printf '\n== 6b. a config file the container reads is missing from its ConfigMap ==\n'
verify_case "make Loki read a file name its ConfigMap does not provide" \
  "platform/observability/loki/loki.yaml" \
  '- -config.file=/etc/loki/loki.yaml' \
  '- -config.file=/etc/loki/wrong-name.yaml'

printf '\n== 7. exposure and unclassed volumes ==\n'
verify_case "change Grafana's Service to LoadBalancer" \
  "platform/observability/grafana/grafana.yaml" \
  '  type: ClusterIP' \
  '  type: LoadBalancer'

verify_case "add an Ingress" \
  "platform/observability/grafana/grafana.yaml" \
  '---
apiVersion: v1
kind: Service
metadata:
  name: grafana' \
  '---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: grafana
spec:
  rules:
    - host: grafana.local
---
apiVersion: v1
kind: Service
metadata:
  name: grafana'

verify_case "remove the emptyDir sizeLimit from Tempo" \
  "platform/observability/tempo/tempo.yaml" \
  '          emptyDir:
            sizeLimit: 2Gi' \
  '          emptyDir: {}'

printf '\n== 8. the collector contract ==\n'
verify_case "rename the collector Service away from otel-collector" \
  "platform/observability/collector/otel-collector.yaml" \
  'apiVersion: v1
kind: Service
metadata:
  name: otel-collector' \
  'apiVersion: v1
kind: Service
metadata:
  name: otel'

printf '\n== 8b. a sub-kustomization that loses its namespace ==\n'
verify_case "drop namespace: from the networkpolicy kustomization" \
  "platform/observability/networkpolicy/kustomization.yaml" \
  'namespace: aegis-platform
' \
  ''

printf '\n== 9. Pod Security Standards ==\n'
verify_case "drop seccompProfile from Prometheus" \
  "platform/observability/prometheus/prometheus.yaml" \
  '        fsGroup: 65534
        seccompProfile:
          type: RuntimeDefault' \
  '        fsGroup: 65534'

printf '\n== result ==\n'
if [ "$failures" -eq 0 ]; then
  printf '  %s/%s mutations produced exit 1\n  RESULT: PASS\n' "$total" "$total"
  exit 0
fi
printf '  %s/%s cases did not behave as intended\n  RESULT: FAIL\n' "$failures" "$total"
exit 1
