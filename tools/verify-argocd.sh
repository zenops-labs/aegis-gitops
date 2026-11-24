#!/usr/bin/env sh
# Assert that the GitOps manifests in this repository mean what they claim.
#
# Two halves:
#   1. The Argo CD install values render to a bounded, digest-pinned, unexposed
#      set of components (ADR-0005 decision 1).
#   2. The ApplicationSet template renders to a valid Application for each
#      overlay, with auto-sync on for dev and staging and off for prod-sim.
#      The Go-template conditional is the one place a YAML parser cannot help,
#      so it is rendered for real rather than eyeballed.
#
# Rendering without error proves the values fit a schema. It does not prove dex
# is off, that every container is bounded, that an image digest is recorded, or
# that prod-sim is manual. Those fail silently, so they are asserted here.
#
# Needs: helm, kubectl, ruby (ships with macOS), go (for the template render).
# Exit 0 = every assertion held. Exit 1 = at least one did not, or a tool was
# missing — a check that could not run is a failure, not a pass.

set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

CHART_VERSION=10.19.0
REPO=argo
REPO_URL=https://argoproj.github.io/argo-helm

for tool in helm ruby kubectl go; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "RESULT: FAIL — required tool '$tool' not found"
    exit 1
  fi
done

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# --- Part 1: the install values ------------------------------------------
export HELM_REPOSITORY_CONFIG="$WORK/repositories.yaml"
export HELM_REPOSITORY_CACHE="$WORK/cache"
mkdir -p "$HELM_REPOSITORY_CACHE"

echo "-- adding chart repo $REPO_URL"
helm repo add "$REPO" "$REPO_URL" >/dev/null
helm repo update "$REPO" >/dev/null

OUT="$WORK/rendered.yaml"
echo "-- rendering argo-cd $CHART_VERSION"
helm template argocd "$REPO/argo-cd" \
  --version "$CHART_VERSION" \
  --namespace argocd \
  --values argocd/bootstrap/values.yaml >"$OUT"

CHECK_EXIT=0
ruby - "$OUT" "argocd/bootstrap/image-pins.yaml" <<'RUBY' || CHECK_EXIT=$?
require "yaml"

rendered_path, pins_path = ARGV
objs = YAML.load_stream(File.read(rendered_path)).compact
pins = YAML.load_file(pins_path).dig("spec", "images")

failures = []
chk = ->(cond, msg) { failures << msg unless cond }

workloads = objs.select { |o| %w[Deployment StatefulSet Job].include?(o["kind"]) }
pod_spec = ->(o) { o.dig("spec", "template", "spec") || {} }
all_containers = workloads.flat_map { |o| pod_spec.(o)["containers"] || [] }

puts "-- #{objs.size} objects, #{workloads.size} workloads, #{all_containers.size} containers"

# 1. Component set. ADR-0005 decision 1 plus the ApplicationSet controller,
#    and the chart's one-shot redis-secret-init hook Job.
expected = %w[
  argocd-application-controller
  argocd-applicationset-controller
  argocd-redis
  argocd-redis-secret-init
  argocd-repo-server
  argocd-server
]
found = workloads.map { |o| o.dig("metadata", "name") }.sort
chk.(found == expected, "workload set is #{found.inspect}, expected #{expected.inspect}")

# 2. The two components ADR-0005 disables must be absent, not merely scaled.
objs.each do |o|
  name = o.dig("metadata", "name").to_s
  chk.(!name.include?("dex"), "#{o['kind']}/#{name} is a dex object; ADR-0005 disables dex")
  chk.(!name.include?("notifications"), "#{o['kind']}/#{name} is a notifications object; ADR-0005 disables it")
end

# 3. Requests and limits on every container. The chart renders no resources
#    block at all when the value is empty, so an unbounded container is a
#    missing key here, not a zero value.
all_containers.each do |c|
  r = c["resources"] || {}
  %w[requests limits].each do |k|
    chk.(r[k].is_a?(Hash), "container #{c['name']} has no #{k}")
  end
  %w[cpu memory].each do |f|
    chk.(!r.dig("requests", f).nil?, "container #{c['name']} has no request for #{f}")
    chk.(!r.dig("limits", f).nil?, "container #{c['name']} has no limit for #{f}")
  end
  req = r.dig("requests", "memory").to_s
  lim = r.dig("limits", "memory").to_s
  if req.end_with?("Mi") && lim.end_with?("Mi")
    chk.(lim.sub("Mi", "").to_f >= req.sub("Mi", "").to_f,
         "container #{c['name']} memory limit #{lim} is below request #{req}")
  end
end

