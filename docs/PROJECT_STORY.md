# Project Aegis: the whole story, from one HTTP request to the kernel

**Status: Verified** for the lab described here, as of 2026-12-03. Every technical
claim below was checked against the running cluster or the repository. Where the
repository does not support a claim, the story says so.
**Next action:** read it end to end once, then follow the links in each section to
the file that proves it.

---

## The short version

Project Aegis is a small logistics service, a shipment tracker, deployed the way a
real team would deploy it. It has two services, a database, and a message bus. It
runs on Amazon EKS on cheap ARM machines, behind a load balancer, inside isolated
namespaces. Everything in the cluster is described in Git and applied by a
controller. Everything in AWS is described in code and built by a tool. The point of
the project was not the shipment tracker. The point was to find out, by doing it,
which of the usual guarantees are real and which are only written down.

Several were only written down at first. This document is about the difference.

---

## 1. One request, from the edge to the kernel and back

Follow a single `POST /v1/shipments`. It is the request the smoke test sends first.

**Step 1. The request reaches the load balancer.** An AWS Application Load Balancer
sits in the public subnets. It was created by the AWS Load Balancer Controller from
an Ingress object, not by hand. The controller registers the **pod IP addresses**
directly as targets (`target-type: ip`), so the load balancer talks to the pod, not
to a node port. That removes one hop and one place for traffic to be misrouted.

**Step 2. The packet passes the kernel's filter before it reaches the pod.** Every
pod has its own virtual network interface, and the VPC CNI attaches a small eBPF
program to that interface in both directions. The program is compiled from the
policy objects in the cluster. It allows the load balancer's subnet range to reach
`aegis-api` on port 8080, and nothing else. The packet is judged in the kernel, on the
pod's own interface, before the application sees it. §5 explains how that program
gets there.

**Step 3. The edge service checks who is calling.** `aegis-api` is a Rust service. It
is the public face. It verifies a signed JWT (a token) with an RSA **public** key,
which is stored in a Kubernetes Secret. It has no endpoint that mints tokens. The
matching private key stays on the operator's machine. A request without a valid token
returns `401`. `/healthz` and `/readyz` are the only endpoints that do not need one.

**Step 4. The edge calls the domain service.** `aegis-api` calls `aegis-shipment`
over gRPC on port 50051. That call is itself filtered: the policy allows exactly that
pair of pods, and the API-to-shipment rule needs an IP block as well as a label
selector, for a reason §5 gives.

**Step 5. The domain service decides whether the request is legal.** `aegis-shipment`
owns the rules. A place code must be 1 to 8 characters of `A-Z` and `0-9`. A
`reference` must be 4 to 64 characters. A shipment moves through states in one
direction: created, then in transit, then delivered. The service refuses an illegal
move with `409 Conflict`. The smoke test proves this: it asks for delivered to
in-transit, and the answer is 409.

**Step 6. The write is one database transaction.** The new shipment row, the
idempotency record and an event row go into PostgreSQL 16 together, in one
transaction. Either all three exist or none do. This is the part that makes retries
safe, and §6 explains why.

**Step 7. The event leaves through an outbox.** The event row is not sent from the
request handler. A separate publisher reads the outbox table and sends the event to
NATS with JetStream. Sending from the handler would create two failure modes: a row
with no event, and an event for a change that was rolled back.

**Step 8. The response goes back out.** The client gets `201 Created` with the new
shipment. The smoke test then sends the same request again with the same
`Idempotency-Key`. The service returns `200` with the same shipment, not a second one.

**Step 9. The tracking timeline is read back.** `GET .../events` returns the three
events for that shipment, which is the proof that the outbox row was written with the
state change.

Every hop in that list is visible in the cluster today. The smoke test walks all of
them and prints one `PASS` per step. Its output for the live `dev` environment is
8 of 8.

**Where the request came from.** The laptop that ran the smoke test is outside the
VPC. Nothing in the cluster knows about it except the load balancer.

---

## 2. Infrastructure as code, and a $15 ceiling

**The problem.** A cluster you build by clicking in the AWS Console cannot be
reproduced, reviewed, or destroyed cleanly. Nobody can say later what was clicked.

**The tool.** OpenTofu describes the network, the cluster, the node group, the
budget and the load balancer's permissions as code. The root is
`aegis-infrastructure/envs/lab`, and it uses modules for network, cluster, container
registry and budget. Running `tofu plan` shows the exact difference between the code
and AWS. On the live lab it reports no changes, which is the evidence that the code
describes the running system.

**The cost decisions.** The project had a hard ceiling of USD 15 for a validation
window of two to three days.

- **Nodes are `t4g.small` Graviton instances, on Spot capacity.** Graviton is ARM.
  Spot is cheap but can be reclaimed, which the design accepts for a lab. The
  instance type is enforced by a validation rule in the code, so a plan that asks
  for an x86 node fails before it runs.
