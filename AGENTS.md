# Agent instructions — aegis-gitops

This repository is the single source of truth for the cluster's desired state. **No manifests exist yet.**

## Before you write anything

1. `aegis-project/coordination/APPROVALS.md` — is this task approved?
2. `aegis-project/docs/adr/0005-gitops-controller.md` — the controller is **not chosen yet**. Do not install one on your own initiative.
3. `aegis-project/docs/architecture/DELIVERY_AND_SECURITY.md` — the promotion and rollback model.

## Boundaries

You may:

- write manifests, overlays, Helm values, policy resources and documentation;
- pin a chart or image version, recording the source and date.

You may not:

- install a second reconciler for any resource type;
- add an ingress or gateway before ADR-0006 is accepted;
- commit a secret value, a kubeconfig, or a rendered manifest containing one;
- reference a mutable tag;
- disable a policy to make a workload fit — add an expiring, owned exception instead;
- create a cloud resource. `Service type=LoadBalancer` and PVCs create real billable objects; use them deliberately and record it.

## Non-negotiables

- **Digest, not tag.** `image: repo@sha256:…` everywhere.
- **Requests and limits** on every container.
- **Readiness reflects dependencies; liveness does not.** Getting this wrong causes a restart loop during a dependency outage, which turns a degradation into an incident.
- **Default-deny network policy** per namespace, with explicit allows for DNS, telemetry and data.
- **Pod Security Standards `restricted`** on application namespaces.
- **One writer per field.** If the HPA owns replicas, the overlay sets the bounds and nothing else.

## Local profile

The lite profile (single-node k3d, no Argo CD, no policy enforcement) exists for 16 GB laptops. If you use it, the evidence produced is weaker. Say which profile you ran.

## Handoff

Record the rendered diff (`kubectl diff -k …`) or the reconcile result, plus any resource that will cost money. "Applied successfully" is not evidence that the cluster converged.
