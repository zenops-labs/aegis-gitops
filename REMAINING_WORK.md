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
