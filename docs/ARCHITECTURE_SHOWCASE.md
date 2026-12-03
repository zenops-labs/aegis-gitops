# Architecture showcase

**Status:** `Verified` for the diagram, the cost table, the resource findings and
the network-policy behaviour (all reconciled against the live cluster or the
account on 2026-12-02 and 2026-12-03). `Draft` for anything labelled as an
estimate.
**Next action:** when `metrics-server` is installed, replace §5 with numbers.

What this document is for: one readable account of what actually runs, what it
costs, and what went wrong building it. Every figure states where it came from.
Nothing here is a benchmark that was not measured.

---

## 1. What is deployed

```mermaid
flowchart TB
    user["Operator laptop"]

    subgraph aws["AWS account, ap-southeast-2"]
      subgraph vpc["VPC 10.0.0.0/16, two AZs"]
        direction TB
        subgraph pub["Public subnets, tagged kubernetes.io/role/elb"]
          alb["ALB, internet-facing, target-type ip"]
          nat["NAT gateway, one, shared"]
        end
        subgraph priv["Private subnets, tagged internal-elb"]
          direction TB
          subgraph eks["EKS control plane 1.34, authenticationMode API_AND_CONFIG_MAP"]
            nodes["3 x t4g.small Graviton Spot nodes, AL2023_ARM_64_STANDARD"]
          end
          nodes --> pods
          subgraph pods["Pods"]
            direction TB
            subgraph nsdata["namespace aegis-data, PSS restricted"]
              pg["PostgreSQL 16 alpine, arm64, uid 70"]
              nats["NATS 2.11 with JetStream"]
            end
            subgraph nsenv["aegis-dev / aegis-staging / aegis-prod-sim, PSS restricted"]
              api["aegis-api"]
              ship["aegis-shipment"]
            end
            subgraph nsargo["namespace argocd"]
              argo["Argo CD 3.6.2, five pods"]
              cmp["CMP sidecar: kustomize build piped to sed"]
              cmpenv[("Secret aegis-repo-env")]
            end
            lbc["AWS Load Balancer Controller v2.7.2"]
          end
        end
      end
      subgraph registries["Regional services"]
        ecr["ECR, nine repositories, immutable tags"]
        podid["EKS Pod Identity"]
        kms["KMS key for secrets, images, logs"]
      end
    end

    user -->|"HTTP, Host aegis-dev.aegis.invalid"| alb
    alb -->|"ip targets, NetworkPolicy still applies"| api
    api -->|"gRPC 50051"| ship
    api --> pg
    ship --> pg
    ship --> nats
    podid -->|"role for kube-system / aws-load-balancer-controller"| lbc
    lbc -->|"creates and owns"| alb
    cmp --> cmpenv
    argo --> cmp
    argo -->|"renders manifests for"| nsenv
    cmp -->|"pulls"| ecr
    nodes -->|"egress through one NAT"| nat
    kms -.->|"encrypts"| ecr
```

Notes on the diagram, because a picture compresses away the parts that matter:

- **One NAT gateway, not one per AZ.** ~$1.27/day instead of ~$2.54, and the
  trade is stated rather than hidden: it is a single egress failure domain, and
  nodes in the second AZ pay the cross-AZ rate to reach it.
- **`target-type: ip`, not `instance`.** The ALB registers pod addresses, so
  traffic from the ALB passes through the pod's own NetworkPolicy. With
  `instance` targets the ALB reaches the node and the source address no longer
  identifies the client — the default-deny policy would then have to admit the
  node CIDR on the application port, which is a wider hole than the one it
  avoids.
- **The CMP sidecar, not `buildEnvironment`.** The account ID is substituted at
  render time from a Secret. `kustomize.buildEnvironment` cannot do it; the
  exact failure is in §3.
- **The control plane has `endpoint_public_access = true`** with
  `public_access_cidrs` restricted to one operator address. That is a lab choice
  for a laptop operator, and the variable's own validation refuses `0.0.0.0/0`.

### 1.1 Measured shape

| Fact | Value | Source |
| --- | --- | --- |
| Kubernetes version | `1.34` | `aws eks describe-cluster` |
| Node group | `lab-aegis-default-d3525a32c955710a4bf9ac76e5`, `ACTIVE` | `aws eks describe-nodegroup` |
| Node group AMI type | `AL2023_ARM_64_STANDARD` | same |
| Node capacity type | `SPOT` | same |
| Node scaling | min 1, desired 3, max 4 | same |
| Node disk | 20 GiB gp3 each | same |
| Launch template | `lab-aegis-nodes-7a70cfdd90c87d33be817474bc` | same |
| Instance metadata | `HttpTokens=required`, hop limit `1`, endpoint `enabled` | `aws ec2 describe-instances` on all three |
| Instance security groups | the EKS cluster group only (the ID is not recorded in this repository) | same |
| NetworkPolicy enforcement | `vpc-cni` add-on `v1.22.4-eksbuild.14`, `enableNetworkPolicy=true`; enforced by the `aws-eks-nodeagent` container (`aws-network-policy-agent:v1.4.0-eksbuild.4`) in `aws-node` | `aws eks describe-addon`; `kubectl -n kube-system get ds aws-node`; `tools/verify-network-policy.sh` for the packet result |
| Pods allocatable per node | **11** | `kubectl get nodes -o wide` |
| Pods running, all namespaces | **28** of 33 slots | `kubectl get pods -A` |
| Authentication mode | `API_AND_CONFIG_MAP` | `aws eks describe-cluster` |

