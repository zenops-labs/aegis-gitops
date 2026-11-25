# Argo CD install and operation

**Status:** `Verified` — installed on cluster `k3d-aegis` on 2026-11-25, with
drift, promotion, rollback and failure-visibility exercised and timed.
**Next action:** read `argocd/EVIDENCE.md` for the results; the timings there,
not the procedure here, are what was observed.

This document is the **procedure**. The **results** are in
`argocd/EVIDENCE.md`, including the two places where the measured outcome
disagreed with what this procedure assumed:

1. Rollback took 4m50s end to end, not under two minutes — because the
   laboratory Git source caches revisions, not because of Argo CD.
2. Two of the designs described below (§4 and §5.4) had to change when they met
   a real controller. Those sections now describe what was actually deployed,
   and the reasons are in the EVIDENCE document.

Where a result is quoted in this file it came from `tools/verify-argocd.sh`
(rendering and assertions) or from `argocd/EVIDENCE.md` (a real run).

## 1. What is installed, and what is not

| Component | Installed | Why |
| --- | --- | --- |
| `argocd-server` | yes | the API and the UI, reached by port-forward |
| `argocd-repo-server` | yes | renders manifests from Git |
| `argocd-application-controller` | yes | reconciles; emits `argocd_app_info` |
| `argocd-redis` | yes | the controller's cache |
| `argocd-applicationset-controller` | yes | generates one Application per overlay |
| `argocd-dex-server` | **no** | no identity provider to federate |
| `argocd-notifications-controller` | **no** | sync failure is a metric and an alert, not a notification |

The ApplicationSet controller is a fifth pod beyond the four ADR-0005 names.
That is not an oversight: the promotion model is an ApplicationSet, so without
it there is one Application for nothing. The ADR's list is the set of
*reconcilers*; this is the generator.

Rendered footprint, from `helm template`, one replica each:

| Container | CPU request / limit | Memory request / limit |
| --- | --- | --- |
| application-controller | 50m / 500m | 192Mi / 384Mi |
| repo-server | 50m / 500m | 128Mi / 256Mi |
| server | 50m / 300m | 128Mi / 256Mi |
| applicationset-controller | 25m / 200m | 64Mi / 128Mi |
| redis | 25m / 200m | 64Mi / 128Mi |
| redis-secret-init (hook Job) | 10m / 100m | 32Mi / 64Mi |
| **total** | **210m / 1800m** | **608Mi / 1216Mi** |

608Mi reserved out of a ~7.9 GiB colima guest that also runs Cilium and the
observability stack. `tools/verify-argocd.sh` fails if requests exceed 700Mi or
limits exceed 1300Mi, so a chart upgrade that inflates the default cannot land
without someone changing that number on purpose.

## 2. The chart pin, and the digest problem

| Field | Value |
| --- | --- |
| Chart | `argo-cd` |
| Chart version | **10.19.0** |
| App version | **v3.6.2** |
| Source | `https://argoproj.github.io/argo-helm` |
| Index `created` | 2026-11-24T12:26:53Z |
| Tarball sha256 | `57d29e22d45aa7af7690d0cda5726f29e4da085e4b4723511370dfc1234df426` |
| Accessed | 2026-11-25 |
| Licence | Apache-2.0 |

Chart 10.19.0 has **no digest field in any template**; grepping the pulled chart
for `digest` in `templates/*/*.yaml` returns nothing. `helm` accepts
`--set global.image.digest=…` and silently discards it. So this chart can only
produce `repository:tag`, and a tag is mutable.

`argocd/bootstrap/image-pins.yaml` therefore records the tag-to-digest identity,
resolved from each registry's manifest list on 2026-11-25:

| Image | Digest |
| --- | --- |
| `quay.io/argoproj/argocd:v3.6.2` | `sha256:bbcc3b6e79c5963439bdc5170f6e20a52365b41878133fac5ce8d6810d2641dc` |
| `ecr-public.aws.com/docker/library/redis:8.6.4-alpine` | `sha256:8767d84b0adc89c37a352a17372a5e97bf21bb723890e244c212bb44b9f11177` |

The second digest is the **arm64** manifest, not the index digest. The index for
`8.6.4-alpine` returns no `Docker-Content-Digest` header, so the arm64 child was
resolved explicitly. A node of a different architecture pulls a different digest.
That is a real limitation of the table and is why the check below matters more
than the table.

`tools/verify-argocd.sh` fails when a rendered image is absent from this table.
That makes a chart upgrade that changes an image a visible failure. It does not
make the running pod immutable — nothing at admission enforces the digest, and
Kyverno is not installed (ADR-0007 is not accepted). This is stated because the
repository rule says *digest, not tag*, and this arrangement does not fully
satisfy it.

