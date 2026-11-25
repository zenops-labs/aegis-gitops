# Agent instructions — aegis-gitops

This repository is the single source of truth for the cluster's desired state.

**Argo CD is the selected controller** (ADR-0005, accepted 2026-11-25) and it is
installed on the local cluster. Flux is forbidden — not as a test, not
temporarily, not for one resource type.

## Before you write anything

1. `aegis-project/coordination/APPROVALS.md` — is this task approved?
2. `aegis-project/docs/adr/0005-gitops-controller.md` — Argo CD, and the six
   constraints it must satisfy.
3. `aegis-project/docs/adr/0006-ingress-and-exposure.md` — **unaccepted**. No
   Ingress, no Gateway.
4. `aegis-project/docs/architecture/DELIVERY_AND_SECURITY.md` — the promotion and
   rollback model.
5. `argocd/EVIDENCE.md` — what has actually been run, and what has not.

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

## The Git source is a snapshot, not GitHub

`argocd/lab/git-daemon.yaml` serves a read-only snapshot of this working tree from
inside the cluster, because the repository is local-only and the GitHub remote has
no manifests. It has **no authentication** and must be republished after every
commit. It is not the delivery model; delete it when the repository is pushed and
switch the four `repoURL` values plus the AppProject's `sourceRepos`. Do not let it
become permanent by nobody noticing it.

## Handoff

Record the rendered diff (`kubectl diff -k …`) or the reconcile result, plus any
resource that will cost money. "Applied successfully" is not evidence that the
cluster converged.

Three checks must pass and be quoted with their exit status:

```bash
ruby tools/verify-overlays.rb      # the AEGIS-058 policy rules
./tools/verify-argocd.sh           # the Argo CD values and the ApplicationSet
kubectl -n argocd get applications # the actual reconcile state
```

The third needs a cluster. If there is none, say so and say which two you ran.