```
$ kubectl get pods -A --no-headers | awk '{c[$1]++} END {for(n in c) print n, c[n]}'
aegis-data 2   aegis-dev 2   aegis-prod-sim 3   aegis-staging 4
argocd 5       kube-system 12
```

---

## 2. FinOps

Prices are published AWS on-demand rates for `ap-southeast-2`, accessed
2026-12-01, and reconciled here against
`aegis-project/docs/finops/VALIDATION_WINDOW_COST.md`. That document is the
authority; this table follows it and records where the live cluster differs.

| Component | Rate | Per hour | Per day | Per 2 days |
| --- | --- | --- | --- | --- |
| EKS control plane | $0.10/hr flat | $0.10 | **$2.40** | **$4.80** |
| **3** x `t4g.small` Spot | ~$0.0104/hr each | $0.031 | **$0.75** | **$1.50** |
| NAT gateway | $0.048/hr | $0.048 | **$1.15** | **$2.30** |
| Public IPv4 on the NAT EIP | $0.005/hr | $0.005 | **$0.12** | **$0.24** |
| ALB, 1, including a minimal LCU charge | $0.0225/hr + LCU | ~$0.026 | **$0.62** | **$1.24** |
| EBS, 3 x 20 GiB gp3 | $0.08/GiB-month | ~$0.007 | **$0.16** | **$0.32** |
| ECR storage, 6 images, ~0.38 GB | $0.10/GiB-month | <$0.001 | **$0.01** | **$0.02** |
| KMS key, one | $1.00/month | ~$0.001 | **$0.03** | **$0.06** |
| CloudWatch logs, 7-day retention | $0.50/GiB | ~$0.001 | **$0.02** | **$0.04** |
| RDS | not provisioned | $0 | **$0.00** | **$0.00** |
| **Subtotal** | | **~$0.233/hr** | **~$5.60** | **~$11.21** |
| NAT data processed | $0.048/GB + cross-AZ | — | — | **~$0.03** |
| **Total** | | | **~$5.60** | **~$11.24** |

Against the approved **$15.00** ceiling: a tidy two-day window is **75%**, and a
tidy three-day window is **112% — over**. Two days is the plan.

### 2.1 Where this table differs from the finops document, and why

The node count moved from two to three after the first real apply proved that two
`t4g.small` nodes cannot hold the stack (§3, VPC CNI pod density). That is +$0.25
per day, and it is the only difference that costs anything. The rest:

| Line | Finops document | This table | Reason |
| --- | --- | --- | --- |
| Nodes | 2 x `t4g.small` | 3 x `t4g.small` | 11 pods per node; the stack needs ~33 slots and had 22 |
| EBS | 2 x 20 GiB | 3 x 20 GiB | one volume per node |
| ALB | ~$0.55/day | ~$0.62/day | $0.54 hourly + ~$0.08 LCU. LCU is workload-dependent and this is an allowance, not a measurement |
| ECR storage | 2 images, ~128 MB | 6 images, ~0.38 GB | three namespaces x two services; measured image sizes below |

The `t4g.small` Spot rate is the one number in this table not taken from a
published price page: it is the document's figure, and Spot prices move. Treat
every per-day figure as accurate to about ten percent and the *ranking* of
components as exact.

### 2.2 The image-pull volume, and why the NAT line is negligible

An earlier draft of the cost model was costed against a **150 GB** image-pull
assumption, which put the two-day total at **$17.71 — 118% of the ceiling**. That
number was invented and it was wrong by roughly 1200x.

The images are **57.1 MB** (`aegis-api`) and **70.5 MB** (`aegis-shipment`),
measured with `docker images`. A first deployment pulls each onto each node;
three nodes and two images is **6 pulls, about 0.38 GB**, which is **under two
cents** at $0.048/GB plus cross-AZ. A pod restart is served from the node's
image cache and does not traverse NAT again; only node replacement does.

So NAT data is negligible **provided nothing else egresses**. The stated limit
is worth repeating: a two-day window stays inside $15.00 while NAT data stays
under about **98 GB**, which is roughly 250x the realistic image traffic. It
stops being true the moment someone streams logs out of the cluster, pulls a
large third-party image, or leaves a chatty client against the API.