## 3. Install procedure

**Executed** on 2026-11-25 against `k3d-aegis`, with one deviation: the chart
had already been installed once before the cluster was recreated, and the second
install was the one that completed. `helm list` shows `deployed`.

```bash
# 0. Confirm the cluster is the intended one. Two k3d clusters on one laptop
#    is a normal mistake and every command below would hit the wrong one.
kubectl config current-context
kubectl get nodes

# 1. Chart repo, pinned.
helm repo add argo https://argoproj.github.io/argo-helm
helm repo update argo
helm search repo argo/argo-cd --version 10.19.0   # confirm 10.19.0 exists

# 2. Render first, so the CRDs are on disk and reviewable before anything is
#    created. CRDs are the one object a mistaken `helm uninstall` takes with it
#    if crds.keep were false; it is true here.
helm template argocd argo/argo-cd --version 10.19.0 \
  --namespace argocd --include-crds \
  --values argocd/bootstrap/values.yaml > /tmp/argocd-rendered.yaml
less /tmp/argocd-rendered.yaml

# 3. Install.
helm upgrade --install argocd argo/argo-cd --version 10.19.0 \
  --namespace argocd --create-namespace \
  --values argocd/bootstrap/values.yaml \
  --wait --timeout 5m

# 4. Confirm five pods are Running and the sixth (the hook Job) is Complete.
kubectl -n argocd get pods -o wide
kubectl -n argocd get deploy,statefulset
```

Observed: each Argo CD pod took about 20-30s to become Ready, and the whole
install about 2 minutes. Two things slowed the first attempt and are worth
knowing: the `argocd` image is roughly 219 MB, and on a loaded guest the API
server can time out while it pulls. `--timeout 6m` (not 5m) is a safer default
here.

Expected: five workloads — `argocd-application-controller-0` (StatefulSet),
`argocd-repo-server`, `argocd-server`, `argocd-redis`,
`argocd-applicationset-controller` — and no pod whose name contains `dex` or
`notifications`.

```bash
# 5. The password. Read it, then rotate it; the initial secret is the chart's
#    default and belongs in nobody's notes.
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
kubectl -n argocd port-forward svc/argocd-server 8080:443
# https://localhost:8080, user `admin`
```

```bash
# 6. THE bootstrap. This is the only manual apply in the delivery path, and it
#    exists because a controller cannot apply itself.
kubectl apply -f argocd/root-app.yaml

# 7. Watch the tree appear. Observed within about two minutes: root Synced,
#    then both ApplicationSets, then three Applications.
kubectl -n argocd get applications
# NAME       SYNC STATUS   HEALTH STATUS
# dev        Synced        Degraded    <- Degraded: placeholder image digest
# prod-sim   OutOfSync     Degraded    <- expected: manual sync
# root       Synced        Healthy
# staging    Synced        Degraded
kubectl -n argocd get applicationset
# NAME                        STATUS
# aegis-environments-auto     All applications have been generated successfully
# aegis-environments-manual   All applications have been generated successfully
```

After step 6, `kubectl apply` is no longer part of delivery. Anything applied
that way is drift and Argo CD will report it — and on dev and staging, revert it.

## 4. ApplicationSet and promotion

One git **directory** generator over `overlays/*`. The reasoning for a
directory generator rather than a list or a files generator is in the header of
`argocd/applications/applicationset.yaml`; the short version is that the
repository structure is already the list of environments.

| Overlay | Application | Namespace | Auto-sync | `alert_on_drift` |
| --- | --- | --- | --- | --- |
| `overlays/dev` | `dev` | `aegis-dev` | prune + selfHeal | `true` |
| `overlays/staging` | `staging` | `aegis-staging` | prune + selfHeal | `true` |
| `overlays/prod-sim` | `prod-sim` | `aegis-prod-sim` | **none** | `false` |

Implemented as **two** ApplicationSets, not one: `aegis-environments-auto`
carrying the first two rows and `aegis-environments-manual` carrying the third.
The reason is a hard limitation — Go templates in an ApplicationSet apply per
string field, and `automated:` is an object field, so it cannot be made
conditional. The measurement is in `EVIDENCE.md` §2. The consequence for a
reader: adding an environment means adding its path to one generator's list, and
forgetting means it is not deployed at all.

**Why `prod-sim` is manual.** It is the environment the promotion and rollback
exercises run in, and the exercise is meaningless if the change applies itself.
With auto-sync off, merging to `main` changes Git and nothing else; Argo CD
reports `OutOfSync` and leaves it. That gap between "merged" and "deployed" is
the thing a promotion decision closes, and it is the thing the lab is teaching.
Drift also stays visible long enough to be examined, instead of being
self-healed within a minute. The full reasoning is in the Applicationset file,
in the comment above `syncPolicy`.