- **One NAT gateway, not one per zone.** A NAT gateway is billed by the hour. One
  is enough for a lab, and the cost is documented as a trade-off.
- **The database is PostgreSQL in the cluster, not Amazon RDS.** RDS would cost
  more than the whole budget over the window. The trade-off is that the data lives
  on an `emptyDir` volume and is lost when the pod restarts. That is documented, and
  `scripts/seed-env.sh` rebuilds the schema.
- **Three nodes, not two.** A `t4g.small` can host eleven pods, because the number of
  pods a node can run is set by how many network interfaces and IP addresses its
  instance type allows. The full stack needs about 33 pod slots. Two nodes gave 22.
  Three give 33. This was measured, not guessed.

**The budget is a detector, not a control.** An AWS budget sends an email at 50 and
80 percent. It does not stop spending. The only real control is destroying the
cluster. The owner approved a ceiling, not an open-ended apply.

**Clean teardown.** The teardown script has a preview mode that is the default, and
it deletes nothing. Its first step is to delete every Ingress. That is what makes the
AWS Load Balancer Controller remove the ALB. If you destroy the cluster first, the
ALB stays behind and keeps billing by the hour. This was learned the expensive way,
and the script now does it in the right order. The cluster is still running at the
time of writing, because the screenshots come first.

---

## 3. Zero static secrets in the cloud, and a node that cannot be abused

**The problem.** The usual setup gives a pod an AWS access key, stored as a Secret.
Anyone who reads the Secret can use the key from anywhere, and the key lives until
someone remembers to rotate it.

**What we did instead.**

- **Humans and CI get access through EKS access entries.** An access entry maps an IAM
  role to Kubernetes permissions inside the API server. The cluster uses
  `authenticationMode: API_AND_CONFIG_MAP`, which means both systems work. The
  `aws-auth` ConfigMap has not been removed. It still maps the node role to the
  `system:nodes` group, so nodes can join. Operator access does not depend on it.
  Removing `aws-auth` entirely is a later step, and the story does not claim it is
  done.
- **Pods get AWS permissions through EKS Pod Identity.** The AWS Load Balancer
  Controller needs to call AWS. Pod Identity gives its pod a temporary role without
  a key. The older method, IAM Roles for Service Accounts (IRSA), relies on an OIDC
  provider and more trust configuration. Pod Identity is the simpler of the two.
- **The node's metadata service requires IMDSv2 with a hop limit of 1.** IMDSv2
  requires a session token, which a simple request cannot forge. The hop limit of 1
  means only the node itself can reach the metadata address. A pod is one network
  hop further away, so its packets cannot reach it. Without this, a compromised
  application could read the node's IAM role from the metadata address. The setting
  is now codified in a launch template in the infrastructure code. Before that, it
  was EKS's default, which is correct, but nothing in the repository said so.
- **The database password is not in Git.** The runtime role's password is read from
  a Kubernetes Secret at run time. The seeding script refuses to continue if the
  Secret is missing, rather than inventing a password.

**Two things that are still true, and are not hidden.** The JWT signing key's private
half exists only on the operator's machine. That is deliberate. But for a long time
the `staging` and `prod-sim` environments held a public key with no private half,
so no token could be minted for them. Only `dev` works end to end.

---

## 4. Supply chain, and GitOps that does not carry secrets

**The problem with `:latest`.** A tag like `latest` can point at a different image
tomorrow. Two environments built on the same day can run different code under the
same name. An image is only the thing you tested if you can name its exact bytes.

**What we do.** Images are built for `linux/arm64`, pushed to Amazon ECR, and
referenced by digest (`@sha256:...`), not by tag. Each environment has its own ECR
repository. The digests are recorded in `docs/IMAGE_DIGESTS.md`. The deployment
reads the digest back from ECR, not from the local build, because the registry is
the authority.

**The problem with secrets in Git.** An early version of the repository had an
account ID and a shared database password in its manifests. A scanner cannot tell a
warning comment from a leaked value, so even a comment that warned about a password
was removed.