### 2.3 The three things that would still break the estimate

1. **A second ALB.** Each is ~$0.62/day. Today only `aegis-dev` has an Ingress;
   giving `staging` and `prod-sim` their own would add ~$1.24/day, which is 8% of
   a two-day window and takes `prod-sim` from a risk to a line item.
2. **NAT data above ~98 GB.** Not the images: anything else that egresses.
3. **Forgetting the teardown.** At ~$5.60/day the stack breaches $15.00 inside
   three days, and a survivor is worse than a slow start: see
   `docs/DEPLOYMENT_EKS.md` §9 for the per-day cost of each leftover.

---

## 3. Lessons learned

Each of these was an error observed while building this deployment. They are
here with the message that was seen and the change that fixed it. Where a message
is quoted, it is quoted as it appeared; where a message is reconstructed from the
code comment that records it rather than from a terminal capture, that is said.

### 3.1 arm64 AMI pinning — the instance type is not the architecture

`t4g.small` is a valid Graviton instance type, and the root and the module both
validate the instance-type string against a Graviton family list. With
`ami_type` unset, EKS defaults the node AMI to `AL2023_x86_64_STANDARD` and then
refuses its own default:

```
InvalidParameterException: Node group instance type t4g.small is not
compatible with the requested amiType AL2023_x86_64_STANDARD
```

The timing is the expensive part: this is an **apply-time** rejection, and it
arrives **after** the control plane has been created and is billing. Roughly ten
minutes of $0.10/hr had already been spent, and the fix requires nothing more
than setting a field.

Why plan-time validation could not catch it: the Graviton rule inspects one
input, `node_instance_types`, and it is correct — the string is valid. The AMI
architecture is a **second** field, and a plan that is valid can still describe a
combination the API rejects. Validating one input never implies the others agree.

The fix is `ami_type = var.node_ami_type` with a variable whose only legal value
is `AL2023_ARM_64_STANDARD`, so the coupling is stated where the choice is made
rather than left to a default. Confirmed on the live node group:

```
$ aws eks describe-nodegroup --cluster-name lab-aegis --nodegroup-name default
ami: AL2023_ARM_64_STANDARD     capacity: SPOT     types: ["t4g.small"]
```

### 3.2 VPC CNI pod density — two nodes, eleven pods each, a stack that needs 33

A `t4g.small` allocates **11 pods**, a limit set by the ENI and IP address count
for its instance class rather than by CPU or memory. Two nodes therefore offer
**22** pod slots, and the full stack needs roughly **33**: Argo CD is nine
containers across five pods, `kube-system` is twelve pods, and the environments
carry two Deployments each plus a database and a broker.

The symptom is a scheduling failure with nothing to do with the pod that failed:

```
0/2 nodes are available: 2 Too many pods
```

The first victim was the `argocd-redis` init Job, which could not be placed at
all — so Argo CD never became Ready and the failure looked like an Argo CD fault.

The attempted fix made it worse. `ENABLE_PREFIX_DELEGATION=true` on the VPC CNI
is the documented way to raise pod density, and **it did not raise the limit**:
the kubelet computes its pod capacity at node start, and changing the CNI
configuration does not restart the kubelet. Worse, it broke pod networking:

```
failed to assign an IP address to container
```

Two changes were needed and they are the right ones: **three nodes** (33 slots,
which fits with **no headroom** — the 31 running pods and 33 slots above are the
same fact), and `replicaCount: 1` for the ALB controller instead of the chart's
default of 2. A `t4g.medium` is not the equivalent fix: it gives 17 slots and
costs roughly twice as much, so two mediums are both smaller and dearer than
three smalls.

What this means for anyone repeating it: 33 of 33 slots is not headroom, it is a
coincidence. A rolling node replacement has nowhere to put the replacement pods
without `max_size = 4` absorbing it, and that is why the ceiling is four.

### 3.3 ALB `target-type: ip` and `group.name`

**Why `ip`.** With `instance` targets the ALB forwards to the node's NodePort and
the connection to the pod arrives from the node's private address. With `ip`
targets the ALB opens a connection directly to the pod's address. An ALB is a
reverse proxy either way, so the layer-4 source is the **load balancer's** ENI,
not the client's; the client address travels in `X-Forwarded-For`.

What `ip` changes is where those source addresses live, and that is what matters
to a policy. For `instance` targets they are node addresses inside the private
subnets; for `ip` targets they are ALB addresses inside the **public** subnets.
`base/network/40-allow-alb-ingress.yaml` admits the public-subnet supernet on
8080 and nothing else, so the rule is narrower than the node CIDR would have been
and the Service can stay `ClusterIP`: no `NodePort`, no second exposure object.

