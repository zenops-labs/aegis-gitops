# Remaining work

**Status:** Draft. Records what the manifests deliberately do **not** do, so the
next agent does not mistake a rendered overlay, or a cluster that happens to be
running, for a finished system.
**Next action:** publish an image so the reference workload can start; see the
table below.

This file covers `AEGIS-058` (namespaces, quota, RBAC, default-deny) and
`AEGIS-064` (Argo CD, ApplicationSet promotion, drift and rollback evidence).

## What exists

`base/` plus `overlays/dev`, `overlays/staging`, `overlays/prod-sim`, rendered
with `kubectl kustomize`, deployed to `k3d-aegis` by Argo CD.

Argo CD **is installed** (ADR-0005, accepted 2026-11-25; chart 10.19.0). The
state as measured on 2026-11-25 is in `argocd/EVIDENCE.md`.

## What is not done, and why

| Item | State | Why it is not here |
| --- | --- | --- |
| `aegis-platform` and `aegis-data` namespaces | absent from this repository | ADR-0008 names five namespaces; `aegis-platform` now exists because another task created it for Prometheus. This repository does not own it and must not prune it. `aegis-data` does not exist. The telemetry and data NetworkPolicy rules select those namespaces by label, so today the telemetry rule matches and the data rule does not |
| A real image digest | placeholder | No image is published. The pod sits in `ImagePullBackOff`, which is why every Application reports `Degraded` while being correctly `Synced`. This is the single change that would make the workloads healthy |
| Application health handlers | assumed | The reference Deployment probes `/healthz` and `/readyz`; `aegis-api` does not implement them. `/readyz` may check Postgres, NATS and Valkey; `/healthz` must check nothing |
| Per-environment data credentials | absent | ADR-0008 decision 3 requires separate database roles, NATS credentials and cache prefixes. Nothing here provides the credential-level separation |
| Kyverno or Gatekeeper policy | absent | ADR-0007 is not accepted, and policy is installed in audit mode first |
| The Argo CD alert rules | written, **not loaded** | `argocd/applications/monitoring/rules/` is plain Prometheus rules. Whether they become a `PrometheusRule` depends on whether the observability task installs the Operator. Both cases are in `argocd/applications/monitoring/README.md` |
| `ServiceMonitor` for Argo CD metrics | absent | Same reason. The scrape config is documented, not deployed |
| `platform.yaml` platform Applications | declared, **empty** | Cilium, Prometheus/Loki/Tempo/Grafana and policy belong to other tasks running in the same cluster. Declaring Applications for paths another task is about to create gives two writers the same objects |
| HPA | absent | The overlays hold `spec.replicas`. If an HPA is added it owns replicas; delete that patch and set the bounds |
| Ingress or Gateway | absent | ADR-0006 is unaccepted. The Service is `ClusterIP`; reach it with `kubectl port-forward` |

## Two things that look wrong and are not

**`Degraded` on dev, staging and prod-sim.** The reference workload points at a
non-existent digest. Argo CD is reporting the truth about a Deployment that
cannot pull. It is not a sync failure, and `argocd_app_info` distinguishes the
two (`sync_status="Synced"`, `health_status="Degraded"`).

**`prod-sim` sitting at `OutOfSync`.** That is the rule, not a fault. Manual sync
makes promotion a deliberate act; see `argocd/applications/applicationset.yaml`.

## The repository is local-only, and Argo CD needed a source

Argo CD can only reconcile from a remote it can reach. Nothing is pushed, so the
GitHub remote has no manifests and every Application fails with
`authentication required: Repository not found`. The exercise therefore ran
against `argocd/lab/git-daemon.yaml`, a read-only in-cluster snapshot server.

**That is not the delivery model.** It has no authentication and needs a manual
republish after every commit. Delete `argocd/lab/` and switch the four `repoURL`
values plus the project's `sourceRepos` once the manifests are pushed. Until then
the cluster does not demonstrate GitOps against GitHub; it demonstrates it
against a snapshot of this working tree.

## Verification, and what it does not cover

```bash
for env in dev staging prod-sim; do kubectl kustomize "overlays/$env" >/dev/null; done
ruby tools/verify-overlays.rb      # asserts the AEGIS-058 policy rules
./tools/verify-argocd.sh           # asserts the Argo CD values and the ApplicationSet
```

All three pass. What they do not cover: an alert actually firing, pruning, a real
remote, or any multi-node behaviour. `argocd/EVIDENCE.md` §7 lists the gaps.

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
