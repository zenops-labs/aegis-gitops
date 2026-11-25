#!/usr/bin/env bash
# Assert the AEGIS-063 / ADR-0010 rules in the observability manifests.
#
# Rendering without error proves the YAML parses. It does not prove that a
# deployment has limits, that an alert names a runbook that exists, or that
# retention is a number rather than a wish. Those are the rules that fail
# silently, so they are asserted here mechanically rather than reviewed by eye.
#
# Exit 0 = every assertion held.
# Exit 1 = at least one did not.
# Exit 2 = the check could not run (missing tool, failed render). A check that
#          could not run is never reported as a pass.
#
# Uses only what base/verification already relies on: kubectl (for `kustomize`),
# jq, and the Ruby that ships with macOS for YAML. No new tool is introduced.
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
manifest_dir="${root}/platform/observability"
# The runbooks live in the control repository (aegis-project). Overridable with
# AEGIS_RUNBOOK_DIR so CI can point at exactly the tree it checked out.
#
# There is no single reliable relative path: a plain `git clone` puts the two
# repositories side by side, while a Delta worktree nests each one under a
# different generated directory. So the candidates are tried in order and the
# first that exists wins; if none does, the check fails loudly rather than
# silently passing every rule.
if [ -n "${AEGIS_RUNBOOK_DIR:-}" ]; then
  runbook_dir="$AEGIS_RUNBOOK_DIR"
else
  runbook_dir=""
  # `..` climbs out of the aegis-gitops worktree; two levels up reaches the
  # shared worktree parent that holds the aegis-project worktree of the same
  # thread. Both layouts are tried, in the order they are most likely.
  for candidate in \
    "${root}/../aegis-project/docs/sre/runbooks" \
    "${root}/../../aegis-project/docs/sre/runbooks" \
    "${root}/../../../aegis-project/docs/sre/runbooks" \
    "${root}/../../../../aegis-project/docs/sre/runbooks"; do
    if [ -d "$candidate" ]; then
      runbook_dir="$(cd "$candidate" && pwd)"
      break
    fi
  done
  if [ -z "$runbook_dir" ]; then
    printf 'CANNOT RUN: cannot locate aegis-project/docs/sre/runbooks.\n' >&2
    printf 'Set AEGIS_RUNBOOK_DIR to the runbook directory of the aegis-project checkout.\n' >&2
    exit 2
  fi
fi

fail=0
pass=0

fail_msg() { printf '  FAIL: %s\n' "$*" >&2; fail=1; }
ok_msg()   { pass=$((pass + 1)); }

for tool in kubectl jq ruby; do
  command -v "$tool" >/dev/null 2>&1 || {
    printf 'CANNOT RUN: %s is not installed\n' "$tool" >&2
    exit 2
  }
  done

rendered="$(mktemp)"
cleanup() { rm -f "$rendered"; }
trap cleanup EXIT

if ! kubectl kustomize "$manifest_dir" >"$rendered" 2>&1; then
  printf 'CANNOT RUN: kustomize failed to render %s\n' "$manifest_dir" >&2
  cat "$rendered" >&2
  exit 2
fi

printf '== render ==\n'
printf '  %s rendered (%s documents)\n' "$manifest_dir" \
  "$(grep -c '^kind:' "$rendered" || true)"

# A single Ruby pass over the rendered stream, because every assertion needs the
# whole object graph (a ConfigMap referenced by a Deployment, an alert's runbook
# compared against a directory) and reloading the YAML per check would be seven
# parses of the same bytes.
read -r -d '' checker <<'RUBY'
require "yaml"
require "date"

rendered      = ARGV[0]
runbook_dir   = ARGV[1]
repo_root     = ARGV[2]

$fails = []
$passes = 0

# Psych's safe_load keyword signature differs across Ruby versions; this adapter
# keeps the checks readable and works on the macOS system Ruby (2.6) and newer.
def safe_yaml(text)
  YAML.safe_load(text, permitted_classes: [Date, Time], aliases: true)