This was not theoretical for long. The first time enforcement was switched on
there was no such rule, because the policies had never been enforced; see 3.10.

The cost of `ip` is a hidden dependency: it needs a CNI that gives pods
VPC-routable addresses. The VPC CNI does. A bridged or tunnel-mode CNI does not,
and the failure is reported as unhealthy targets rather than as a configuration
error.

**Why three ALBs is the wrong default.** Each ALB bills per hour regardless of
traffic. Three of them — one per environment — is ~**$1.60/day** of load
balancers for three environments nobody is calling. A single **shared ALB** via
`alb.ingress.kubernetes.io/group.name` costs ~$0.55/day and is the obvious
saving.

**The trade-off, stated.** An Ingress group is one load balancer edited by
several Ingress objects. Deleting one environment's Ingress does not delete the
group; it edits the shared ALB's rules. Two consequences follow, and both are
real:

1. Deleting `dev` changes the load balancer that `staging` depends on. A
   namespace-scoped operation has a blast radius outside its namespace, which is
   exactly the property the environment isolation model is built to prevent.
2. Anyone with rights to create an Ingress in the group can add rules to the
   load balancer the others depend on. The group is a **trust boundary**, not
   only a cost optimisation.

The current deployment sidesteps the choice by accident: only `aegis-dev` has an
Ingress, so there is one ALB. That is a gap in the deployment, not a design
decision, and it should be settled deliberately — shared group with a written
ownership rule, or separate ALBs and an honest $1.60/day line.

### 3.4 Argo CD CMP secret injection — `buildEnvironment` is for plugins

The overlays cannot hold an account ID, and something has to substitute it at
render time. Argo CD's `kustomize.buildEnvironment` looks like that something.

It is not. `buildEnvironment` sets environment variables for **kustomize
plugins** — exec plugins declared in `kustomization.yaml` — and it does not
substitute anything in `images:`, `patches:` or any other kustomize field. With
it set and no plugin present, the render succeeds, the literal token reaches the
cluster, and the pod fails as `ErrImageNeverPull` against a host named
`${AWS_ACCOUNT_ID}`.

The working pattern is a **Config Management Plugin sidecar** on the repo server
that runs `kustomize build | sed` with the account ID from a Secret. Three things
about it are easy to get wrong, and each has its own message in
`docs/DEPLOYMENT_EKS.md` §5.2:

- the sidecar needs its own `envFrom`, because `repoServer.envFrom` reaches only
  the main container: `cmp: AWS_ACCOUNT_ID is not set (aegis-repo-env)`;
- `generate.args` must be a **list**, not a YAML scalar, or the plugin is invoked
  with one argument that `sh -c` treats as the whole script;
- `envsubst` is not in the image — `sh: envsubst: not found` — so the first
  working version used `sed`.

The reason `sed` is safe here rather than clever: it matches the literal token,
so no other `${...}` in the rendered manifests is touched.

### 3.5 PSS `restricted` and who owns the data directory

An `emptyDir` mounted into a `restricted` pod is left owned by **uid 0**, with
the gid from `fsGroup` and mode 2777. uid 70 can write in it — and the Postgres
image's entrypoint still runs `chmod` on the directory it was given, which needs
`CAP_FOWNER` when you are not the owner. `restricted` mandates `drop: [ALL]`, so
the capability is not there:

```
chmod: /var/lib/postgresql/data: Operation not permitted
initdb: error: could not change permissions of directory ...
```

`restricted` also refuses adding `CAP_CHOWN` or `CAP_FOWNER` back, so the mode
cannot be repaired by privilege. Two earlier attempts at a fix were both wrong
for exactly this reason.

The fix is to stop asking the entrypoint to chmod a directory it does not own: an
**init container** creates a **subdirectory** under the volume, uid 70 owns it
because uid 70 created it, `PGDATA` points at that subdirectory, and the
entrypoint's `chmod` is then legitimate and succeeds with no capabilities at all.

```
initContainers: prepare-pgdata   busybox, by digest
  mkdir -p /var/lib/postgresql/data/pgdata && chmod 0700 ...
env: PGDATA=/var/lib/postgresql/data/pgdata
```

The constraint that makes this hard is the same one that makes it right:
`restricted` will not let you grant the capability, so the solution has to be a
directory that never needed it.

### 3.6 NetworkPolicy `ipBlock` literals are cluster-specific

Every `ipBlock` in this repository used to carry a literal `10.43.x.x` copied
from a k3d cluster. That is correct on k3s, where the service CIDR is
`10.43.0.0/16` and pods are `10.42.0.0/16`. On EKS the service CIDR is
`172.20.0.0/16` and pods are in the VPC CIDR.

The failure mode is the worst kind: **a literal from the wrong cluster is a valid
policy that denies everything**. It applies without error, the endpoint is simply
unreachable, and the symptom looks like a broken application rather than a policy.

