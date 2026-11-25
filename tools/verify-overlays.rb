#!/usr/bin/env ruby
# Assert the AEGIS-058 policy rules hold in what the overlays actually render.
#
# Rendering without error proves the YAML parses. It does not prove there is a
# default-deny policy, that a container has limits, or that liveness avoids a
# dependency. Those are the rules that fail silently, so they are asserted here
# rather than reviewed by eye.
#
# Exit 0 = every assertion held. Exit 1 = at least one did not.
# Deliberately uses only what is installed: kubectl (for `kustomize`) and the
# Ruby that ships with macOS for YAML. No new tool is introduced.

require "set"
require "yaml"

def chk(c, m, fail_box) ; unless c ; puts "   FAIL: #{m}" ; fail_box[0] = 1 ; end ; end
box = [0]
root = File.expand_path("..", __dir__)
Dir.chdir(root)

{ "dev"=>"aegis-dev", "staging"=>"aegis-staging", "prod-sim"=>"aegis-prod-sim" }.each do |env, ns|
  raw = IO.popen(["kubectl","kustomize","overlays/#{env}"], err: [:child, :out], &:read)
  abort "render failed for #{env}" unless $?.success?
  objs = YAML.load_stream(raw).compact
  kinds = objs.group_by { |o| o["kind"] }
  puts "-- #{env} (#{objs.size} objects): #{kinds.map { |k,v| "#{k}x#{v.size}" }.join(" ")}"

  chk(kinds["Namespace"]&.size == 1, "expected exactly one Namespace", box)
  (kinds["Namespace"] || []).each do |o|
    chk(o.dig("metadata","name") == ns, "namespace name #{o.dig('metadata','name')} != #{ns}", box)
    chk(o.dig("metadata","labels","pod-security.kubernetes.io/enforce") == "restricted", "PSS enforce not restricted", box)
    chk(o.dig("metadata","labels","pod-security.kubernetes.io/warn") == "restricted", "PSS warn not restricted", box)
    chk(o.dig("metadata","labels","pod-security.kubernetes.io/audit") == "restricted", "PSS audit not restricted", box)
  end
  objs.reject { |o| o["kind"] == "Namespace" }.each do |o|
    chk(o.dig("metadata","namespace") == ns, "#{o['kind']}/#{o['metadata']['name']} namespace=#{o.dig('metadata','namespace')}", box)
  end

  # tenancy
  chk(kinds["ResourceQuota"]&.size == 1, "expected 1 ResourceQuota", box)
  chk(kinds["LimitRange"]&.size == 1, "expected 1 LimitRange", box)
  lr = kinds["LimitRange"]&.first
  if lr
    lim = lr.dig("spec","limits",0)
    chk(!lim["defaultRequest"].nil?, "LimitRange has no defaultRequest (Kubernetes would copy the limit into the request)", box)
    chk(!lim["default"].nil?, "LimitRange has no default", box)
    chk(!lim["max"].nil?, "LimitRange has no max", box)
  end

  # network
  nps = kinds["NetworkPolicy"] || []
  dd = nps.find { |p| p["metadata"]["name"] == "default-deny-all" }
  chk(!dd.nil?, "default-deny-all missing", box)
  if dd
    chk(dd.dig("spec","podSelector") == {}, "default-deny selector not empty", box)
    chk(Set.new(dd.dig("spec","policyTypes")) == Set.new(["Ingress","Egress"]), "default-deny policyTypes", box)
    chk(!dd["spec"].key?("ingress") && !dd["spec"].key?("egress"), "default-deny carries an allow rule", box)
  end
  names = nps.map { |p| p["metadata"]["name"] }.sort
  chk(names == ["allow-api-to-shipment-egress","allow-api-to-shipment-ingress","allow-egress-dns","allow-egress-nats","allow-egress-postgres","allow-egress-telemetry","allow-egress-valkey","default-deny-all"], "unexpected policy set #{names}", box)

  # rbac
  chk(kinds["ClusterRole"].nil?, "ClusterRole present", box)
  chk(kinds["ClusterRoleBinding"].nil?, "ClusterRoleBinding present", box)
  (kinds["RoleBinding"] || []).each do |rb|
    chk(rb.dig("roleRef","kind") == "Role", "#{rb['metadata']['name']} refers to a #{rb.dig('roleRef','kind')}", box)
  end
  (kinds["Role"] || []).each do |r|
    (r["rules"] || []).each do |rule|
      (rule["verbs"] || []).each do |v|
        chk(!["escalate","bind","impersonate"].include?(v), "#{r['metadata']['name']} grants #{v}", box)
      end
    end
  end
  (kinds["ServiceAccount"] || []).each do |sa|
    chk(sa["automountServiceAccountToken"] == false, "SA #{sa['metadata']['name']} automounts a token", box)
  end

  # workload
  (kinds["Deployment"] || []).each do |d|
    tplspec = d.dig("spec","template","spec")
    chk(d.dig("spec","replicas").is_a?(Integer), "#{d['metadata']['name']} has no replicas", box)
    chk(tplspec["automountServiceAccountToken"] == false, "pod automounts a token", box)
    chk(!tplspec["serviceAccountName"].to_s.empty?, "pod has no serviceAccountName", box)
    chk(tplspec.dig("securityContext","runAsNonRoot") == true, "pod not runAsNonRoot", box)
    chk(tplspec.dig("securityContext","seccompProfile","type") == "RuntimeDefault", "pod seccomp not RuntimeDefault", box)
    (tplspec["containers"] || []).each do |c|
      r = c["resources"] || {}
      %w[requests limits].each { |k| chk(r[k].is_a?(Hash), "#{c['name']} missing #{k}", box) }
      %w[cpu memory].each do |f|
        chk(r.dig("requests",f), "#{c['name']} missing request #{f}", box)
        chk(r.dig("limits",f), "#{c['name']} missing limit #{f}", box)
      end
      img = c["image"].to_s
      # Anchor is the local-cluster tag that `k3d image import` produces. An
      # imported image has no digest because nothing pushed it to a registry, and
      # inventing one would be worse than naming the tag honestly. The exception
      # is therefore narrow and explicit: only this exact tag is allowed to lack
      # a digest, every other tag-only reference still fails, and :latest always
      # fails. Remove the exception when the local cluster gains a registry.
      # A second local anchor for the domain service, which is imported the same
      # way. Both are removed together when a registry exists.
      local_anchor = ["aegis-api:handoff", "aegis-shipment:metrics"].include?(img)
      chk(img.include?("@sha256:") || local_anchor,
          "#{c['name']} image is not a digest: #{img}", box)
      chk(!img.include?(":latest"), "#{c['name']} uses :latest", box)
      chk(!img.match?(/\A[^@]+:[\w.-]+\z/) || local_anchor,
          "#{c['name']} image carries a tag and no digest: #{img}", box)
      %w[startupProbe readinessProbe livenessProbe].each { |p| chk(!c[p].nil?, "#{c['name']} missing #{p}", box) }

      # A gRPC-only service has no HTTP paths, so the HTTP-path assertions below
      # cannot apply to it. It must still be probed, and with `grpc:` rather than
      # `httpGet:`, because an httpGet probe against a service with no HTTP
      # listener can never succeed -- which is exactly what happened when the
      # shipment Deployment first used httpGet and crash-looped.
      #
      # The rule is not relaxed: a container must have a probe, and it must be
      # the right KIND. An httpGet service still has to use /readyz and /healthz.
      grpc_probed = c.dig("livenessProbe","grpc") && c.dig("readinessProbe","grpc")
      if grpc_probed
        chk(c.dig("startupProbe","grpc") || c.dig("startupProbe","httpGet"),
            "#{c['name']} startup probe is neither grpc nor httpGet", box)
        chk(c.dig("livenessProbe","grpc","port") == c.dig("readinessProbe","grpc","port"),
            "#{c['name']} liveness and readiness probe different gRPC ports", box)
      else
        chk(c.dig("readinessProbe","httpGet","path") == "/readyz", "#{c['name']} readiness is not /readyz", box)
        chk(c.dig("livenessProbe","httpGet","path") == "/healthz", "#{c['name']} liveness is not the dependency-free /healthz", box)
        chk(c.dig("readinessProbe","httpGet","path") != c.dig("livenessProbe","httpGet","path"), "#{c['name']} readiness and liveness are the same probe", box)
      end
      sc = c["securityContext"] || {}
      chk(sc["allowPrivilegeEscalation"] == false, "#{c['name']} allowPrivilegeEscalation", box)
      chk(sc["readOnlyRootFilesystem"] == true, "#{c['name']} root filesystem is writable", box)
      chk(sc.dig("capabilities","drop") == ["ALL"], "#{c['name']} does not drop ALL capabilities", box)
      chk(sc["privileged"] != true, "#{c['name']} privileged", box)
    end
  end

  # exposure and billable objects
  (kinds["Service"] || []).each { |s| chk(s.dig("spec","type") == "ClusterIP", "service type #{s.dig('spec','type')}", box) }
  caveat = %w[Ingress PersistentVolumeClaim HorizontalPodAutoscaler]
  caveat.each { |k| chk(kinds[k].nil?, "#{k} present (out of scope or one-writer violation)", box) }
end

# one writer for replicas: base must not contain the field
base_raw = IO.popen(["kubectl","kustomize","base"], err: [:child, :out], &:read)
base_objs = YAML.load_stream(base_raw).compact
base_objs.select { |o| o["kind"] == "Deployment" }.each do |d|
  chk(d.dig("spec","replicas").nil?, "base/ sets spec.replicas; the overlay must be the only writer", box)
end
puts(box[0] == 1 ? "RESULT: FAIL" : "RESULT: PASS")
exit(box[0] == 1 ? 1 : 0)
