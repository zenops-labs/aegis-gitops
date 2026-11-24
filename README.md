# aegis-gitops

The desired state of everything inside the cluster, reconciled from Git.

**Status: partial.** The three environment namespaces render with `kubectl kustomize overlays/<env>`; nothing has been applied and no cluster exists. What the manifests deliberately do not do is recorded in [`REMAINING_WORK.md`](REMAINING_WORK.md).

## Responsibility

| Owns | Does not own |
| --- | --- |
| All Kubernetes objects after bootstrap | cloud resources (that is `aegis-infrastructure`) |
| Environment overlays and image digests | image builds (those are the service repositories) |
| Platform add-ons: policy, monitoring, GitOps itself | the choice of controller (ADR-0005) |
| Promotion between environments | the promotion approval policy (that is a process decision) |

After bootstrap, **no manual `kubectl apply` is part of delivery**. A manual apply is a debugging tool, and anything applied that way is drift.

## Layout

```
base/                          what all three environments share
  namespaces.yaml              the namespace and its Pod Security labels
  network/                     default-deny plus DNS, telemetry and data allows
  rbac/                        service accounts, per-namespace Roles and bindings
  tenancy/                     ResourceQuota and LimitRange
  workload/                    the reference workload: one Deployment, one Service
overlays/dev|staging|prod-sim/ the differences that matter: namespace, quota, replicas, env
```

`base/` is namespace-neutral: each overlay's `namespace:` field supplies the name,
and Kustomize refuses to render an overlay that omits it. Overlays are plain
Kustomize patches, not Helm values; a chart would add a templating layer nothing
here needs.

## Verification

```bash
for env in dev staging prod-sim; do kubectl kustomize "overlays/$env" >/dev/null; done
ruby tools/verify-overlays.rb      # asserts the policy rules in the rendered output
```

`tools/verify-overlays.rb` checks the rules that fail silently: a default-deny with
no allow rule, requests and limits on every container, a digest rather than a tag,
liveness that does not touch a dependency, exactly one writer for `replicas`, and no
`ClusterRole` or `LoadBalancer`. It uses `kubectl` and the Ruby that ships with macOS.

`kubectl apply --dry-run=client -k` needs a reachable API server for discovery, so it
is **not** part of this check and must not be reported as passing without one.

Rendering is not deployment, and a render is not a reconcile. Record which one you did.

## Rules

1. Promotion is a **digest change**, not a tag rebuild.
2. Rollback is a Git revert. It must take under two minutes and that is measured, not assumed.
3. Auto-sync is disabled in `prod-sim`; promotion there is a deliberate act.
4. Policy is enforced only after an audit period, and each enforcement is demonstrated by a denial.
5. Resource requests and limits on every container. A manifest without them is rejected by policy, locally as well as in CI.
6. One ingress/gateway implementation, chosen by ADR-0006. Not two.
7. No secret values in this repository. References only.

## Environments

| Overlay | Purpose | Auto-sync | Human role |
| --- | --- | --- | --- |
| `dev` | iteration | yes | may deploy |
| `staging` | promotion target | yes | may promote |
| `prod-sim` | production-like drills | no | read-only; promotion is deliberate |

Three overlays on one cluster is soft isolation. See `aegis-project/docs/adr/0008-environment-isolation.md`. The auto-sync column describes intent, not configuration: no controller is installed (ADR-0005), so auto-sync exists nowhere yet.

## Canonical context

- Delivery and supply chain: `aegis-project/docs/architecture/DELIVERY_AND_SECURITY.md`
- Telemetry: `aegis-project/docs/architecture/TELEMETRY.md`
- Environments: `aegis-project/docs/adr/0008-environment-isolation.md`
- Control matrix: `aegis-project/docs/security/CONTROL_MATRIX.md`

## Licence

Apache-2.0. See `LICENSE` and `NOTICE`.