rescue ArgumentError
  YAML.safe_load(text, [Date, Time], [], true)
end

def fail!(m) ; $fails << m ; end
def ok! ; $passes += 1 ; end

$docs = YAML.load_stream(File.read(rendered)).compact
def docs
  $docs
end

def k(kind)
  $docs.select { |d| d["kind"] == kind }
end

def name(d)
  d.dig("metadata", "name")
end

# Every container in every pod-bearing workload, with the path that names it.
def workloads
  $docs.select { |d| %w[Deployment StatefulSet DaemonSet Job CronJob].include?(d["kind"]) }
end

containers = []
workloads.each do |w|
  tpl = w.dig("spec", "template", "spec") || {}
  (tpl["containers"] || []).each { |c| containers << [w, c, "containers"] }
  (tpl["initContainers"] || []).each { |c| containers << [w, c, "initContainers"] }
end

puts "\n== 1. resource requests and limits =="
if containers.empty?
  fail!("no containers found in the rendered output; the check would pass vacuously")
end
containers.each do |w, c, kind|
  id = "#{w["kind"]}/#{name(w)} #{kind}/#{c["name"]}"
  r = c["resources"] || {}
  %w[requests limits].each do |field|
    unless r[field].is_a?(Hash) && !r[field].empty?
      fail!("#{id}: missing resources.#{field}")
      next
    end
    %w[cpu memory].each do |res|
      if r[field][res].nil?
        fail!("#{id}: missing resources.#{field}.#{res}")
      else
        ok!
      end
    end
  end
end
puts "  #{containers.size} containers checked"

puts "\n== 2. no mutable image tag =="
# A digest is unambiguous. A version tag is acceptable only when it carries an
# explicit major.minor.patch; `latest`, a bare major, or a floating alias is not,
# because it silently changes what runs and defeats rollback by digest.
containers.each do |w, c, _|
  img = c["image"].to_s
  id = "#{w["kind"]}/#{name(w)} #{c["name"]}"
  if img.empty?
    fail!("#{id}: no image")
    next
  end
  if img.include?("@sha256:")
    ok!
  elsif img.match?(/:[0-9]+\.[0-9]+\.[0-9]+$/)
    # Pinned version, allowed by the rule but weaker than a digest.
    ok!
  else
    fail!("#{id}: image is not digest-pinned or version-pinned: #{img}")
  end
  if img.match?(/:latest(@|$)/) || img.match?(/:[0-9]+(\.[0-9]+)?$/)
    fail!("#{id}: image uses a mutable or floating tag: #{img}")
  end
end
puts "  #{containers.size} images checked"

puts "\n== 3. every alert rule carries a runbook_url =="
# Prometheus rules live inside generated ConfigMaps as `rules/alerts.yaml`, so
# the check has to parse the embedded YAML rather than the outer document.
# configMapGenerator stores the source file under its basename, so the key is
# `alerts.yaml`, not the `rules/alerts.yaml` path used in the kustomization.
rule_docs = k("ConfigMap").select { |c| name(c).start_with?("prometheus-rules") }
if rule_docs.empty?
  fail!("no prometheus-rules ConfigMap; alerts were not rendered")
end

all_rules = []
rule_docs.each do |cm|
  body = (cm["data"] || {})["alerts.yaml"]
  if body.nil?
    fail!("prometheus-rules ConfigMap has no alerts.yaml key: #{(cm['data'] || {}).keys.inspect}")
    next
  end
  parsed = safe_yaml(body)
  (parsed["groups"] || []).each do |g|
    (g["rules"] || []).each { |r| all_rules << r if r.key?("alert") }
  end
end
puts "  #{all_rules.size} alert rules found"
if all_rules.empty?
  fail!("zero alert rules; an alert-free stack would pass this check vacuously")
end

