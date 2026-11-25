# Observability stack runtime notes — AEGIS-063

**Status:** `Draft`. Written before any deployment; the deployment itself is
recorded in the section at the end and labelled there.
**Next action:** deploy in the order below on a cluster that has Cilium ready,
then replace the measured-memory row with real numbers.

## Layout

```
platform/observability/
  namespace.yaml            aegis-platform, PSS restricted enforced
  kustomization.yaml        the whole stack
  prometheus/               Prometheus, service-discovery RBAC, kube-state-metrics
    config/prometheus.yml     scrape config
    rules/                    alert rules and SLO recording rules
  loki/                     Loki, monolithic, 24h   (config/loki.yaml)
  tempo/                    Tempo, monolithic, 24h  (config/tempo.yaml)
  grafana/                  datasources, provider, correlation
    dashboards/               the committed JSON Grafana loads
  alertmanager/             routes and inhibition (config/alertmanager.yaml)
  collector/                the single OTLP ingress, named `otel-collector`
  networkpolicy/            default-deny plus the allows
```

Each component directory carries its own `namespace:` and generates its own
ConfigMaps, so any one of them can be applied on its own. That is not tidiness:
a sub-kustomization without `namespace:` installs into `default` and reports
success, and a generator in the parent leaves the child's volume reference
pointing at a name that does not exist.

## Why the stack is bounded the way it is

ADR-0010 accepts a laboratory trade-off: 6h of metrics, 24h of logs and traces.
The binding constraint is stated in that ADR's context — a full stack does not
fit beside Cilium on a 7.9 GiB guest unless retention and resource use are bounded
deliberately.

The memory requests total below 1 GiB across all seven workloads. That is a
request budget, not a measurement: `docs/sre/EXPERIMENT_PLAN.md` E-0 measures the
real footprint, and until it does, these numbers are planning figures.

| Workload | CPU request / limit | Memory request / limit |
| --- | --- | --- |
| prometheus | 100m / 500m | 256Mi / 512Mi |
| loki | 50m / 400m | 128Mi / 384Mi |
| tempo | 50m / 400m | 128Mi / 320Mi |
| grafana | 50m / 300m | 128Mi / 256Mi |
| alertmanager | 20m / 100m | 32Mi / 96Mi |
| otel-collector | 50m / 300m | 64Mi / 192Mi |
| kube-state-metrics | 20m / 100m | 48Mi / 128Mi |
| **total** | **340m / 2.1** | **784Mi / 1.8Gi** |

Two consequences that are decisions rather than oversights:

- **No PVCs.** Every volume is an `emptyDir` with a `sizeLimit`. A PVC would
  need a storage class, would outlive the lab, and would create a billable object
  in the cloud layer for data the design discards in six hours. The cost is that
  a pod restart loses its metrics; that is stated here rather than hidden.
- **Single-binary Loki and monolithic Tempo.** The distributed targets add five
  more deployments with their own requests and limits. They do not fit, and
  scaling them out teaches nothing a lab needs.

## Deploying

Do not `kubectl apply -k` the whole stack at once. Seven pods starting together
on a node that is still settling is how the guest runs out of memory and the
kubelet starts evicting, which makes the first thing you see a mystery rather
than a stack.

Prerequisite: Cilium is installed and every node is `Ready`. Check before
starting, and stop if it is not — adding this stack to a cluster that has not
converged makes two faults look like one.

```bash
kubectl get nodes
kubectl -n kube-system get pods -l k8s-app=cilium
kubectl wait --for=condition=Ready node --all --timeout=180s
```

Then, in this order, checking readiness before each step:

```bash
# 1. The namespace and its policies. Nothing else can land without it.
kubectl apply -f platform/observability/namespace.yaml
kubectl apply -k platform/observability/networkpolicy

# 2. kube-state-metrics first: the two pod-health alerts depend on it, so it
#    must be up before anything that might need alerting.
kubectl apply -k platform/observability/prometheus
kubectl -n aegis-platform rollout status deploy/kube-state-metrics --timeout=120s
kubectl -n aegis-platform rollout status deploy/prometheus --timeout=180s

# 3. The stores, one at a time.
kubectl apply -k platform/observability/loki
kubectl -n aegis-platform rollout status deploy/loki --timeout=180s
kubectl apply -k platform/observability/tempo
kubectl -n aegis-platform rollout status deploy/tempo --timeout=180s

# 4. The ingress, then the two query surfaces.
kubectl apply -k platform/observability/collector
kubectl -n aegis-platform rollout status deploy/otel-collector --timeout=120s
kubectl apply -k platform/observability/alertmanager
kubectl -n aegis-platform rollout status deploy/alertmanager --timeout=120s
kubectl apply -k platform/observability/grafana
kubectl -n aegis-platform rollout status deploy/grafana --timeout=180s
```

Watch memory after each step, because the guest is the constraint:

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.MemPerc}}'
kubectl top node   # only if metrics-server is installed
```

If the node starts evicting, stop and say which pod was evicted before adding the
next component. Do not raise limits to make an eviction go away; the sum of the
limits already exceeds the guest.

## Reaching Grafana and Alertmanager

There is no Ingress and no Gateway: ADR-0006 is unaccepted. Both are `ClusterIP`
and are reached by port-forward only.

```bash
kubectl -n aegis-platform port-forward svc/grafana 3000:3000
# http://localhost:3000 — anonymous access is disabled, so log in.
# The admin password comes from the `grafana-admin` Secret if one exists;
# otherwise Grafana starts with its own default and it must be changed on first
# login. That Secret is not in this repository and must not be.

kubectl -n aegis-platform port-forward svc/alertmanager 9093:9093
# http://localhost:9093
```

## The acceptance test ADR-0010 names

A single request must produce all three signals under one trace id. This is
binary and is the thing to run after deployment:

1. Send one request to `aegis-api` (port-forward it, or run it in-cluster).
2. In Grafana, open **Aegis / Service overview** and confirm the request rate
   moved.
3. Open **Request latency and traces**, find the trace in Tempo, copy its
   `trace_id`.
4. Open **Service overview**'s log panel, and confirm a log line carries the same
   `trace_id`. The derived field on the Loki datasource links back to the trace.

Step 4 failing while 3 passes is the specific failure this design exists to
catch: it means the log pipeline is dropping the field the correlation depends
on.

## Proving an alert fires

The second half of the ADR-0010 validation. Use the one that can be induced
locally and reversed:

```bash
# Delete the API pod repeatedly to trip PodCrashLooping, or deploy a digest that
# does not exist to hold it in ImagePullBackOff.
kubectl -n aegis-dev delete pod -l app.kubernetes.io/name=aegis-api

