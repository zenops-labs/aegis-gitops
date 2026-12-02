# aegis-gitops

The desired state of everything inside the cluster, reconciled from Git.

> **New to this project? Start with [`docs/PROJECT_STORY.md`](docs/PROJECT_STORY.md).**
> It follows one shipment request from the load balancer to the kernel, and explains
> why each part exists. The screenshot procedure is in
> [`docs/DEMO_SCREENSHOT_GUIDE.md`](docs/DEMO_SCREENSHOT_GUIDE.md).

**Status: deployed on Amazon EKS** (`lab-aegis`, `ap-southeast-2`). Argo CD reads this
repository from GitHub and reconciles it into four environments: `dev`, `staging`,
`prod-sim` and `platform-data`. The measured state is in
[`docs/DEPLOYMENT_EKS.md`](docs/DEPLOYMENT_EKS.md) and
[`docs/ARCHITECTURE_SHOWCASE.md`](docs/ARCHITECTURE_SHOWCASE.md). What the manifests
deliberately do **not** do is in [`REMAINING_WORK.md`](REMAINING_WORK.md).

The sections below that mention `k3d`, Cilium and an in-cluster snapshot server
describe the earlier local lab. They are kept as history. The EKS deployment does not
use them: it reads GitHub directly, and its data plane is the VPC CNI policy agent.

## Responsibility

| Owns | Does not own |
| --- | --- |
| All Kubernetes objects after bootstrap | cloud resources (that is `aegis-infrastructure`) |
| Environment overlays and image digests | image builds (those are the service repositories) |
| Platform add-ons: policy, monitoring, GitOps itself | the choice of controller (ADR-0005) |
| Promotion between environments | the promotion approval policy (that is a process decision) |

After bootstrap, **no manual `kubectl apply` is part of delivery**. A manual
apply is a debugging tool, and anything applied that way is drift.

## Layout

```
base/                          what all three environments share
  namespaces.yaml              the namespace and its Pod Security labels
  network/                     default-deny plus DNS, telemetry and data allows
  rbac/                        service accounts, per-namespace Roles and bindings
  tenancy/                     ResourceQuota and LimitRange
  workload/                    the reference workload: one Deployment, one Service
overlays/dev|staging|prod-sim/ the differences that matter: namespace, quota, replicas, env

argocd/
  bootstrap/values.yaml        the Helm values: five pods, bounded memory
  bootstrap/image-pins.yaml    tag-to-digest identity table, checked not trusted
  root-app.yaml                the ONE object a human applies
  applications/                what the root Application owns
    project.yaml               the AppProject boundary
    applicationset.yaml        two ApplicationSets, one per sync policy
    platform.yaml              where platform components will be declared
    monitoring/                sync state as a metric, and the alert rules
  networkpolicy.yaml           default-deny for the argocd namespace
  lab/git-daemon.yaml          the snapshot source, for the local exercise only
  EVIDENCE.md                  what was run, and what it showed
```

`base/` is namespace-neutral: each overlay's `namespace:` field supplies the name,
and Kustomize refuses to render an overlay that omits it. Overlays are plain
Kustomize patches, not Helm values; a chart would add a templating layer nothing
here needs.

## Bootstrap

One manual step exists, because a controller cannot apply itself:

```bash
helm repo add argo https://argoproj.github.io/argo-helm
helm upgrade --install argocd argo/argo-cd --version 10.19.0 \
  --namespace argocd --create-namespace \
  --values argocd/bootstrap/values.yaml
kubectl apply -f argocd/root-app.yaml
```

After the second command, Git is the only source of deployed state. Details,
including the two things that must be created in order, are in
[`docs/ARGO-CD_INSTALL.md`](docs/ARGO-CD_INSTALL.md).

## Verification

```bash
for env in dev staging prod-sim; do kubectl kustomize "overlays/$env" >/dev/null; done
ruby tools/verify-overlays.rb      # asserts the AEGIS-058 policy rules
./tools/verify-argocd.sh           # asserts the Argo CD values and the ApplicationSet
```

`tools/verify-overlays.rb` checks the rules that fail silently: a default-deny with
no allow rule, requests and limits on every container, a digest rather than a tag,
liveness that does not touch a dependency, exactly one writer for `replicas`, and no
`ClusterRole` or `LoadBalancer`.

`tools/verify-argocd.sh` renders the chart and asserts the component set, that
requests and limits exist on all six containers, the memory budget, the image pin
table, the absence of Ingress/Gateway/LoadBalancer/PVC, and that the ApplicationSet
produces dev and staging with auto-sync and prod-sim without. It renders the Go
template per overlay through Go's own `text/template`, so a broken template fails
here rather than during a sync.

Both use only what is installed: `kubectl`, `helm`, `go` and the Ruby that ships
with macOS.

`kubectl apply --dry-run=client -k` needs a reachable API server for discovery even
with `--validate=false`, so it is **not** part of these checks and must not be
reported as passing without one.

Rendering is not deployment, and a render is not a reconcile. Record which one you
did.

## Rules

1. Promotion is a **digest change**, not a tag rebuild.
2. Rollback is a Git revert. It must take under two minutes and that is measured,
   not assumed. **Measured 2026-11-25: 4m50s end to end, failing the rule.** The
   cause was the lab source, not the controller; the numbers are in
   `argocd/EVIDENCE.md` §4.2.
3. Auto-sync is disabled in `prod-sim`; promotion there is a deliberate act.
4. Policy is enforced only after an audit period, and each enforcement is
   demonstrated by a denial.
5. Resource requests and limits on every container. A manifest without them is
   rejected by policy, locally as well as in CI.
6. One ingress/gateway implementation, chosen by ADR-0006. Not two. None exists.
7. No secret values in this repository. References only.
8. **No second reconciler.** Argo CD is it. Flux is not installed, not as a test,
   not temporarily.

## Environments

| Overlay | Purpose | Auto-sync | Human role |
| --- | --- | --- | --- |
| `dev` | iteration | yes | may deploy |
| `staging` | promotion target | yes | may promote |
| `prod-sim` | production-like drills | no | read-only; promotion is deliberate |

Three overlays on one cluster is soft isolation. See `aegis-project/docs/adr/0008-environment-isolation.md`.
The auto-sync column is configuration, not intent: it is what the ApplicationSet
produces, and `tools/verify-argocd.sh` keeps it that way.

## Canonical context

- Delivery and supply chain: `aegis-project/docs/architecture/DELIVERY_AND_SECURITY.md`
- Controller decision: `aegis-project/docs/adr/0005-gitops-controller.md`
- Environments: `aegis-project/docs/adr/0008-environment-isolation.md`
- Control matrix: `aegis-project/docs/security/CONTROL_MATRIX.md`

## Licence

Apache-2.0. See `LICENSE` and `NOTICE`.