**How Argo CD keeps Git clean.** Argo CD is the controller. It reads the repository
from GitHub and makes the cluster match it. The account ID is needed to build image
names, so the manifests contain a placeholder, `${AWS_ACCOUNT_ID}`. A plugin
(a config management plugin, running as a sidecar in Argo CD's repository server)
substitutes the value at render time, inside the cluster. The value lives in a
Secret in the `argocd` namespace. Git never sees it.

**What is true, and what is not.**

- The four Argo CD applications read `Synced` and `Healthy` at the start of the
  verification pass.
- Continuous integration workflows exist in the service repositories. **No workflow
  has run**, because no CI runner is attached to these repositories. Their status is
  "implemented, not tested."
- Images are **not signed**. `cosign` is not installed. Signing is listed as deferred.
- Nothing at admission time checks that an image is pinned by digest. There is no
  admission policy engine. A tag would still deploy. The repository says so.

---

## 5. The edge, the isolation, and the kernel that enforces it

**The problem.** Four environments, one cluster, one database. A bug in `staging`
must not be able to reach `dev`'s data. A compromised pod must not be able to call
another team's service.

**Layer 1: Pod Security Standards.** Each environment namespace is labelled to
enforce the `restricted` standard. A pod that asks for root, extra Linux capabilities,
or a writable root filesystem is refused by the API server before it starts. The
workloads run as UID 65532, drop all Linux capabilities, and have a read-only root
filesystem. The PostgreSQL container runs as UID 70, which is the user the upstream
image uses. These are different users, and the story should not say otherwise.

**Layer 2: NetworkPolicy.** Each namespace starts with a default-deny policy, and then
allows only the flows it needs: the load balancer to the API, the API to the
shipment service, everyone to DNS, and every environment to the data plane. This is
the policy model the cluster is meant to enforce.

**The honest part.** For a long time, this layer was documentation. The VPC CNI
ran with `--enable-network-policy=false`, which means no component was enforcing any
of those objects. A packet from `dev` to `staging` on port 50051 got through. The
policies existed and were wrong only in the sense that nothing read them. The only
proof is a packet, so the project wrote a test that sends one.

Enforcement is now on. It is set in code, on the `vpc-cni` add-on, with
`enableNetworkPolicy: "true"`. Turning it on broke two things, and both are
documented in the repository:

- **The load balancer had no ingress allow.** Default-deny stopped the ALB's health
  checks, and the symptom looked like a load balancer fault, not a policy error. The
  fix was one explicit rule.
- **The API-to-shipment rule needed an IP block, not just a label.** The policy agent
  checks egress before the service's address translation. The destination is the
  shipment service's pod IP, so a rule written only in terms of the service's labels
  does not match.

**What the kernel actually does.** This is the chain, verified on the node:

1. A `NetworkPolicy` is written by the team. It names pods by labels.
2. The policy controller turns it into a `PolicyEndpoint` object. The endpoint
   lists the matching pods' IP addresses and the hosts they run on. The kernel can
   only match addresses, so this translation is required.
3. The `aws-eks-nodeagent` container, which runs the policy agent, loads eBPF programs
   and fills BPF maps with those addresses.
4. A `tc` filter on each pod's network interface runs the program in both directions.
   The program returns a verdict itself (`direct-action`), and it is compiled to
   native code (`jited`).

Two claims are not made. The first is packet-drop counters. The agent exposes
programming and setup timings, and eBPF call counts, but no counter of denied packets.
The second is constant-time lookup. The maps are hash maps, which is the reason
lookup should be fast on average, but nothing was benchmarked. The story reports what
was measured, and nothing more.

**The denial is a refusal.** A connection to a forbidden port is answered with a TCP
reset, not left to time out. A timeout also counts as denied for the test, but this
dataplane refuses, and the documentation says so, so nobody mistakes a refusal for a
missing server.

**The load balancer is a separate question.** The Ingress defines the external entry.
Its address is discovered from the Ingress object, not typed. The smoke test does
this, so there is no hostname copied into a script.

---

## 6. Reliability, and why retries do not create duplicate shipments

**The problem.** A client sends a request. The network drops the response. The
client retries. The server has already done the work. Now there are two shipments.
This is not rare. It is what happens on every flaky mobile connection.

**The fix is a key, and a constraint.** The client sends an `Idempotency-Key` header.
The database has a unique constraint on that key. The first request inserts a row.
A retry tries to insert the same key, the constraint refuses it, and the service
returns the original result. The smoke test checks this directly: the replay returns
`200`, not `201`, and the same shipment identifier.

**Why a constraint, not an `if`.** An application check of the form "have I seen this
key?" is a race. Two replicas can both check, both see nothing, and both insert. A
unique constraint is enforced by the database, once, for every replica. The story
does not claim the application code has no bugs. It claims the database has the last
word on duplicates.

**The second problem: losing events.** If the service writes the shipment to the
database, then publishes an event to the message bus, a crash between the two lines
loses the event. If it publishes first, a crash can leave an event for a shipment that
was never saved. Neither ordering is safe.

**The outbox.** The shipment row and the event row are written in one transaction.
A separate publisher reads the outbox table and sends each event to NATS JetStream.
Now the event exists if and only if the state change exists. The publisher can crash
and restart, and it will resend anything it has not confirmed. That makes delivery
**at least once**. It does not make it exactly once.

That distinction matters, and the story keeps it. Consumers of the events must
tolerate a duplicate. No consumer exists in this lab yet, so that property is designed
but not exercised.

**The state machine.** A shipment that has been delivered cannot go back to in
transit. That rule lives in the domain service, not the API, so a caller cannot route
around it. The API's own input checks are looser than the domain's, which means a
request can pass the API and fail the domain with a generic `400` that names no
field. That gap is recorded as a defect (AEGIS-076) and was not fixed here.

**The data is not durable.** The PostgreSQL data lives on an `emptyDir` volume. A
restart of the pod deletes every row. The lab accepts this, and `seed-env.sh`
rebuilds the schema. The story does not claim the data survives a restart.

---

## 7. Lessons from the war room

These are real. Each one changed the repository.

**The ARM instance needs an ARM image, and the default was x86.** Left unset, EKS
chose an x86 operating-system image (`AL2023_x86_64_STANDARD`) for the node group.
The apply was rejected with `InvalidParameterException: ... t4g.small is not
compatible with the requested amiType`. The Graviton guardrail on the instance type
did not catch it, because the guardrail checked the instance type and not the image.
The AMI type is now set explicitly to `AL2023_ARM_64_STANDARD`, and the code says why.

**A small instance has a small pod budget.** A `t4g.small` allocates eleven pods.
The first plan assumed two nodes was enough. It was not. The lesson is that the
limit belongs in the sizing arithmetic, and the arithmetic now sits in the showcase
document with the measured numbers.

**The Postgres image has its own startup, and overriding it breaks the database.**
The PostgreSQL container's entrypoint runs `initdb` only when the data directory is
empty. Overriding part of the entrypoint skipped that step entirely. The manifest now
has a comment that explains it, so the next person does not "simplify" it.

**Deleting the cluster before the ingress leaves the load balancer running.** The
ALB is owned by the controller, not by the cluster. The teardown script deletes every
Ingress first, so the controller removes the ALB, and only then destroys the cluster.
Reversing that order leaves a billing resource that nothing in the cluster can see.

**A NetworkPolicy that nothing enforces is documentation.** This is the largest
lesson. The cluster had default-deny in every namespace and no enforcement. The
packet test was written after someone noticed a cross-namespace connection succeeded.
The lesson is not about one policy. It is that a test is the only proof.

**A node group can be unjoinable without any error in the template.** The first
launch template attached a security group that had no ingress rules. The node group
never became `ACTIVE`. The apply failed thirty-three minutes later with
`NodeCreationFailure`. The fix was to remove the field, so EKS attaches the cluster's
own group. The empty group is a defect in the network module, and it is recorded
rather than hidden.

**One change per apply.** Adding the policy add-on and the node group changes in
one apply made the failure impossible to attribute. The next apply changed one thing.

**An operator's own tooling can look like an intruder.** The `prod-sim` namespace lost
its workloads, and the audit log showed a `kubectl` under the admin role. The first
reading suggested something outside the team. The log showed it was the operator's
own workstation. The lesson is to read the user agent and the source before assuming
an attacker, and to write down what was found.

**The README is a snapshot of an earlier day.** The repository's top-level description
still described a single-node local cluster and an in-cluster snapshot server.
Argo CD now reads from GitHub on EKS. The README was corrected in the same change as
this document, because a reader meets it first.

---

## 8. What is planned, and what is not built

The next step after this lab is progressive canary delivery: send a fraction of the
traffic to a new version, measure it, and roll back automatically if it is worse.
That needs a traffic-splitting proxy (Istio is the candidate), a rollout controller
(Argo Rollouts), an automated analysis step against Prometheus, and an expand and
contract approach to database migrations, so that an old version and a new version
can share a schema.

**None of that is built.** It is written up as a proposal, with a diagram and the
open decisions, in `docs/ARCHITECTURE_SHOWCASE.md`, section 7. The repository does
not use `ignoreDifferences` in Argo CD today, and a canary would need it for fields
that the mesh and the rollout controller change. That is recorded as a future
requirement, not as a finished change.

---

## 9. Where to go next

| If you want to see | Read or run |
| --- | --- |
| The whole system with diagrams | `docs/ARCHITECTURE_SHOWCASE.md` sections 1 and 3 |
| The kernel chain, with commands | `docs/ARCHITECTURE_SHOWCASE.md` section 3.12 |
| The step-by-step reproduction | `docs/DEMO_SCREENSHOT_GUIDE.md` |
| The deployment procedure | `docs/DEPLOYMENT_EKS.md` |
| The packet test | `tools/verify-network-policy.sh` |
| The end-to-end test | `scripts/smoke-test.sh` |
| The teardown, safely | `scripts/teardown-eks.sh` (preview by default) |
| The decisions behind it | `aegis-project/docs/DECISIONS.md` and `aegis-project/docs/adr/` |
| What is still open | `REMAINING_WORK.md` and the "Known gaps" section of `DEPLOYMENT_EKS.md` |