Measured on the live cluster, the EKS values are exactly those:

```
$ kubectl get svc kubernetes -o jsonpath='{.spec.clusterIP}'   -> 172.20.0.1
$ kubectl get svc kube-dns -n kube-system -o jsonpath='{.spec.clusterIP}'
                                                               -> 172.20.0.10
```

The fix is that the values are **data, not constants**, and are substituted at
render time from `aegis-repo-env` alongside the account ID:

```
CLUSTER_SERVICE_CIDR=172.20.0.0/16  CLUSTER_POD_CIDR=10.0.0.0/16
CLUSTER_DNS_IP=172.20.0.10/32
```

`tools/verify-network-cidr.sh` checks every rendered `ipBlock` against the live
cluster, and `tools/verify-overlays.rb` fails on a leftover placeholder, so a
copy to a cluster with a different range fails loudly. Measured on 2026-12-02:
`RESULT: PASS (0 errors, 0 warning(s))`.

### 3.7 The outbox, and idempotency as a constraint

Two decisions that are one decision: the state machine, the event and the
idempotency record are written in **one transaction**.

- **Idempotency is enforced by a unique constraint on `idempotency_key`**, not by
  application logic. A retried request inserts against the same key, the
  constraint refuses the second row, and the service returns the original
  result. Application-level "have I seen this?" logic is a check-then-act race
  across every replica; a constraint is not.
- **Events go to an `outbox` table in the same transaction as the state change.**
  Publishing directly from the handler would create commits that exist in the
  database but have no event, or events for a state change that then rolled back.
  The outbox makes the event and the state change atomic, and a separate
  publisher drains it — which is why NATS is allowed to be ephemeral here
  (`platform/data/nats.yaml`).

The migration `0004_outbox_idempotency_key` is the index that creates the
constraint, and `0003_deferrable_event_fk` has to come after
`0005_migration_role_can_create` — the non-numeric ordering in
`scripts/seed-env.sh` exists because the first attempt at numeric order silently
dropped a deferrable constraint.

### 3.8 `max_connections` — three environments, one database

Three environments share one PostgreSQL. Each service defaults to a pool of 10
connections, so three environments x 10 is 30 before the first replica is ready,
against a stock `max_connections` of **5** once the container's own connections
are counted. The symptom is `PoolTimedOut`, which names neither the pool nor the
database's limit.

Fixed on the **client** side: `AEGIS_DB_POOL_SIZE=5` for `aegis-shipment` in each
environment overlay, so three environments hold 15 connections rather than 30.
That is the half that scales — a fourth environment costs 5 more, not 10.

What is *not* the fix is worth recording too: raising `max_connections` on the
server. An earlier version tried, by overriding the image's `command`/`args`, and
produced

```
could not access the server configuration file
"/var/lib/postgresql/data/pgdata/postgresql.conf": No such file
```

because overriding either half of the entrypoint skips `initdb` entirely. The
official image already defaults `max_connections` to 100; the pressure was never
on the server.

### 3.9 `GRANT role TO other` does not confer table privileges

A per-environment database role was created and made a member of
`aegis_shipment_runtime`, which already holds `SELECT/INSERT/UPDATE`. The service
connected, authenticated, and then failed every query:

```
permission denied for table outbox
```

`GRANT aegis_shipment_runtime TO <role>` grants the right to **`SET ROLE`** to
that role. It does not copy the role's privileges as a grant the server checks on
each statement. Inheriting grants requires `INHERIT` on a role that *is* the
runtime role, and even then `current_user` still needs the privilege itself for
an unqualified relation check.

The fix is explicit, idempotent grants in `scripts/seed-env.sh`:

```sql
GRANT aegis_shipment_runtime TO <role>;
GRANT SELECT, INSERT, UPDATE ON shipment, outbox TO <role>;
GRANT SELECT, INSERT ON shipment_event TO <role>;
GRANT USAGE ON SCHEMA public TO <role>;
```

Upside: it reads like a workaround and is in fact the correct model. A role that
is allowed to read a table should be granted that table; membership is about
acting as another identity, not about acquiring rights.

### 3.10 A NetworkPolicy that nothing enforced is documentation

Every environment namespace carried a `default-deny-all` and a set of narrow
allows. They were listed by `kubectl get networkpolicy`, rendered by Argo CD,
and enforced by **nothing**: the cluster's VPC CNI ran with
`--enable-network-policy=false` and no policy agent existed. The CNI was
self-managed by the EKS bootstrap, not an add-on, so nothing in OpenTofu said
what its configuration was.

The measurement that mattered was a packet, not a listing:

```
aegis-dev -> aegis-staging:50051     open        (it should have been dropped)
aegis-dev -> aegis-dev pod:9999      refused     (nothing listening)
```