# See the rule fire in Prometheus, then the notification in Alertmanager.
kubectl -n aegis-platform port-forward svc/prometheus 9090:9090
# http://localhost:9090/alerts
kubectl -n aegis-platform port-forward svc/alertmanager 9093:9093
# http://localhost:9093
```

A rule that fires in Prometheus but never appears in Alertmanager is a routing or
NetworkPolicy fault, not a rule fault; `networkpolicy/40-allow-alert-delivery.yaml`
is the half that is easy to forget.

## Correlation wiring, in one place

| Link | Where it is configured |
| --- | --- |
| log line → trace | `grafana/datasources.yaml`, Loki `derivedFields` |
| trace → logs | `grafana/datasources.yaml`, Tempo `tracesToLogsV2` |
| trace → metrics | `grafana/datasources.yaml`, Tempo `tracesToMetrics` |
| exemplar → trace | `grafana/datasources.yaml`, Prometheus `exemplarTraceIdDestinations` |

The datasource `uid`s are fixed strings on purpose. The links above are stored as
uid references, so a generated uid would break correlation on every
re-provision and look like a broken feature.

## Verification, and what it does not prove

```bash
./tools/verify-observability.sh     # 9 static conditions, exit 1 on violation
./tools/falsify-observability.sh    # proves the checks actually fail
```

The verifier is static. It asserts the rules hold in the rendered manifests. It
does **not** prove that Kubernetes accepted the pods, that Pod Security admission
allowed them, that Cilium permits the flows, or that any alert fires. Those need
a cluster, and are recorded in the deployment section below when one is used.

## Deployment record — 2026-11-25

**Deployed.** A `k3d` cluster (`aegis`, single server, Cilium) became reachable
during this task, so the stack was applied rather than only rendered. It was not
created here; another task owns the cluster.

Seven workloads, all `1/1` available: alertmanager, grafana, kube-state-metrics,
loki, otel-collector, prometheus, tempo.

What the cluster proved, beyond a render:

| Check | Result |
| --- | --- |
| Pod Security `restricted` actually enforced | a non-compliant test pod was **rejected** by admission |
| Nine alert rules loaded | `GET /api/v1/rules` lists all nine, each with `runbook_url` |
| A rule fires and routes | `TelemetryIngressDown` reached `firing`, then Alertmanager, with its runbook |
| Prometheus scrapes the stores | kube-state-metrics, loki, tempo, prometheus all `up` |
| Grafana provisions from Git | four dashboards present in `/var/lib/grafana/dashboards`, three datasources with correlation |
| Loki, Tempo, Alertmanager, Grafana start with their committed config | all `1/1`, no restarts after the fixes below |

### Defects the cluster found that the render could not

Each was a silent failure: the apply reported success and the symptom looked
like something else. All are fixed, and three are now asserted by
`tools/verify-observability.sh`.

1. **Sub-kustomizations without `namespace:` installed into `default`.** Seven
   NetworkPolicies landed in a namespace nobody owns, and `kubectl get` in
   `aegis-platform` showed nothing while the apply said `created`.
2. **Generated ConfigMap keys did not match the path each container reads.**
   Loki crash-looped with `does not exist, set config.file`. The key is the
   source file's basename; the container was passed a different name.
3. **`default-deny-all` denies both directions, and NetworkPolicy is not
   additive.** Any egress policy selecting a pod makes that pod
   egress-default-deny, so every flow needs naming — including DNS, the API, and
   each scrape.
4. **Egress policy is evaluated on the pre-DNAT destination.** A client dialling
   `loki.aegis-platform.svc` is evaluated against the Service VIP (10.43.x.x),
   not the backing pod. Every rule whose destination is a Service needs an
   `ipBlock` twin; the `podSelector` alone matches nothing and the failure is a
   connect timeout that reads as a dead backend.
5. **A network flow has two ends.** Allowing Prometheus's egress moved the drop
   to the target's ingress. `cilium-dbg monitor --type drop` showed the second
   half; without it the first fix looks like it did nothing.
6. **The Kubernetes API endpoint is a node address.** `namespaceSelector` cannot
   match it, and the rule must allow the Service CIDR on 443.
7. **kube-state-metrics v2.17 needs the full upstream ClusterRole** (webhooks,
   leases, CSR, RBAC objects) and serves `/livez` and `/readyz`, not
   `/healthz`. A missing rule or a wrong path presents as a crash loop.
8. **Tempo rejects unknown config fields** (`compaction_disabled`) and the OTel
   `transform` processor needs `where`, not `if`.

### Not verified

- **The ADR-0010 acceptance test is not complete.** All three stores receive
  data and Grafana queries them, but the end-to-end check — one request
  producing a trace whose `trace_id` is also in a Loki line — was not run to a
  passing result, because every in-cluster test client used for it lacked the
  egress rule that a real `aegis-api` pod gets.
- **`aegis-api` and `aegis-shipment` do not emit OTLP yet**, so no application
  trace, log line or RED metric exists to correlate. The wiring is in place; the
  producer is not.
- **Two scrape targets are down**: the node's own exporters (`172.22.0.3:9234`,
  `:9963`). They are host endpoints, not part of this stack, and no alert depends
  on them.
- **No alert other than `TelemetryIngressDown` was induced deliberately.** The
  others are loaded and evaluate, but proving each one fires is the next task.
- **The runbooks are unrehearsed**, which they state.