alert_names = []
all_rules.each do |r|
  aname = r["alert"]
  alert_names << aname
  url = r.dig("annotations", "runbook_url")
  if url.nil? || url.to_s.strip.empty?
    fail!("#{aname}: no runbook_url annotation")
    next
  end
  ok!
  # The runbook must exist as a file. A URL pointing at nothing is the same
  # interruption with no next step, only harder to discover during an incident.
  # The annotation is repository-root-relative
  # (`aegis-project/docs/sre/runbooks/x.md`); only its last component matters
  # once the runbook directory is known, and accepting the full path too means a
  # typo in a directory name is caught rather than ignored.
  expected_suffix = File.join("docs", "sre", "runbooks", File.basename(url))
  if !url.end_with?(expected_suffix)
    fail!("#{aname}: runbook_url must end with #{expected_suffix}, got #{url}")
  elsif !File.file?(File.join(runbook_dir, File.basename(url)))
    fail!("#{aname}: runbook_url points at a file that does not exist: #{url}")
  else
    ok!
  end
end

puts "\n== 4. no alert fires on a raw CPU or memory threshold =="
# The rule is about what is alerted *on*, not about which metric name appears.
# A ratio whose denominator is a quota limit is a saturation symptom and is
# allowed; a bare `cpu > 0.8` is a cause and is not.
resource_metric = /\((?:\s*)container_(?:cpu|memory)_[a-z_]*|node_(?:cpu|memory)_[a-z_]*/
all_rules.each do |r|
  aname = r["alert"]
  expr = r["expr"].to_s
  if expr.match?(/container_(?:cpu|memory)_usage|node_(?:cpu|memory)_/)
    # Allowed only if the expression compares against a declared limit/quota
    # rather than a bare percentage.
    unless expr.match?(/kube_pod_container_resource_limits|kube_resourcequota/) 
      fail!("#{aname}: alert expression uses a raw CPU/memory threshold")
      next
    end
  end
  if expr.match?(/\b(?:cpu|memory)\s*(?:>|>=)\s*[0-9.]+\s*(?:%|percent)?\s*$/)
    fail!("#{aname}: alert expression compares CPU/memory to a bare number")
    next
  end
  ok!
end

puts "\n== 5. retention is explicit and numeric =="
# Prometheus: the --storage.tsdb.retention.time argument.
def find_deployment(prefix)
  workloads.find { |w| name(w).start_with?(prefix) }
end


def container_of(w)
  w&.dig("spec", "template", "spec", "containers")&.first
end

prom = find_deployment("prometheus")
if prom.nil?
  fail!("no Prometheus deployment")
else
  args = (container_of(prom)["args"] || []).join(" ")
  if (m = args.match(/--storage\.tsdb\.retention\.time=(\S+)/))
    v = m[1]
    if v.match?(/\A[0-9]+[smhdwy]\z/)
      ok!
      puts "  prometheus retention.time = #{v}"
    else
      fail!("prometheus retention.time is not a numeric duration: #{v}")
    end
  else
    fail!("prometheus has no --storage.tsdb.retention.time; default retention is 15d")
  end
  if (m = args.match(/--storage\.tsdb\.retention\.size=(\S+)/))
    ok!
    puts "  prometheus retention.size = #{m[1]}"
  else
    fail!("prometheus has no --storage.tsdb.retention.size cap")
  end
end

# Loki and Tempo state retention in their config file, embedded in a ConfigMap.
def embedded_config(cm_name_prefix)
  cm = k("ConfigMap").find { |c| name(c).start_with?(cm_name_prefix) }
  return nil if cm.nil?
  (cm["data"] || {}).values.first
end

loki_cfg = embedded_config("loki-config")
if loki_cfg.nil?
  fail!("no loki config ConfigMap")
else
  cfg = safe_yaml(loki_cfg)
  rp = cfg.dig("limits_config", "retention_period")
  if rp.to_s.match?(/\A[0-9]+[smhdwy]\z/)
    ok!
    puts "  loki retention_period = #{rp}"
  else
    fail!("loki retention_period is not a numeric duration: #{rp.inspect}")
  end
  # Retention without the compactor is a comment, not a behaviour.
  unless cfg.dig("compactor", "retention_enabled") == true
    fail!("loki retention_period is set but compactor.retention_enabled is not true: nothing would ever be deleted")
  else
    ok!
  end
end

tempo_cfg = embedded_config("tempo-config")
if tempo_cfg.nil?
  fail!("no tempo config ConfigMap")
else
  cfg = safe_yaml(tempo_cfg)
  br = cfg.dig("compactor", "compaction", "block_retention") || cfg.dig("compactor", "block_retention")
  # An Integer would be 0 (keep forever) or seconds; only the duration-string form
  # is accepted here because it states its unit.
  if br.is_a?(String) && br.match?(/\A[0-9]+[smhdwy]\z/)
    ok!
    puts "  tempo block_retention = #{br}"
  else
    fail!("tempo block_retention is not a numeric duration: #{br.inspect} (default 0 means keep forever)")
  end
end

puts "\n== 6. dashboards exist as files =="
# The JSON files on disk are the source of truth for "exists in Git"; the
# ConfigMap proves they reach Grafana. A file on disk that is absent from the
# ConfigMap is a dashboard nobody can see, and a ConfigMap entry with no file is a
# dashboard that cannot be restored. Both directions are checked.
dashboard_dir = File.join(repo_root, "platform", "observability", "grafana", "dashboards")
# The rendered ConfigMap is the proof the files are wired in; the files on disk
# are the proof they exist in Git. Both matter, so both are checked.
dash_cm = k("ConfigMap").find { |c| name(c).start_with?("grafana-dashboards") }
if dash_cm.nil?
  fail!("no grafana-dashboards ConfigMap was rendered; dashboards are not provisioned from files")
else
  files = (dash_cm["data"] || {}).keys.select { |fname| fname.end_with?(".json") }
  if files.empty?
    fail!("grafana-dashboards ConfigMap carries no .json entries")
  end
  on_disk = Dir.glob(File.join(dashboard_dir, "*.json")).map { |fp| File.basename(fp) }.sort
  if on_disk.empty?
    fail!("no dashboard JSON files on disk in #{dashboard_dir}")
  end
  (on_disk - files).each do |missing|
    fail!("dashboard #{missing} is committed but not in the generated ConfigMap, so Grafana never loads it")
  end
  (files - on_disk).each do |extra|
    fail!("dashboard #{extra} is in the ConfigMap but has no file in dashboards/, so it cannot be reviewed or restored")
  end

  files.each do |fname|
    body = dash_cm["data"][fname]
    begin
      require "json"
      parsed = JSON.parse(body)
      if parsed["uid"].to_s.empty? || parsed["title"].to_s.empty?
        fail!("dashboard #{fname}: missing uid or title")
      else
        ok!
        puts "  #{fname}: #{parsed["title"]} (#{parsed["panels"]&.size || 0} panels)"
      end
    rescue JSON::ParserError => e
      fail!("dashboard #{fname}: not valid JSON: #{e.message}")
    end
  end
end

# A dashboard the provider points at that is not in Git is a broken home page.
graf =
  docs.select { |d| d["kind"] == "Deployment" && name(d) == "grafana" }.first
if graf
  home = (graf.dig("spec", "template", "spec", "containers", 0, "env") || [])
    .find { |e| e["name"] == "GF_DASHBOARDS_DEFAULT_HOME_DASHBOARD_PATH" }
  if home.nil?
    fail!("grafana sets no home dashboard path")
  else
    wanted = File.basename(home["value"])
    keys = dash_cm ? (dash_cm["data"] || {}).keys : []
    unless keys.any? { |kk| File.basename(kk) == wanted }
      fail!("grafana home dashboard #{wanted} is not among the provisioned files")
    else
      ok!
    end
  end
end

puts "\n== 6b. every config file a container reads exists in its ConfigMap =="
# Found on a live cluster: the generated ConfigMap key is the source file's
# basename, and the container was passed a different name. Loki crash-looped with
# "does not exist, set config.file", which reads like a missing volume rather than
# a naming mismatch. This asserts the two agree for every mounted ConfigMap.
workloads.each do |w|
  tpl = w.dig("spec", "template", "spec") || {}
  vols = (tpl["volumes"] || {}).map { |v| [v["name"], v.dig("configMap", "name")] }.to_h
  (tpl["containers"] || []).each do |c|
    mounts = (c["volumeMounts"] || {}).map { |m| [m["mountPath"], m["name"]] }.to_h
    # Paths the container is told to read, from its args.
    (c["args"] || []).each do |arg|
      next unless (m = arg.match(%r{[/=](/[^=]*?/([a-zA-Z0-9_.-]+\.[a-z]+))\z}))
      path = m[1]
      dir = File.dirname(path)
      cm_name = vols[mounts[dir]]
      next if cm_name.nil?
      cm = k("ConfigMap").find { |x| x["metadata"]["name"] == cm_name }
      next if cm.nil?
      unless (cm["data"] || {}).key?(File.basename(path))
        fail!("#{w["kind"]}/#{name(w)} #{c["name"]}: reads #{path} but #{cm_name} provides #{(cm["data"] || {}).keys.inspect}")
      else
        ok!
      end
    end
  end
end

puts "\n== 7. no LoadBalancer, Ingress, Gateway, or unclassed PVC =="
k("Service").each do |s|
  t = s.dig("spec", "type") || "ClusterIP"
  if t == "LoadBalancer" || t == "NodePort"
    fail!("Service/#{name(s)} is #{t}; ADR-0006 is unaccepted, so exposure is port-forward only")
  else
    ok!
  end
end

%w[Ingress HTTPRoute GRPCRoute Gateway TCPRoute UDPRoute].each do |kind|
  found = docs.select { |d| d["kind"] == kind }
  found.each { |d| fail!("#{kind}/#{name(d)} present; no Ingress or Gateway until ADR-0006 is accepted") }
  ok!
end

k("PersistentVolumeClaim").each do |p|
  sc = p.dig("spec", "storageClassName")
  if sc.nil? || sc.to_s.empty?
    fail!("PersistentVolumeClaim/#{name(p)} has no explicit storageClassName, so it would bind to whatever the cluster default is")
  else
    ok!
  end
end

# The emptyDir caps are the volume cap ADR-0010 requires. An emptyDir with no
# sizeLimit is an unbounded volume on the node's disk.
workloads.each do |w|
  (w.dig("spec", "template", "spec", "volumes") || []).each do |v|
    next unless v.key?("emptyDir")
    if v.dig("emptyDir", "sizeLimit").nil?
      fail!("#{w["kind"]}/#{name(w)} volume/#{v["name"]}: emptyDir has no sizeLimit (unbounded volume cap)")
    else
      ok!
    end
  end
end

puts "\n== 8a. every namespace-scoped object carries a namespace =="
# Found the hard way on a live cluster: applying a sub-kustomization that omitted
# `namespace:` sent seven NetworkPolicies into `default`. The apply reported
# success, `kubectl get` in the target namespace reported nothing, and the only
# visible symptom was a policy that silently did not exist where it was needed.
cluster_scoped = %w[Namespace ClusterRole ClusterRoleBinding CustomResourceDefinition
                    PersistentVolume StorageClass]
docs.each do |d|
  next if cluster_scoped.include?(d["kind"])
  ns = d.dig("metadata", "namespace")
  if ns.to_s.empty?
    fail!("#{d["kind"]}/#{name(d)} has no namespace, so applying it would land in `default`")
  elsif ns != "aegis-platform"
    fail!("#{d["kind"]}/#{name(d)} is in namespace #{ns}, expected aegis-platform")
  else
    ok!
  end
end

# A sub-kustomization that relies on its parent for `namespace:` still applies
# successfully on its own -- into `default`. The whole-stack render above cannot
# see that, so each directory is also rendered by itself.
%w[networkpolicy prometheus loki tempo grafana alertmanager collector].each do |sub|
  dir = File.join(repo_root, "platform", "observability", sub)
  raw = `kubectl kustomize #{dir} 2>/dev/null`
  if !$?.success?
    fail!("#{sub}: kustomize failed to render standalone")
    next
  end
  wrong = YAML.load_stream(raw).compact
    .reject { |d| cluster_scoped.include?(d["kind"]) }
    .reject { |d| d.dig("metadata", "namespace") == "aegis-platform" }
  if wrong.any?
    fail!("#{sub} renders standalone without namespace: #{wrong.map { |d| "#{d['kind']}/#{name(d)}" }.join(', ')}")
  else
    ok!
  end
end

# base/network/20-allow-telemetry.yaml allows egress to pods labelled
# `app.kubernetes.io/name: otel-collector` in aegis-platform, on 4317/4318, at
# service name `otel-collector`. That file lives in the environment overlays, so
# it is checked there, not here. Here we check the receiving half exists.
svc = k("Service").find { |s| name(s) == "otel-collector" }
if svc.nil?
  fail!("no Service named otel-collector; the environment network policies select that name exactly")
else
  ports = (svc.dig("spec", "ports") || []).map { |p| p["port"] }
  if ports.sort == [4317, 4318]
    ok!
    puts "  otel-collector exposes #{ports.join(", ")}"
  else
    fail!("otel-collector ports are #{ports.inspect}; the network policy allows exactly 4317 and 4318")
  end
  sel = svc.dig("spec", "selector") || {}
  if sel["app.kubernetes.io/name"] == "otel-collector"
    ok!
  else
    fail!("otel-collector Service selector is #{sel.inspect}; the ingress NetworkPolicy selects app.kubernetes.io/name=otel-collector")
  end
end

puts "\n== 9. Pod Security Standards restricted =="
# Validated structurally here; the cluster's admission controller is the real
# proof and is not available without a cluster. Stated so nobody reads this as
# an admission test.
workloads.each do |w|
  tpl = w.dig("spec", "template", "spec") || {}
  ps = tpl["securityContext"] || {}
  id = "#{w["kind"]}/#{name(w)}"
  if ps["runAsNonRoot"] != true
    fail!("#{id}: pod securityContext.runAsNonRoot is not true (restricted requires it)")
  end
  if ps.dig("seccompProfile", "type") != "RuntimeDefault"
    fail!("#{id}: seccompProfile.type is not RuntimeDefault (restricted requires it)")
  end
  (tpl["containers"] || []).each do |c|
    cs = c["securityContext"] || {}
    cid = "#{id} #{c["name"]}"
    fail!("#{cid}: privileged") if cs["privileged"] == true
    fail!("#{cid}: allowPrivilegeEscalation is not false") unless cs["allowPrivilegeEscalation"] == false
    unless (cs.dig("capabilities", "drop") || []).map(&:upcase).include?("ALL")
      fail!("#{cid}: capabilities does not drop ALL")
    end
  end
  ok!
end

puts "\n== result =="
if $fails.empty?
  puts "  #{$passes} assertions passed"
  puts "RESULT: PASS"
  exit 0
else
  $fails.each { |f| warn "  FAIL: #{f}" }
  puts "  #{$fails.size} violations, #{$passes} assertions passed"
  puts "RESULT: FAIL"
  exit 1
end
RUBY

ruby -e "$checker" "$rendered" "$runbook_dir" "$root"
exit $?