Two connections, two different meanings. A refused connection proves the host
answered; an open one proves the isolation claim was false for as long as it had
been written down.

The fix is one add-on, but two things had to be true before it was safe:

1. **The ALB needed an ingress allow.** Default-deny denies ingress, and the
   only ingress rule in the environment namespaces was api -> shipment on 50051.
   Switching enforcement on without `40-allow-alb-ingress.yaml` would have taken
   the only external entry point offline, and the symptom — unhealthy ALB targets
   — points at the load balancer, not at a missing rule.
2. **The api -> shipment policy needed its `ipBlock` as well as its pod
   selector.** The CNI evaluates egress before the service DNAT, so the
   destination it sees is the ClusterIP. A podSelector-only rule is valid and
   drops everything. That constraint was already encoded; it is the reason the
   policies have two peers where a reader expects one.

Adopting the add-on also put the CNI's version under review. It is pinned to the
build that was already running, so the change is one variable — policy on — and
not two.

`tools/verify-network-policy.sh` is the repeatable form of the packet test. It
refuses to run against a context that is not `lab-aegis`, because a green result
against the wrong cluster is worse than no result.

### 3.11 A launch template can make a node group unjoinable

Codifying IMDSv2 meant adding a launch template, and the first version set its
security group to the one `modules/network` exports for nodes. That group exists,
is named `lab-aegis-nodes`, and its description says "ingress from the cluster
group" — but **no ingress rule is ever created for it**.

The node group then sat in `CREATING` for thirty minutes. EKS launched three
instances, terminated and replaced two of them, and the apply ended with:

```
NodeCreationFailure: Instances failed to join the kubernetes cluster
```

Why the group is load-bearing: the API endpoint is private as well as public, and
the public side is restricted to one operator address. A node therefore reaches
the API through the VPC ENIs, which carry the EKS-managed cluster security group.
That group admits 443 from itself and from the ALB group, nothing else. A node in
a different group cannot connect, so it never registers. The audit log confirms
it: the three private addresses never appear as `system:node:...` principals.

The fix was to remove the field, not to add a rule. EKS attaches the cluster
group when the template names none, which is exactly what a node group without a
template already gets — the configuration under which the cluster had been
serving all day. The empty node group is a real defect in `modules/network`; it
is recorded in `docs/DEPLOYMENT_EKS.md` §6.1.2a rather than fixed in the same
change, because a failure caused by two edits cannot be attributed to either.

---

### 3.12 The kernel data plane: from a NetworkPolicy to a `tc` hook

**Status: Verified** on `lab-aegis`, 2026-12-03. Every step below was read from the
live cluster or the node, and the command is named.

A `NetworkPolicy` is an intention. The chain that turns it into a kernel decision
has four links, and each one leaves a visible object:

```
NetworkPolicy (networking.k8s.io/v1)            what the team wrote
   |  policy controller in aws-node
   v
PolicyEndpoint (networking.k8s.aws/v1alpha1)     resolved to pod IPs and host IPs
   |  aws-eks-nodeagent, aws-network-policy-agent v1.4.0-eksbuild.4
   v
BPF programs loaded and maps updated            LoadBpfFile, updateEbpfMap-*
   |
   v
tc filter on each pod ENI, ingress and egress   direct-action, jited
```

**1. The controller resolves selectors to addresses.** `kubectl -n aegis-staging get
policyendpoints -o yaml` shows, for `allow-alb-to-api`, the pod selector, the CIDR,
the port, and two `podSelectorEndpoints` entries that pair each pod's IP with the
host it runs on. The policy names pods; the kernel can only match addresses, so this
translation is what makes enforcement possible at all. Every environment namespace
has its own set of these objects, generated from the policies.

**2. The agent programs the kernel.** The `aws-eks-nodeagent` container runs
privileged with `NET_ADMIN`, and its image is distroless: there is no shell in it.
Its metrics port is `8162`. The eBPF SDK call counters, read from `/metrics` on all
three nodes, show the work it has done: `LoadBpfFile` 14 to 18 times per node,
`attachIngressBPFProbe` and `attachEgressBPFProbe` 7 to 10 times per node, and
`updateEbpfMap-ingress` and `updateEbpfMap-egress` each 126 to 168 times per node.

**3. The kernel holds the hook.** On node `ip-10-0-12-242`, every pod ENI carries a
`tc` filter in both directions:

```
$ tc filter show dev eniaa82c69971c ingress
filter protocol all pref 1 bpf chain 0 handle 0x1 handle_egress direct-action not_in_hw id 104 ... jited
$ tc filter show dev eniaa82c69971c egress
filter protocol all pref 1 bpf chain 0 handle 0x1 handle_ingress direct-action not_in_hw id 103 ... jited
```

