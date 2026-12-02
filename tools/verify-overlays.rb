#!/usr/bin/env ruby
# Assert the AEGIS-058 policy rules hold in what the overlays actually render.
#
# Rendering without error proves the YAML parses. It does not prove there is a
# default-deny policy, that a container has limits, or that liveness avoids a
# dependency. Those are the rules that fail silently, so they are asserted here
# rather than reviewed by eye.
#
# Two families of overlay are rendered, and they are deliberately not checked
# the same way:
#
#   overlays/<env>/        what an environment ACTUALLY runs. Must be an image
#                          reference at a digest, pointing at that environment's
#                          ECR repository. This is what reaches EKS.
#   overlays/local/<env>/  the k3d lab. The environment overlay plus ONE
#                          override, replacing the image name with the tag
#                          `k3d image import` produced. Asserted to be exactly
#                          that: the only difference permitted from its parent
#                          is the two container images.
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

# Images as rendered, by container name. Used to compare an environment overlay
# with its local variant.
def images_by_container(docs)
  docs.select { |o| o["kind"] == "Deployment" }.each_with_object({}) do |d, acc|
    (d.dig("spec","template","spec","containers") || []).each do |c|
      acc["#{d.dig('metadata','name')}/#{c['name']}"] = c["image"]
    end
  end
end

# The tag each local variant is expected to produce. An imported image carries
# whatever tag the person building it chose, which is why this cannot be derived
# and is written down once, here, next to the check that enforces it. When the
# lab gains a registry both this table and overlays/local/ are deleted together.
LOCAL_TAGS = {
  "dev"      => { "aegis-api/api" => "aegis-api:tpfinal",
                  "aegis-shipment/shipment" => "aegis-shipment:metrics" },
  "staging"  => { "aegis-api/api" => "aegis-api:tpfinal",
                  "aegis-shipment/shipment" => "aegis-shipment:metrics" },
  "prod-sim" => { "aegis-api/api" => "aegis-api:tpfinal",
                  "aegis-shipment/shipment" => "aegis-shipment:metrics" },
}

# The registry host is a deploy-time substitution, never a literal: the ECR
# registry ID is a sensitive output in aegis-infrastructure. The repository path
# after it IS knowable (modules/ecr names each repository `${var.env}/${name}`)
# and is asserted against, so a typo in the path cannot ship.
ECR_HOST_PLACEHOLDER = "${AWS_ACCOUNT_ID}.dkr.ecr.ap-southeast-2.amazonaws.com"
ECR_PATH = { "dev" => "dev", "staging" => "staging", "prod-sim" => "prod-sim" }

def is_digest_ref(img)
  img.include?("@sha256:") && !img.split("@", 2).first.include?(":")