# 4. Budget. Five pods plus a short-lived Job on a 7.9 GiB guest shared with
#    Cilium and the observability stack. These numbers are the ADR-0005
#    mitigation made checkable; raising them is a reviewed change, not a typo.
budget_req = 700 * 1024 * 1024
budget_lim = 1300 * 1024 * 1024
sum = lambda do |kind|
  workloads.map do |o|
    reps = o["kind"] == "Job" ? 1 : (o.dig("spec", "replicas") || 1)
    (pod_spec.(o)["containers"] || []).sum { |c| c.dig("resources", kind, "memory").to_s.sub("Mi", "").to_f } * reps * 1024 * 1024
  end.sum
end
req_total = sum.("requests")
lim_total = sum.("limits")
puts "-- memory requests #{(req_total / 1024 / 1024).round}Mi, limits #{(lim_total / 1024 / 1024).round}Mi"
chk.(req_total <= budget_req, "memory requests #{(req_total / 1024 / 1024).round}Mi exceed the 700Mi budget")
chk.(lim_total <= budget_lim, "memory limits #{(lim_total / 1024 / 1024).round}Mi exceed the 1300Mi budget")

# 5. Digest identity. Every rendered image must be in the pin table.
pin_map = pins.to_h { |p| [p["reference"], p["digest"]] }
all_containers.map { |c| c["image"] }.uniq.sort.each do |img|
  tag = img.split("@").first
  if img.include?("@sha256:")
    next
  end
  chk.(pin_map.key?(tag), "image #{img} is not in argocd/bootstrap/image-pins.yaml")
  digest = pin_map[tag]
  chk.(digest.to_s.start_with?("sha256:") && digest.to_s.length == 71,
       "pin for #{tag} is not a sha256 digest: #{digest.inspect}")
end

# 6. Exposure. No Ingress, no Gateway, no LoadBalancer, no PVC.
objs.each do |o|
  chk.(!%w[Ingress HTTPRoute GRPCRoute Gateway].include?(o["kind"]),
       "#{o['kind']}/#{o.dig('metadata', 'name')} is an exposure object; ADR-0006 is unaccepted")
  if o["kind"] == "Service"
    # The chart omits `spec.type` for the Redis and repo-server Services, and
    # Kubernetes defaults an absent type to ClusterIP. Absent is therefore
    # correct; the assertion rejects an explicit non-ClusterIP, which is the
    # thing that would create a billable object.
    stype = o.dig("spec", "type") || "ClusterIP"
    chk.(stype == "ClusterIP",
         "Service/#{o.dig('metadata', 'name')} is #{stype}; ClusterIP only")
  end
  chk.(o["kind"] != "PersistentVolumeClaim", "PersistentVolumeClaim present; it is billable on EKS")
end

# 7. Metrics. argocd_app_info is the metric ADR-0005 decision 4 requires, so
#    the application controller's metrics Service must exist and be scrapeable.
#    It is named `argocd-application-controller-metrics`, not `argocd-metrics`
#    (that is the name upstream's metrics doc uses for the same endpoint, and
#    the difference is exactly the kind of thing this check exists to catch).
controller_metrics = "argocd-application-controller-metrics"
metrics_svcs = objs.select { |o| o["kind"] == "Service" && o.dig("metadata", "name").to_s.end_with?("-metrics") }
chk.(metrics_svcs.any? { |s| s.dig("metadata", "name") == controller_metrics },
     "Service/#{controller_metrics} is missing; argocd_app_info would not be scraped")
chk.(metrics_svcs.size == 4,
     "expected 4 metrics Services (controller, server, repo-server, applicationset), found #{metrics_svcs.size}")
metrics_svcs.each do |s|
  stype = s.dig("spec", "type") || "ClusterIP"
  chk.(stype == "ClusterIP", "Service/#{s.dig('metadata', 'name')} is #{stype}; ClusterIP only")
end

if failures.empty?
  puts "RESULT: PASS (install values)"
  exit 0
end
failures.each { |f| puts "   FAIL: #{f}" }
puts "RESULT: FAIL (install values)"
exit 1
RUBY
CHECK_EXIT=$?

# --- Part 2: the ApplicationSet template ---------------------------------
#
# Argo CD's git directory generator supplies `.path.path` and `.path.basename`
# per directory. That is simulated here with Go's own text/template, the same
# engine Argo CD uses when `goTemplate: true`. The result is parsed and
# asserted, so a broken template or a wrong branch is a test failure here rather
# than something discovered during a sync.
echo "-- rendering the ApplicationSet template per overlay"

mkdir -p "$WORK/gen"
cat >"$WORK/gen/main.go" <<'GO'
package main

import (
	"os"
	"text/template"
)

