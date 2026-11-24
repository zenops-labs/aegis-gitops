# Runbook: GitOps sync failure

**Status:** `Draft` — **no step here has been rehearsed.**
**Next action:** run it once against a real failure (§5.4 of
`docs/ARGO-CD_INSTALL.md`), record what actually happened, and either confirm or
rewrite each step.

This file exists because ADR-0010 point 4 says an alert without a runbook is an
interruption with no next step. It is honest about being unproven rather than
presenting untested commands as procedure.

## Alerts that land here

| Alert | Meaning |
| --- | --- |
| `ArgoCdAppUnhealthy` | An Application's health is `Degraded` or `Missing` for 5m |
| `ArgoCdSyncOperationsFailing` | At least one sync operation failed in 10m |
| `ArgoCdAppDrifted` | `OutOfSync` for 15m on an auto-synced environment |
| `ArgoCdMetricsAbsent` | `argocd_app_info` has no series; every alert above is blind |

## First, which kind of failure

The four alerts split into two questions, and the answer changes the whole
response:

- **"Is the cluster right?"** → `ArgoCdAppUnhealthy`, `ArgoCdAppDrifted`.
  Git and the cluster disagree. Fix is either revert Git or sync Git.
- **"Did the attempt fail?"** → `ArgoCdSyncOperationsFailing`.
  Argo CD tried and could not apply. The cluster is still at the previous state,
  which may be perfectly healthy. Look at the error, not the workloads.

`ArgoCdMetricsAbsent` is neither: it means you cannot tell. Treat it as the most
urgent of the four, because it silently disables the other three.

## Relevance to each environment

`prod-sim` is `OutOfSync` by design between a merge and a deliberate promotion.
That is why `ArgoCdAppDrifted` excludes it via `alert_on_drift="false"`. If a
`prod-sim` alert does fire, it is `Unhealthy` or a failed sync operation, not
ordinary drift.

## Steps, unverified

1. **Identify the Application and the state.**

   ```bash
   kubectl -n argocd get applications -o wide
   kubectl -n argocd get application <name> -o jsonpath=\
'{.status.sync.status}{" "}{.status.health.status}{" "}{.status.operationState.phase}{"\n"}'
   ```

2. **Read the error before reading the workloads.** The operation message is
   usually the whole answer and is the one thing the UI buries.

   ```bash
   kubectl -n argocd get application <name> \
     -o jsonpath='{.status.operationState.message}{"\n"}{.status.conditions[*].message}{"\n"}'
   ```

3. **If metrics are absent** (`ArgoCdMetricsAbsent`): confirm the Service and the
   endpoint exist before touching Argo CD at all.

   ```bash
   kubectl -n argocd get svc argocd-application-controller-metrics
   kubectl -n argocd port-forward svc/argocd-application-controller-metrics 8082:8082 &
   curl -s localhost:8082/metrics | grep -c argocd_app_info
   ```

   Zero lines means the controller is not emitting, not that Prometheus is
   wrong. Check `kubectl -n argocd logs argocd-application-controller-0` and that
   `controller.metrics.enabled` is true in the rendered chart.

4. **If a sync failed on apply**: the cluster is at the last good state. Decide
   whether that state is acceptable before doing anything. A failed sync during
   an unrelated incident should usually be left alone.

5. **If drifted on an auto-synced environment**: self-heal should be correcting
   it, so something is blocking. The usual causes are a webhook rejecting the
   object, an immutable field, or a shared resource between two Applications.

   ```bash
   argocd app diff <name>
   ```

6. **Recover**: for drift caused by a human `kubectl` change, let self-heal do it
   or run `argocd app sync <name>`. For drift caused by a bad commit, revert the
   commit — see `docs/ARGO-CD_INSTALL.md` §5.3. Never `kubectl edit` the live
   object back; that creates the drift you are trying to remove.

## What is not in this runbook

- No escalation path. There is no on-call rota for this project.
- No timing. No step has been timed, so none is quoted.
- No worked example. When one exists it belongs here, with the real output.