end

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
      # The old rule here allowed exactly two literal tag strings, any place
      # they appeared, because the environment overlays themselves carried
      # them. That exception is removed, and the rule is not relaxed but
      # narrowed: an environment overlay must carry a digest, and the only
      # place a tag may appear is overlays/local/, checked separately below
      # against what its override is supposed to produce. An imported image has
      # no digest because nothing pushed it to a registry, and inventing one
      # would be worse than naming the tag honestly.
      chk(is_digest_ref(img), "#{c['name']} image is not a digest: #{img}", box)
      chk(!img.include?(":latest"), "#{c['name']} uses :latest", box)
      chk(!img.match?(/\A[^@]+:[\w.-]+\z/), "#{c['name']} image carries a tag and no digest: #{img}", box)
      # EKS shape: the environment's own ECR repository, at a deploy-time host.
      chk(img.start_with?("#{ECR_HOST_PLACEHOLDER}/#{ECR_PATH[env]}/"),
          "#{c['name']} image is not in this environment's ECR repository: #{img}", box)
      # A digest must never be a placeholder in what an environment runs. This
      # is the check that keeps an unfilled digest from being synced to EKS, so
      # it must FAIL -- a warning here is exactly how "two of six digests
      # updated" ships unnoticed.
      #
      # It is RED right now, deliberately, because nothing has been pushed to
      # ECR yet and all six digests are placeholders. The fail-closed gate for
      # the tree as it stands is tools/verify-cloud-readiness.sh, which passes;
      # this file is the promotion gate and turns green when
      # docs/IMAGE_DIGESTS.md has been followed. Two checks disagreeing about
      # the same fact would be a bug, so the split is stated in both.
      digest = img.split("@sha256:", 2).last.to_s
      chk(digest.match?(/\A[0-9a-f]{64}\z/),
          "#{c['name']} digest is not a real sha256 (unfilled placeholder?): #{digest}", box)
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
  caveat = %w[PersistentVolumeClaim HorizontalPodAutoscaler]
  caveat.each { |k| chk(kinds[k].nil?, "#{k} present (out of scope or one-writer violation)", box) }

  # ADR-0006 is Accepted (2026-12-01), so an Ingress is now EXPECTED rather
  # than forbidden. The previous assertion - that no Ingress may exist - encoded
  # the pre-decision state and would now fail a correct tree. It is replaced,
  # not deleted: the risk it guarded against (a billable load balancer arriving
  # by accident, or two exposure mechanisms at once) is still real, so the
  # checks below constrain the Ingress instead of banning it.
  # At most one Ingress per overlay. Exactly one was required while every
  # environment was exposed; now only the environments that are MEANT to be
  # internet-reachable carry one, because each Ingress provisions a real ALB and
  # three of them cost about $1.60/day for endpoints that prove nothing extra.
  #
  # The ceiling of one is what still matters: a second Ingress in a single
  # overlay creates a second load balancer by accident, which is the failure
  # this guards.
  ingressses = kinds["Ingress"] || []
  chk(ingressses.size <= 1, "expected at most one Ingress in #{env}, found #{ingressses.size}", box)
  (kinds["Gateway"] || []).each { |_g| chk(false, "Gateway present alongside the ALB Ingress (one exposure implementation)", box) }
  ingressses.each do |iv|
    ann = iv.dig("metadata", "annotations") || {}
    chk(iv.dig("spec", "ingressClassName") == "alb", "Ingress class is not alb", box)
    chk(ann["alb.ingress.kubernetes.io/scheme"] == "internet-facing",
        "Ingress scheme is #{ann['alb.ingress.kubernetes.io/scheme'].inspect}", box)
    chk(ann["alb.ingress.kubernetes.io/target-type"] == "ip",
        "Ingress target-type is not ip: instance targets bypass the default-deny policy", box)
    # A health check that measures readiness drains every target during a
    # database outage, turning a degradation into an outage.
    chk(ann["alb.ingress.kubernetes.io/healthcheck-path"] == "/healthz",
        "Ingress healthcheck-path is not /healthz", box)
    unless ann["alb.ingress.kubernetes.io/listen-ports"].to_s.include?("HTTPS")
      chk(!ann["alb.ingress.kubernetes.io/certificate-arn"].to_s.include?("CERT"),
          "Ingress has a placeholder certificate ARN", box)
    end
    # A hostless or wildcard rule on an internet-facing ALB answers whatever
    # DNS name finds it. Every rule must name a concrete host.
    (iv.dig("spec", "rules") || []).each do |r|
      h = r["host"]
      chk(!h.to_s.empty?, "Ingress rule has no host: an internet-facing ALB would answer any name", box)
      chk(!h.to_s.include?("*"), "Ingress rule uses a wildcard host #{h.inspect}", box)
    end
  end
end

# One writer for replicas: base must not contain the field
base_raw = IO.popen(["kubectl","kustomize","base"], err: [:child, :out], &:read)
base_objs = YAML.load_stream(base_raw).compact
base_objs.select { |o| o["kind"] == "Deployment" }.each do |d|
  chk(d.dig("spec","replicas").nil?, "base/ sets spec.replicas; the overlay must be the only writer", box)
end