func main() {
	// usage: gen <template> <basename> <out>
	raw, err := os.ReadFile(os.Args[1])
	if err != nil {
		panic(err)
	}
	t, err := template.New("applicationset").Parse(string(raw))
	if err != nil {
		panic(err)
	}
	f, err := os.Create(os.Args[3])
	if err != nil {
		panic(err)
	}
	defer f.Close()
	data := map[string]any{
		"path": map[string]string{
			"path":     "overlays/" + os.Args[2],
			"basename": os.Args[2],
		},
	}
	if err := t.Execute(f, data); err != nil {
		panic(err)
	}
}
GO
(cd "$WORK/gen" && go mod init applicationsetgen >/dev/null 2>&1 && go build -o gen .)

for env in dev staging prod-sim; do
  "$WORK/gen/gen" argocd/applications/applicationset.yaml "$env" "$WORK/gen/app-$env.yaml"
done

ruby - "$WORK/gen" <<'RUBY' || CHECK_EXIT=1
require "yaml"

dir = ARGV[0]
failures = []
chk = ->(cond, msg) { failures << msg unless cond }

%w[dev staging prod-sim].each do |env|
  path = File.join(dir, "app-#{env}.yaml")
  begin
    objs = YAML.load_stream(File.read(path)).compact
  rescue Psych::SyntaxError => e
    failures << "#{env}: rendered ApplicationSet is not valid YAML: #{e.message}"
    next
  end
  chk.(objs.size == 1, "#{env}: expected 1 object, got #{objs.size}")
  as = objs.first
  chk.(as && as["kind"] == "ApplicationSet", "#{env}: kind is #{as && as['kind']}")
  next unless as

  tpl = as.dig("spec", "template") || {}
  chk.(tpl.dig("metadata", "name") == env, "#{env}: Application name is #{tpl.dig('metadata', 'name').inspect}")
  chk.(tpl.dig("spec", "project") == "aegis", "#{env}: project is #{tpl.dig('spec', 'project').inspect}")
  chk.(tpl.dig("spec", "source", "path") == "overlays/#{env}",
       "#{env}: source path is #{tpl.dig('spec', 'source', 'path').inspect}")
  chk.(tpl.dig("spec", "destination", "namespace") == "aegis-#{env}",
       "#{env}: destination namespace is #{tpl.dig('spec', 'destination', 'namespace').inspect}")

  automated = tpl.dig("spec", "syncPolicy", "automated")
  if env == "prod-sim"
    chk.(automated.nil?, "prod-sim has automated sync; promotion there must be deliberate")
  else
    chk.(automated.is_a?(Hash), "#{env} has no automated sync")
    chk.(automated && automated["prune"] == true, "#{env}: automated.prune is not true")
    chk.(automated && automated["selfHeal"] == true, "#{env}: automated.selfHeal is not true")
  end

  opts = tpl.dig("spec", "syncPolicy", "syncOptions") || []
  chk.(opts.include?("ServerSideApply=true"), "#{env}: ServerSideApply is not set")
  chk.(opts.include?("FailOnSharedResource=true"), "#{env}: FailOnSharedResource is not set")
end

if failures.empty?
  puts "RESULT: PASS (ApplicationSet template)"
  exit 0
end
failures.each { |f| puts "   FAIL: #{f}" }
puts "RESULT: FAIL (ApplicationSet template)"
exit 1
RUBY

# --- Part 3: structural validation of the raw manifests ------------------
#
# YAML parses does not mean the cluster would accept it, and this check does not
# claim otherwise. `kubectl create --dry-run=client -f x.yaml` contacts the API
# server for discovery even with `--validate=false`, so it fails with
# "connection refused" on a machine with no cluster — measured here, not
# assumed. It is therefore absent, and a green result from this script means the
# files parse and the rules above hold, nothing more.
#
# The manifests are parsed here anyway because a multi-document file with a
# stray `---` or an unquoted colon is the mistake this catches cheaply.
echo "-- structural validation"
# The ApplicationSet file is a Go template and cannot be parsed as YAML; it is
# covered by the rendered-output check in part 2, which is the stronger test.
for manifest in \
  argocd/applications/project.yaml \
  argocd/applications/platform.yaml \
  argocd/applications/monitoring/rules/argocd-sync.rules.yaml \
  argocd/root-app.yaml \
  argocd/networkpolicy.yaml; do
  ruby -ryaml -e 'docs = YAML.load_stream(File.read(ARGV[0])).compact; abort("#{ARGV[0]}: no documents") if docs.empty?; puts "   #{ARGV[0]}: #{docs.size} document(s) parse"' "$manifest"
done

exit "$CHECK_EXIT"
