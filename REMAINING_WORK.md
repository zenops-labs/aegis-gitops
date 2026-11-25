# Remaining work — AEGIS-058

**Status:** Draft. Records what the namespace manifests deliberately do not do, so
the next agent does not mistake a rendered overlay for a working environment.
**Next action:** replace the placeholder image digest, then create `aegis-platform`
and `aegis-data` in their own task.

## What exists

`base/` plus `overlays/dev`, `overlays/staging`, `overlays/prod-sim`. Rendered
with `kubectl kustomize`. Nothing has been applied to any cluster.

## What is not done, and why

| Item | State | Why it is not here |
| --- | --- | --- |
| `aegis-platform` and `aegis-data` namespaces | absent | ADR-0008 names five namespaces; this task is scoped to the three environment namespaces. The telemetry and data NetworkPolicy rules select those two namespaces by label, so they currently match nothing and those flows are denied. That is fail-closed and intentional |
| A real image digest | placeholder | No image is published yet, so the only honest digest is an obvious non-existent one. The pod will sit in `ImagePullBackOff` until it is replaced |
| Application health handlers | assumed | `base/workload/deployment.yaml` probes `/healthz` and `/readyz`. `aegis-api` does not implement them yet. The split matters: `/readyz` may check Postgres, NATS and Valkey; `/healthz` must check nothing |
| Per-environment data credentials | absent | ADR-0008 decision 3 requires separate database roles, NATS credentials and cache prefixes. The NetworkPolicy lets each namespace reach `aegis-data`; the credential-level separation is a separate task and nothing here provides it |
| Kyverno or Gatekeeper policy | absent | ADR-0007 is not accepted, and policy is installed in audit mode first (DELIVERY_AND_SECURITY §3) |
| Argo CD or Flux | absent | ADR-0005 is deliberately undecided. Auto-sync is therefore not configured for any overlay, including the "off for prod-sim" rule, which has no meaning until a controller exists |
| HPA | absent | The overlays hold `spec.replicas`. If an HPA is added it owns replicas; delete that patch and set the bounds |
| Ingress or Gateway | absent | ADR-0006 is unaccepted. The Service is `ClusterIP`; reach it with `kubectl port-forward` |

## Placeholders to search for before deploying

```bash
grep -rn 'PLACEHOLDER\|placeholder' base/ overlays/
```

Every hit is a value that must be replaced or explicitly accepted.

## Verification done, and not done

- Done: `kubectl kustomize overlays/<env>` for all three, exit 0.
- Not done: `kubectl apply --dry-run=client -k` — needs an API server for
  discovery; recorded as not run, not as passed.
- Not done: any apply, any reconcile, any cluster. No cluster exists for this.

## AEGIS-063 — observability stack (added 2026-11-25)

The stack is deployed and available. These are the gaps that remain, stated so
nobody reads "seven workloads Running" as "observability finished".

| Item | State | Why it is not done |
| --- | --- | --- |
| End-to-end trace correlation | Not demonstrated | `aegis-api` and `aegis-shipment` do not emit OTLP yet. The collector, Tempo, Loki and the Grafana correlation links are configured; there is no producer. This is the ADR-0010 acceptance test and it is the next task |
| `base/network/20-allow-telemetry.yaml` reaches the collector VIP | Broken across repositories | The rule matches the collector's pod label, but the client dials the Service (10.43.x.80) and policy is evaluated pre-DNAT. It needs an `ipBlock` twin for the Service range. That file belongs to `base/`, not to this task, so it is recorded rather than silently patched |
| Node exporter scrapes | 2 targets down | `172.22.0.3:9234` and `:9963` are host endpoints the node exposes. Nothing in the stack consumes them and no alert depends on them; adding node-level metrics is a separate task |
| Alerts besides `TelemetryIngressDown` | Loaded, not induced | Each was proven to load and evaluate; only one was made to fire. Proving the rest is an experiment, not a manifest change |
| kube-state-metrics can list secrets | Accepted, recorded | v2.17 requires it and will not become ready without it. The fix is `--resources=` excluding secrets, which changes what metrics exist and needs its own review |
| Metrics lost on pod restart | Accepted | `emptyDir`, not a PVC, because retention is 6h and a PVC would outlive the lab. Stated in the stack README |