# The local variants. These are what the k3d lab applies, and they are the ONE
# place a mutable tag is permitted. The assertion is not "a tag is allowed
# here"; it is "the local variant differs from its environment overlay in the
# images and nothing else", so the override cannot quietly diverge from the
# state the environment declares.
LOCAL_TAGS.each do |env, expected|
  local_raw = IO.popen(["kubectl","kustomize","overlays/local/#{env}"], err: [:child, :out], &:read)
  chk($?.success?, "overlays/local/#{env} does not render: #{local_raw.lines.first}", box)
  next unless $?.success?
  local_objs = YAML.load_stream(local_raw).compact
  local_imgs = images_by_container(local_objs)
  puts "-- local/#{env}: #{local_imgs.values.join(' ')}"

  chk(local_imgs == expected,
      "local/#{env} images are #{local_imgs.inspect}, expected #{expected.inspect}", box)

  # Strip the images from both renders and require the rest to be identical.
  # This is the check that keeps the override thin: a second writer for a
  # replica count, a host or a quota here fails rather than drifting.
  strip = lambda do |docs|
    docs.map do |o|
      o = Marshal.load(Marshal.dump(o))
      if o["kind"] == "Deployment"
        (o.dig("spec","template","spec","containers") || []).each { |c| c.delete("image") }
      end
      o
    end
  end
  env_objs = YAML.load_stream(IO.popen(["kubectl","kustomize","overlays/#{env}"], &:read)).compact
  chk(strip.call(local_objs) == strip.call(env_objs),
      "local/#{env} changes something other than the image; it must be a thin override", box)
end
# Platform directories, which the overlays above do not render.
#
# `platform/data` is a namespace of its own and the overlays never see it, so
# none of the assertions above cover it. `platform/ingress` is a Helm chart and
# follows different rules. Each is checked separately, and only for what applies
# to it.
data_raw = IO.popen(["kubectl","kustomize","platform/data"], err: [:child, :out], &:read)
abort "render failed for platform/data" unless $?.success?
data_objs = YAML.load_stream(data_raw).compact
data_kinds = data_objs.group_by { |o| o["kind"] }
puts "-- platform/data (#{data_objs.size} objects): #{data_kinds.map { |k,v| "#{k}x#{v.size}" }.join(" ")}"

(data_kinds["Namespace"] || []).each do |o|
  chk(o.dig("metadata","name") == "aegis-data", "data namespace is #{o.dig('metadata','name')}", box)
  chk(o.dig("metadata","labels","pod-security.kubernetes.io/enforce") == "restricted", "data PSS enforce", box)
end
# Every namespaced object must name its namespace. A sub-kustomization that
# relies on a parent for `namespace:` applies cleanly and lands in `default`.
cluster_scoped = %w[Namespace ClusterRole ClusterRoleBinding CustomResourceDefinition]
data_objs.reject { |o| cluster_scoped.include?(o["kind"]) }.each do |o|
  chk(o.dig("metadata","namespace") == "aegis-data",
      "#{o['kind']}/#{o['metadata']['name']} namespace=#{o.dig('metadata','namespace')}", box)
end