`direct-action` means the program returns a verdict itself, with no second
classifier pass. `jited` means the program runs as native code, not interpreted
bytecode. The program is attached to the pod's own interface, so the decision is
made before the packet reaches the pod's network namespace.

**What was not found, and is not claimed.**

- **No per-packet drop counter.** The `:8162/metrics` endpoint exposes policy
  programming latency, policy setup latency, and eBPF SDK call counts. It has no
  counter of dropped or denied packets. A probe that is denied moves none of
  them. The map-update counters did move between two scrapes, but that was pod
  churn from the probe's own pod, not a packet verdict. Drop telemetry is a feature
  this agent version does not expose.
- **No measured `O(1)` claim.** The maps are hash maps, which is why lookup is
  expected to be constant-time on average. That is a property of the data structure,
  not a measurement here, and no benchmark was run.
- **The path `/sys/fs/bpf/globals/aws` does not exist on the node.** The pinned-map
  location was assumed, not found. The maps are reachable through the `tc` programs,
  but their pin path was not identified.
- **The denial is an RST, not a silent drop.** See §3.10 and `verify-network-policy.sh`.

The evidence commands are in `docs/DEMO_SCREENSHOT_GUIDE.md`, section 3.

## 4. Measured latency

Measured from the operator's laptop against the live ALB for `aegis-dev`, over
plain HTTP with the host header the Ingress routes on. Two load balancers
existed during the session, because the Ingress was replaced mid-session, so
both are recorded.

```bash
curl -s -o /dev/null \
  -w '%{time_total} %{time_connect} %{time_starttransfer} %{http_code}\n' \
  -H 'Host: aegis-dev.aegis.invalid' http://<alb-dns-name>/healthz
```

**Load balancer `…-780449199`**, measured while it was the live one:

| Run | Total | Connect | TTFB | Status | Body |
| --- | --- | --- | --- | --- | --- |
| 1 | 0.381 s | 0.202 s | 0.381 s | 200 | `ok` |
| 2 | 0.500 s | 0.247 s | 0.500 s | 200 | `ok` |
| 3 | 0.369 s | 0.184 s | 0.368 s | 200 | `ok` |

`GET /readyz` returned 200 in 0.334 s.

**Load balancer `…-416596192`**, which replaced it minutes later:

| Run | Total | Connect | TTFB | Status |
| --- | --- | --- | --- | --- |
| 1 | 0.518 s | 0.271 s | 0.517 s | 200 |
| 2 | 0.352 s | 0.176 s | 0.352 s | 200 |
| 3 | 0.332 s | 0.166 s | 0.332 s | 200 |
| 4 | 0.331 s | 0.166 s | 0.330 s | 200 |
| 5 | 0.330 s | 0.165 s | 0.330 s | 200 |

`GET /readyz` returned 200 in 0.345 s.

The first request against a fresh load balancer is the slow one (0.518 s); once
the ALB's node is warm the steady state is **0.33 s total, of which 0.165 s is
connect**. The DNS name of the first load balancer no longer resolves, which is
the same fact stated the other way: these numbers belong to a load balancer that
does not exist any more, and re-running them requires re-creating the ALB.

**How to read these numbers, and how not to.** Five sequential samples from one
laptop are not a latency benchmark. What they do show:

- **Connect time is about half of total.** That is not the application: it is
  DNS plus the TCP handshake to a load balancer in Sydney from a laptop. A
  connection-reusing client sees the TTFB figure.
- TTFB and total differ by under 1 ms, so the body is negligible — these are
  status endpoints returning two bytes.
- **This measures the health endpoints, not the API's work.** `/healthz` answers
  without touching PostgreSQL or NATS, by design; that is what makes it the right
  ALB health check and what makes it silent about request latency for a real call.

No load test was run. `k6` is installed, but AEGIS-065 (load baseline and failure
experiments) is `Awaiting approval`, so a benchmark would be work the project has
not authorised. There is therefore **no throughput or p99 figure** for this
deployment, and none is implied.

## 5. Resource usage

**Not measured. `metrics-server` is not installed on this cluster:**

```
$ kubectl top nodes
error: Metrics API not available
$ kubectl top pods -A
error: Metrics API not available
```

Any CPU or memory figure for a running pod would therefore be invented, so none
appears here. What *is* measured, and is the next best thing, is what the
scheduler reserved. `kubectl describe nodes` reports the sum of requests per
node:

| Node | CPU requested | Memory requested |
| --- | --- | --- |
| `ip-10-0-11-208` | 650m (33%) | 448Mi (32%) |
| `ip-10-0-11-224` | 700m (36%) | 550Mi (40%) |
| `ip-10-0-12-64` | 560m (29%) | 534Mi (39%) |

Against **1930m** allocatable CPU and **1399552Ki** (~1.37 GiB) allocatable
memory per node. Requests are what the scheduler promises; they are not what the
processes use, and in this cluster they understate the pressure considerably:

- **Pod slots are the binding constraint, not CPU.** 31 of 33 slots were used
  at the time of measurement (28 pods were running later in the same session,
  as a debug pod completed and a failing deployment was replaced)
  while CPU requests sit at a third of capacity. §3.2 explains why.
- **The Argo CD pods report no requests at all**, although
  `argocd/bootstrap/values.yaml` sets them for every container and
  `helm template` with that file renders them correctly. The installed release
  therefore is not running this file; that is a defect in the deployed state, not
  a measurement, and it is recorded in `docs/DEPLOYMENT_EKS.md` §11.
- **Memory limits are close to the node's allocatable**, so a leak in one pod can
  OOM a neighbour. That is a consequence of a 16-pod sum on a 1.37 GiB node, and
  the reason every manifest carries limits rather than requests alone.

Installing `metrics-server` is the single change that would turn this section
into evidence. It is not installed, and saying so is more useful than a table of
plausible numbers.

---

## 6. What this showcase does not prove

| Not proven | Why |
| --- | --- |
| Resilience to loss of an AZ | Two AZs exist, but one NAT gateway is a single egress failure domain, and the control plane's public endpoint is open to one operator address only |
| Latency under load | No load test run; AEGIS-065 is not approved |
| Actual CPU or memory use | `metrics-server` absent |
| Recovery from loss of the Terraform state | `envs/lab` uses a local backend; losing the state file means re-applying from scratch |
| Durability of the database | `emptyDir`. A pod restart loses every row and the schema, by design, and `scripts/seed-env.sh` rebuilds it |
| GitOps genuinely from GitHub | The controller fetches an unauthenticated in-cluster snapshot (`argocd/lab/`), which exists because the repository is local-only |
| Image immutability at admission | No Kyverno, no digest enforcement at the API server |
| NetworkPolicy beyond TCP | The packet test covers TCP connects between namespaces, to the data plane, and to DNS. UDP, ICMP, host-network pods and node-to-pod traffic are not exercised |
| IMDSv2 against a real SSRF | `HttpTokens=required` and hop limit 1 are read back from the instance, which proves the setting. No application in this stack was made to attempt IMDS access, so the *effect* is asserted from the documented semantics rather than demonstrated |
| The authenticated path in `staging` and `prod-sim` | Both hold a public key with no retained private half, so no token can be minted for them. Only `dev` was proven end to end |

The last two are the ones to fix first if this becomes more than a lab: a
snapshot server with no authentication and an unenforced digest rule are both
stated in `REMAINING_WORK.md`, and both are documented rather than hidden.

## 7. Phase 2 blueprint: progressive canary delivery

**Status: Proposed. Nothing in this section is built or measured.** It describes
the next step after this lab, so a reader can see where the platform goes. Each
claim below is a design intent to be verified before adoption.

Current state: one Argo CD Application per environment, and a rollout that replaces
pods all at once. There is no traffic split and no automatic rollback.

```mermaid
flowchart LR
  ALB[ALB] --> GW[Istio ingress gateway]
  GW -->|90 percent| V1[stable subset, aegis-api v1]
  GW -->|10 percent| V2[canary subset, aegis-api v2]
  V2 --> AR{AnalysisRun<br/>Prometheus error rate and p95}
  AR -->|pass| PROMOTE[weight to 100]
  AR -->|fail| ROLL[weight to 0, stable kept]
```

- **Traffic split.** Argo Rollouts owns the weights and writes them into an Istio
  `VirtualService`. The stable and canary pods are two `DestinationRule` subsets.
- **Automatic rollback.** An `AnalysisRun` queries Prometheus. If the canary's error
  rate or p95 latency breaches the threshold, the weight returns to zero and the
  stable version keeps serving. The metrics this needs already exist in the
  observability stack (§5), but the gate has never run.
- **Blast radius and the database.** A canary that writes a new schema can break
  the stable version too, because both read the same database. The migration must be
  expand, then contract: add the new column or table, deploy code that tolerates both
  shapes, and remove the old shape only after the rollout completes. The outbox table
  is the riskiest place for this, because consumers read it.
- **Ambient or sidecar.** Istio ambient runs a per-node proxy at layer 4 and adds a
  waypoint proxy only where layer 7 is needed. The sidecar model injects a proxy into
  every pod. Ambient is lighter, but it changes where NetworkPolicy and mTLS
  decisions are made, and that interaction with the VPC CNI policy agent (§3.12)
  would have to be tested by packet, as §3.10 requires. Neither option is chosen.
- **Argo CD.** Rollouts and the mesh both mutate fields that Argo CD compares with Git.
  The repository does not yet use `ignoreDifferences` for this. It would be needed,
  and it would be a narrow, named exception, not a blanket setting.
