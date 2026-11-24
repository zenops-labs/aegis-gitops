# Sync state as a metric

**Status:** `Draft`. The rules exist; nothing loads them yet.
**Next action:** when the observability task installs Prometheus, load
`rules/argocd-sync.rules.yaml` by whichever of the two methods below applies,
then confirm the four alerts evaluate by checking the alert list in Prometheus.

ADR-0005 decision 4 requires that a failed sync is visible as a metric, not only
as a red banner in a UI. This directory is the whole of that requirement.

## What exists, and what does not

| Piece | State |
| --- | --- |
| `argocd_app_info` is emitted | **On.** `controller.metrics.enabled: true` |
| The controller metrics Service exists | **On.** `argocd-application-controller-metrics:8082` |
| `environment` and `alert_on_drift` are labels on the metric | **On.** `controller.metrics.applicationLabels` |
| Something scrapes the Service | **No.** Prometheus is another task's |
| The alert rules are loaded | **No.** See below |
| An alert has fired | **No.** Not executed |

Saying "sync failure alerts" while four of six rows are "No" would be the exact
kind of claim this project is built to avoid. The metric and the object it lives
on are real and asserted by `tools/verify-argocd.sh`; the alerting path is not
connected.

## Two ways to load the rules

The choice depends on which Prometheus the observability task installs, and it
is not this task's decision to make.

**Case A — Prometheus Operator is installed.** Convert
`rules/argocd-sync.rules.yaml` into a `PrometheusRule` with the Operator's
selector labels and add it to this directory. Then the root Application applies
it, and Git is the source of the rule.

**Case B — plain Prometheus.** Mount the file into the Prometheus pod and
reference it from `rule_files`. That mount lives in the observability task's
manifests, not here; this repository then owns the rule content and that one owns
where it is read from. Two owners, one file, and it is worth stating because it
is a seam.

Neither is done. A `PrometheusRule` written now would be a custom resource in a
cluster that may not have the CRD, and the root Application would sit in
`SyncFailed` on a `no matches for kind` error — the opposite of visibility.

## The scrape

If the Operator is present, this is the ServiceMonitor:

```yaml
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: argocd-application-controller
  namespace: argocd
spec:
  selector:
    matchLabels:
      # These are the chart's own labels on the metrics Service. Check them
      # with `kubectl -n argocd get svc argocd-application-controller-metrics
      # --show-labels` before trusting this selector.
      app.kubernetes.io/name: argocd-application-controller
      app.kubernetes.io/instance: argocd
  endpoints:
    - port: metrics
      interval: 30s
```

Without the Operator, the equivalent static config scrapes
`argocd-application-controller-metrics.argocd.svc:8082/metrics` every 30s.

The NetworkPolicy in `argocd/networkpolicy.yaml` already admits exactly that:
ingress to ports 8082-8084 from namespace `aegis-platform` and nowhere else. The
chart's own rule admits every namespace, which on a port with no authentication
is an open door; that is why it is replaced.

## Why these four alerts

| Alert | Question it answers |
| --- | --- |
| `ArgoCdAppUnhealthy` | Is the cluster right? |
| `ArgoCdSyncOperationsFailing` | Did the attempt fail? |
| `ArgoCdAppDrifted` | Is something correcting itself that should not? |
| `ArgoCdMetricsAbsent` | Am I blind? |

The first two are separate because they have different causes: a sync can succeed
and produce an unhealthy Deployment, and a sync can fail and leave the previous
state running correctly. One alert for both would tell an on-call engineer
nothing about which happened.

The third selects on `alert_on_drift="true"`, which the ApplicationSet sets to
`false` for `prod-sim`. Manual sync makes `OutOfSync` that environment's normal
resting state, and an alert that cries on the normal state is an alert people
learn to ignore — the failure mode ADR-0010 point 3 exists to prevent.

The fourth exists because a scrape that stopped is worse than a sync that broke.
With no samples, all three alerts above evaluate to no data and stay silent.

## Runbook

Every alert above points at `docs/runbooks/gitops-sync-failure.md` in this
repository. It is a stub: it says what to check and explicitly says no step has
been rehearsed. A runbook that claims steps nobody has run is worse than one
that admits it is unwritten.

## What would make this claim true

1. Prometheus running in `aegis-platform`.
2. `argocd_app_info` series for all four Applications (`root`, `dev`,
   `staging`, `prod-sim`) with the two extra labels present.
3. One deliberately failed sync, and `ArgoCdSyncOperationsFailing` in firing
   state within a scrape interval.
4. That alert routed to the runbook, with the receipt recorded.

None of these has been done. `docs/ARGO-CD_INSTALL.md` §5.4 has the commands.