**What manual sync does not buy.** Safety. The three namespaces are on one node;
ADR-0008 calls this soft isolation. Manual sync buys a decision point, not
protection.

**What it costs.** Nothing in prod-sim recovers on its own. "Is prod-sim
current?" is a question Git cannot answer without asking Argo CD.

## 5. Drift detection and rollback

**Executed** on 2026-11-25. The results are in `argocd/EVIDENCE.md` §3-§5,
including the timings and the two results that did not match this procedure. The
commands below are kept as the reproducible form.

### 5.1 Drift, detected

```bash
# Record the starting point.
git -C . log -1 --format=%H
kubectl -n argocd get application dev -o jsonpath='{.status.sync.status}{"\n"}'
# expect: Synced

# A real change in Git: one replica more in the dev overlay.
#   overlays/dev/kustomization.yaml -> value: 1 becomes 2
# Commit it, do NOT push (the repository is local-only) — but the controller
# reads the remote, so for a local-only exercise point the Application at a
# local Git server or push to a branch the controller can see. This is the one
# prerequisite the lab has not solved, and it is called out rather than hidden.
```

With `automated.selfHeal: true` on `dev`, the window in which `OutOfSync` is
visible is short. To see drift before it is corrected, force a refresh and read
the status:

```bash
kubectl -n argocd annotate application dev \
  argocd.argoproj.io/refresh=normal --overwrite
kubectl -n argocd get application dev -o jsonpath='{.status.sync.status}{"\n"}'
# expect: OutOfSync

# The diff, from a read-only project role — ADR-0005 decision 5.
argocd app diff dev
```

For `prod-sim` no refresh trick is needed: manual sync means `OutOfSync` persists
until someone syncs.

```bash
kubectl -n argocd get application prod-sim -o jsonpath='{.status.sync.status}{"\n"}'
# expect: OutOfSync, and still OutOfSync a minute later
```

### 5.2 Sync, and confirm

```bash
time argocd app sync dev
kubectl -n argocd get application dev -o jsonpath='{.status.sync.status}{" "}{.status.health.status}{"\n"}'
# expect: Synced Healthy
```

### 5.3 Rollback, timed

```bash
git -C . log --oneline -3
time git revert --no-edit HEAD      # or: git reset --hard <prior>, never on a shared branch
kubectl -n argocd annotate application dev argocd.argoproj.io/refresh=normal --overwrite
# dev auto-syncs; prod-sim needs a sync:
argocd app sync prod-sim
kubectl -n argocd get application prod-sim -o jsonpath='{.status.sync.status}{" "}{.status.health.status}{"\n"}'
# expect: Synced Healthy, and the replica count back to the previous value
kubectl -n aegis-prod-sim get deploy aegis-api -o jsonpath='{.spec.replicas}{"\n"}'
```

A rollback that takes longer than two minutes is a finding, not a rounding
issue — the repository rule is "under two minutes and measured, not assumed".

**Measured on 2026-11-25: Argo CD reacted to the revert in 3 seconds; end to end
from publishing the commit to the cluster restored took 4m50s.** The gap is the
laboratory Git source caching revisions and needing a forced refresh, not the
controller. Full numbers in `argocd/EVIDENCE.md` §4.2.

### 5.4 A failed sync must be a metric

ADR-0005 decision 4: the failure must be visible without anyone opening the UI.

```bash
# The metric exists and carries the state.
kubectl -n argocd port-forward svc/argocd-application-controller-metrics 8082:8082 &
curl -s localhost:8082/metrics | grep argocd_app_info
# expect one line per Application, e.g.
# argocd_app_info{health_status="Healthy",name="dev",...,sync_status="Synced"} 1
```

Induce a failure that Argo CD will report — a manifest referencing a nonexistent
image tag digest is the cheapest:

```bash
# Point a resource at something that cannot be applied, commit, then:
argocd app sync dev --grpc-web
kubectl -n argocd get application dev -o jsonpath='{.status.operationState.phase}{"\n"}'
# expect: Failed
curl -s localhost:8082/metrics | grep -E 'argocd_app_info|argocd_app_sync_total'
# expect argocd_app_info health_status="Degraded";
# and argocd_app_sync_total{phase="Failed"} incremented
```

The alert rules are in `argocd/applications/monitoring/rules/argocd-sync.rules.yaml`:

| Alert | Fires on | Severity |
| --- | --- | --- |
| `ArgoCdAppUnhealthy` | `argocd_app_info{health_status=~"Degraded\|Missing"}` for 5m | warning |
| `ArgoCdSyncOperationsFailing` | `increase(argocd_app_sync_total{phase=~"Failed\|Error"}[10m]) > 0` | warning |
| `ArgoCdAppDrifted` | `OutOfSync` 15m **and** `alert_on_drift="true"` | info |
| `ArgoCdMetricsAbsent` | `absent(argocd_app_info)` for 10m | critical |

The last one exists because a scrape that broke is worse than a sync that broke:
with no samples every rule above evaluates to no data and stays quiet.

Measured on 2026-11-25: a sync to a nonexistent revision left
`argocd_app_info{name="prod-sim",phase="Error"} 1` and
`argocd_app_sync_total{name="prod-sim",phase="Error"} 1` readable on
`argocd-application-controller-metrics:8082`. That is the ADR-0005 decision 4
requirement satisfied at the metric layer. **No alert fired**, because:

Those rules are **not loaded by anything yet**. The Prometheus they belong to is
owned by the observability task, and whether it brings the Prometheus Operator
decides whether the rule becomes a `PrometheusRule` custom resource or a
`rule_files` entry. Writing either now would be a guess; `monitoring/README.md`
records both cases. Until then, sync failure is visible as a metric on the
controller's own endpoint and not as an alert.

## 6. NetworkPolicy

`argocd/networkpolicy.yaml` adds a namespace-wide default-deny on ingress **and**
egress. The chart has no egress policy, so without it every Argo CD pod could
reach anything in the cluster and the internet.

Two properties worth knowing before debugging a sync timeout:

1. **Egress to TCP 443 is open to any destination.** A NetworkPolicy can filter
   by address, not by hostname, so "Git over HTTPS" becomes "anything over
   HTTPS". Cilium's `toFQDNs` would narrow it to `github.com`; that is not used
   because the policy would then depend on Cilium being the dataplane.
2. **The metrics ingress is narrowed to `aegis-platform`.** The chart's own rule
   admits `namespaceSelector: {}`, which is the whole cluster on a port with no
   authentication. This file replaces that intent.

## 7. What is deliberately not GitOps-managed

**Cilium.** Reconciling the CNI from the controller that depends on the CNI is a
circular dependency with no safe failure mode: a bad Cilium sync removes the
packet path the controller needs in order to roll it back. Cilium is installed
and upgraded by its own task. See `argocd/applications/platform.yaml`.

**The Argo CD installation itself.** The chart is installed by `helm`, and the
values are Git. This is the ADR-0005 bootstrap consequence: the controller is
bootstrapped once and then owns its own desired state. It is not self-hosting,
and pretending otherwise would mean a broken Argo CD needs a broken Argo CD to
fix it.

## 8. Upgrade path

ADR-0005 decision 6: one minor at a time, CRDs from the chart's `crds/` before
the controller.

```bash
helm search repo argo/argo-cd --versions   # pick the next minor, not the latest
helm diff upgrade argocd argo/argo-cd --version <next> -f argocd/bootstrap/values.yaml   # needs helm-diff, which is absent
```

`helm-diff` is not installed here, so the dry run is instead:

```bash
helm template argocd argo/argo-cd --version <next> -n argocd \
  -f argocd/bootstrap/values.yaml > /tmp/next.yaml
diff -u /tmp/argocd-rendered.yaml /tmp/next.yaml | less
```

Then update `image-pins.yaml`, run `tools/verify-argocd.sh`, and only then
`helm upgrade`. A verify failure is the point: it means an image changed and the
pin table did not.

## 9. Residual risks

| Risk | Status |
| --- | --- |
| Image references are tags, not digests, at the API server | **Not mitigated.** No admission policy exists |
| `argocd-server` ingress is unrestricted inside the namespace | Accepted; the only reachable path is a port-forward |
| Egress 443 is open to the internet | Accepted, documented in §6 |
| Rendered output is not schema-validated against a cluster | `kubectl --dry-run` needs an API server; measured refusal, so absent |
| Rollback end-to-end exceeded two minutes | **Measured 4m50s.** Cause was the lab Git source caching revisions, not the controller. See `argocd/EVIDENCE.md` §4.2 |
| Redis is a single pod with no persistence | Accepted; it is a cache |
| Repository is local-only, so the controller cannot fetch it | **Worked around, not solved.** A lab-only in-cluster Git source (`argocd/lab/`) serves a snapshot. Deleted when the repository is pushed |
| The alert rules are not loaded by any Prometheus | **Open.** Sync failure is proven as a metric, not as a firing alert |