(data_kinds["Deployment"] || []).each do |d|
  t = d.dig("spec","template","spec")
  chk(t.dig("securityContext","runAsNonRoot") == true, "data: pod not runAsNonRoot", box)
  chk(t.dig("securityContext","seccompProfile","type") == "RuntimeDefault", "data: seccomp", box)
  chk(t["automountServiceAccountToken"] == false, "data: pod automounts a token", box)
  # Liveness on the database must be a socket check, not a query. A query-based
  # liveness probe restarts Postgres during recovery and, with emptyDir, that
  # restart is a guaranteed loss of the data it was recovering.
  (t["containers"] || []).each do |c|
    live = c["livenessProbe"] || {}
    chk(!live.key?("exec") && !live.key?("httpGet"),
        "data: #{c['name']} liveness depends on the database answering", box)
    chk(live.key?("tcpSocket"), "data: #{c['name']} liveness is not a TCP check", box)
    # Only for the database. A broker's readiness is "is the port serving", not
    # "can I query Postgres" - an exec probe against a broker would need a psql
    # client it does not ship. The rule this enforces is about a workload whose
    # DEPENDENCY and PROCESS are the same thing, which is true of Postgres and
    # of nothing else here.
    if d.dig("metadata","labels","app.kubernetes.io/name") == "postgresql"
      chk((c["readinessProbe"] || {}).key?("exec"), "data: #{c['name']} readiness does not check the database", box)
    else
      chk((c["readinessProbe"] || {}).key?("httpGet") || (c["readinessProbe"] || {}).key?("tcpSocket"),
          "data: #{c['name']} has no readiness probe", box)
    end
    chk((c["resources"] || {})["requests"].is_a?(Hash) && (c["resources"] || {})["limits"].is_a?(Hash),
        "data: #{c['name']} missing requests or limits", box)
    sc = c["securityContext"] || {}
    chk(sc["allowPrivilegeEscalation"] == false, "data: allowPrivilegeEscalation", box)
    chk(sc["readOnlyRootFilesystem"] == true, "data: root filesystem is writable", box)
    chk(sc.dig("capabilities","drop") == ["ALL"], "data: does not drop ALL capabilities", box)
    chk(!c["image"].to_s.include?(":latest"), "data: image uses :latest", box)
  end
  # An emptyDir without sizeLimit is an unbounded volume on the node's disk.
  (t["volumes"] || []).each do |v|
    next unless v.key?("emptyDir")
    chk(v.dig("emptyDir","sizeLimit") != nil, "data: volume/#{v['name']} emptyDir has no sizeLimit", box)
  end
end

# The credential is a Secret reference and never a value.
#
# Selected by LABEL, not "the first Deployment". `platform/data` now holds two
# Deployments - PostgreSQL and the NATS broker - and `.find` returned whichever
# came first in the render order, so every check below silently tested the
# broker against the database's rules. A check that inspects the wrong object is
# worse than no check: it reports PASS for something nobody verified.
postgres = data_objs.find do |o|
  o["kind"] == "Deployment" && o.dig("metadata","labels","app.kubernetes.io/name") == "postgresql"
end
if postgres
  refs = (postgres.dig("spec","template","spec","containers") || []).flat_map { |c| c["envFrom"] || [] }
  chk(refs.any? { |r| r.dig("secretRef","name") == "aegis-pg" }, "data: aegis-pg Secret not referenced", box)
  chk(!postgres.to_s.include?("POSTGRES_PASSWORD="), "data: a password value is in the manifest", box)
end
chk(data_kinds["Secret"].nil?, "data: a Secret object is committed", box)

# The inbound policy must include an address peer, not only a namespaceSelector.
# A namespaceSelector alone admits nothing that resolved the Service name.
data_nps = data_kinds["NetworkPolicy"] || []
ingress = data_nps.find { |p| p.dig("spec","policyTypes")&.include?("Ingress") && p["spec"]["ingress"] }
chk(!ingress.nil?, "data: no ingress allow rule for postgres", box)
if ingress
  from = ingress.dig("spec","ingress",0,"from") || []
  # Both ranges, not merely "an ipBlock exists": 10.42 only covers a direct
  # pod-IP connection, and the case this rule exists for is the Service VIP.
  blocks = from.select { |f| f.key?("ipBlock") }.map { |f| f.dig("ipBlock","cidr") }.sort
  # The CIDRs are now tokens, substituted by the CMP at render time, because the
  # ranges differ per cluster: k3s uses 10.42/10.43, EKS uses 10.0/172.20, and a
  # literal from either one silently denies all traffic in the other. The
  # literal 10.42/10.43 pairs remain accepted so the k3d lab, which renders
  # without the CMP, keeps working.
  #
  # What this still proves: there are TWO peers, one pod-shaped and one
  # service-shaped. That is the property the rule exists for - the pre-DNAT case
  # needs the service range as well as the pod range - and it holds whatever the
  # ranges are. The resolved values are checked against the live cluster by
  # tools/verify-network-cidr.sh, which is where a wrong range is catchable.
  pod_peer, svc_peer = blocks
  chk(from.count { |f| f.key?("ipBlock") } == 2,
      "data: postgres ingress has #{blocks.size} ipBlock peers; a direct-pod AND a pre-DNAT service range are both needed", box)
  chk(pod_peer.to_s.include?("POD") || pod_peer == "10.42.0.0/16",
      "data: pod-shaped ipBlock peer is #{pod_peer.inspect}", box)
  chk(svc_peer.to_s.include?("SERVICE") || svc_peer == "10.43.0.0/16",
      "data: service-shaped ipBlock peer is #{svc_peer.inspect}", box)
  chk(from.any? { |f| f.key?("namespaceSelector") }, "data: postgres ingress has no namespaceSelector peer", box)
  ports = (ingress.dig("spec","ingress",0,"ports") || []).map { |p| p["port"] }
  chk(ports == [5432], "data: postgres ingress ports are #{ports.inspect}", box)
