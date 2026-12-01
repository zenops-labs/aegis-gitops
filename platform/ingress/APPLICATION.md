# What an Ingress would need

**Status:** Draft, 2026-12-01. An assessment written for the owner. It deploys
nothing, and no Ingress resource exists in this repository.
**Next action:** the owner decides ADR-0006 (it is still Proposed). If an
exposure model is accepted, the Ingress is written against the answers in §2 and
§5 below, not against this note.

This file exists because the controller and the Ingress are one design with two
halves, and the half that creates a billable AWS object must not arrive by
accident. It records what the other half would look like, so the decision is
made with the numbers in front of it.

## 1. Why there is no Ingress here

ADR-0006 is Proposed. It says the current state is port-forward and in-cluster
DNS only: no ingress controller, no gateway, no load balancer. An Ingress
resource would create an ALB within seconds of a sync, and an ALB bills per hour
plus per LCU for as long as it exists. The same document's rule 6 in the README
says one exposure implementation and not two. Writing the Ingress "to have it
ready" would make the decision by default, which is the anti-pattern ADR-0006's
own alternatives table rejects.

So the controller's values exist (`values.yaml`), the Ingress does not, and this
note is the boundary.

## 2. The IngressClass

```yaml
spec:
  ingressClassName: alb
```

`alb` is the chart's default (`ingressClass: alb` in the upstream values, left
at its default in `values.yaml`) and the chart creates the `IngressClass` object
with that name. Spelling it in `spec.ingressClassName` rather than in a legacy
`kubernetes.io/ingress.class` annotation is deliberate: the annotation is
deprecated, and the field is what the API server validates against.

There must be exactly one controller satisfying that class. A second ingress
controller in the same cluster would write the same traffic-management objects,
which is the two-writers failure the whole repository is built around.

## 3. The annotations an ALB needs

These go on the Ingress. Annotation semantics below are quoted from the
controller's own annotation reference for v2.7 (the appVersion of chart 1.7.2),
read 2026-12-01.

| Annotation | Value | Why |
| --- | --- | --- |
| `alb.ingress.kubernetes.io/scheme` | `internet-facing` | The annotation's own wording for a public ALB. The default is `internal`, so omitting it yields a private load balancer that resolves from inside the VPC and from nowhere else. |
| `alb.ingress.kubernetes.io/target-type` | `ip` | Registers pod IPs directly instead of the node's NodePort. It is also what allows the Service to stay `ClusterIP` (see §4). It requires a CNI that gives pods routable VPC addresses, which the VPC CNI does; with a bridged CNI such as Cilium's default mode the targets are pod addresses the VPC does not route. This is the annotation with the most hidden dependency. |
| `alb.ingress.kubernetes.io/healthcheck-path` | `/readyz` for the API | The ALB must probe the endpoint that reflects dependencies, not `/` and not the process-liveness path. A target group that health-checks `/healthz` keeps a pod registered that cannot serve. |
| `alb.ingress.kubernetes.io/healthcheck-protocol` | `HTTP` | The backends speak plain HTTP behind the ALB; TLS terminates at the ALB. |
| `alb.ingress.kubernetes.io/success-codes` | `200` | Makes the check explicit; a target group left on a range would call a redirect healthy. |
| `alb.ingress.kubernetes.io/listen-ports` | `[{"HTTP": 80}]` | Only 80. An HTTPS listener needs a certificate ARN, and there is no domain (R-018), so there is no certificate. |
| `alb.ingress.kubernetes.io/inbound-cidrs` | a deliberate list | The default is `0.0.0.0/0`: the API would be open to the internet. R-018 and the threat model require a narrower source, and "internet-facing" describes the ALB's subnet placement, not who may reach it. |
| `alb.ingress.kubernetes.io/group.name` | one group name | All Ingresses that should share one ALB. This matters because a second ALB is a second hourly charge. It is also a trust boundary: anyone with rights to create an Ingress in the group can add rules to it. |

Two things deliberately absent:

- `alb.ingress.kubernetes.io/certificate-arn`. It implies a certificate, which
  implies a domain or an ACM-issued name. R-018 removed the custom domain. A
  credential-shaped note: the ARN is an account-scoped identifier and does not
  belong in this repository either.
- `alb.ingress.kubernetes.io/tags`. The controller's `defaultTags` in
  `values.yaml` already carry `project`, `owner`, `env` and `expiry` onto every
  resource it creates. Setting them again per-Ingress is a second source for
  the same fact.

## 4. The three services it would front

Not all three should be behind one ALB. They differ in protocol and in who is
allowed to call them.

| Service | Port | Would it be fronted? | Why |
| --- | --- | --- | --- |
| `aegis-api` | 8080 (`http`) | **Yes**, as the only path. | It is the external REST edge; it is the only service designed to be called from outside the cluster. `/readyz` is its health-check path. || `aegis-shipment` | 50051 (`grpc`) | **No.** | It is a domain service called only by `aegis-api` over gRPC in the same namespace, and `base/network/25-allow-api-to-shipment.yaml` admits ingress from nothing else. Exposing it would make the API's business logic callable while bypassing the API. |
| `postgres` | 5432 | **No, never.** | It lives in `aegis-data`, its NetworkPolicy admits only the three application namespaces, and it holds no TLS. An internet-reachable database is a finding, not a design. |

One Ingress, one rule, one backend:

```yaml
spec:
  ingressClassName: alb
  rules:
    - http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: aegis-api
                port:
                  name: http
```

`target-type: ip` is why the Service can stay `ClusterIP`. The controller
registers pod addresses directly and does not need a NodePort or a
`LoadBalancer` Service, so ADR-0006's "no second exposure object" still holds
with an Ingress in place.

## 5. What is missing before this could be written, let alone deployed

| Missing | Consequence |
| --- | --- |
| ADR-0006 accepted | No Ingress until it is. |
| A Pod Identity association for `kube-system/aws-load-balancer-controller` | Without it the controller has no AWS credentials and creates nothing; it fails closed with `AccessDenied`, which is correct but reads like an outage. That object is being created in `aegis-infrastructure`. |
| An EKS cluster, with VPC subnets tagged for discovery, at least two in different AZs | An ALB needs two subnets in two AZs. There is no cluster to deploy to. |
| An allowed source CIDR for `inbound-cidrs` | See §3. The default would expose the API to the internet. |
| An approved spend ceiling | An ALB bills per hour plus per LCU. The ceiling comes from aegis-infrastructure's cost approval. |
| Cloud-native pods, not Cilium-overlay pods | `target-type: ip` registers pod IPs the VPC must route to. ADR-0009 selects Cilium; the lab runs it in tunnel mode (`routingMode: tunnel`, `infra/local/cilium/values.yaml`), where pod addresses exist only inside the tunnel. With ALB ip targets in that mode the targets are unreachable, which the load balancer reports as unhealthy targets, not as a misconfiguration. Which mode EKS runs is a decision outside this repository. |
| A readiness endpoint that means something | `/readyz` may check Postgres; `aegis-api` does not implement it yet (`REMAINING_WORK.md`). An ALB health-checking a handler that does not exist removes every target. |

Until those are settled, the honest state is: controller values written, no
Ingress, no load balancer, nothing billable.
