# aegis-gitops

The desired state of everything inside the cluster, reconciled from Git.

**Status: scaffold only.** No manifests exist. No cluster exists yet.

## Responsibility

| Owns | Does not own |
| --- | --- |
| All Kubernetes objects after bootstrap | cloud resources (that is `aegis-infrastructure`) |
| Environment overlays and image digests | image builds (those are the service repositories) |
| Platform add-ons: policy, monitoring, GitOps itself | the choice of controller (ADR-0005) |
| Promotion between environments | the promotion approval policy (that is a process decision) |

After bootstrap, **no manual `kubectl apply` is part of delivery**. A manual apply is a debugging tool, and anything applied that way is drift.

## Planned layout

```
bootstrap/           one-time install of the GitOps controller and policy engine
clusters/local/      the k3d cluster's applications
clusters/eks-lab/    the future cloud cluster
base/                shared manifests per service
overlays/dev|staging|prod-sim/   the differences that matter: replicas, limits, digests, env
platform/            policy, monitoring, secrets sync, priority classes
```

Helm for third-party charts, Kustomize overlays for our own manifests. Pin every chart version and every image digest; never `latest`.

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

Three overlays on one cluster is soft isolation. See `aegis-project/docs/adr/0008-environment-isolation.md`.

## Verification

```bash
# Not yet runnable. Once manifests exist:
kubectl kustomize overlays/dev >/dev/null      # renders without error
kubectl diff -k overlays/dev                    # shows intended drift only
```

Rendering is not deployment. Record which one you did.

## Canonical context

- Delivery and supply chain: `aegis-project/docs/architecture/DELIVERY_AND_SECURITY.md`
- Telemetry: `aegis-project/docs/architecture/TELEMETRY.md`
- Environments: `aegis-project/docs/adr/0008-environment-isolation.md`
- Control matrix: `aegis-project/docs/security/CONTROL_MATRIX.md`

## Licence

Apache-2.0. See `LICENSE` and `NOTICE`.