end
data_nps.each do |p|
  next unless p["metadata"]["namespace"]
  chk(p["metadata"]["namespace"] == "aegis-data",
      "data: NetworkPolicy/#{p['metadata']['name']} is in #{p['metadata']['namespace']}", box)
end
chk(data_nps.any? { |p| p["metadata"]["name"] == "default-deny-all" }, "data: no default-deny", box)

# The ingress chart. `--enable-helm` is required: helm inflators are off by
# default and a render without it fails, which would otherwise read as a broken
# kustomization rather than a missing flag.
ing_raw = IO.popen(["kubectl","kustomize","platform/ingress","--enable-helm"], err: [:child, :out], &:read)
abort "render failed for platform/ingress: #{ing_raw}" unless $?.success?
ing_objs = YAML.load_stream(ing_raw).compact
ing_kinds = ing_objs.group_by { |o| o["kind"] }
puts "-- platform/ingress (#{ing_objs.size} objects): #{ing_kinds.map { |k,v| "#{k}x#{v.size}" }.join(" ")}"

chk(ing_kinds["Ingress"].nil?, "platform/ingress renders an Ingress; the per-environment ones live in overlays/", box)
(ing_kinds["Service"] || []).each { |s| chk((s.dig("spec","type") || "ClusterIP") == "ClusterIP", "ingress: Service is not ClusterIP", box) }

sa = (ing_kinds["ServiceAccount"] || []).first
chk(sa && sa.dig("metadata","name") == "aws-load-balancer-controller", "ingress: ServiceAccount is not named aws-load-balancer-controller", box)
chk(sa && sa.dig("metadata","namespace") == "kube-system", "ingress: ServiceAccount is not in kube-system", box)
chk(sa && !(sa["metadata"]["annotations"] || {}).keys.any? { |a| a.include?("role-arn") },
      "ingress: a role-arn annotation is present; Pod Identity needs none", box)
  # Pod Identity still needs a mounted token: it is the audience the credential
  # endpoint checks. "Room" to switch automount off would break the controller.
  chk(sa && sa["automountServiceAccountToken"] == true,
      "ingress: the token is not mounted, and Pod Identity injects credentials through it", box)

(ing_kinds["Deployment"] || []).each do |d|
  chk(d.dig("spec","template","spec","serviceAccountName") == "aws-load-balancer-controller",
      "ingress: Deployment uses #{d.dig('spec','template','spec','serviceAccountName')}", box)
  # At least one replica, not more than one. The earlier rule required >1
  # because a single controller replica is a single point of failure for every
  # Ingress in the cluster - correct in principle, and impossible here: a
  # t4g.small allocates 11 pods, three nodes give 33, and the second replica
  # did not fit. The trade is recorded in platform/ingress/values.yaml.
  #
  # What must not regress is replicas: 0, which is a controller that accepts
  # Ingresses and reconciles none of them - silently, since Argo would still
  # report the Application Synced.
  chk(d.dig("spec","replicas").to_i >= 1, "ingress: controller has no replicas", box)
  (d.dig("spec","template","spec","containers") || []).each do |c|
    chk(c["image"].to_s.include?("@sha256:"), "ingress: controller image is not digest-pinned: #{c['image']}", box)
  end
end

puts(box[0] == 1 ? "RESULT: FAIL" : "RESULT: PASS")
exit(box[0] == 1 ? 1 : 0)