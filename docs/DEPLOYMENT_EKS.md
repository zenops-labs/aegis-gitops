# Deploying Aegis on EKS

**Status:** `Verified` for the steps marked *observed* below, `Draft` for the
DR drill in §8, which has **not** been run end to end.
Written 2026-12-02 against a live cluster in `ap-southeast-2`.
**Next action:** run §8 once and replace its estimate table with measurements.

This is the procedure for standing the stack up from nothing: an AWS account
with no Aegis resources, to three environment namespaces behind one ALB. The
*order* is the important part, and the reason is money: every step that costs
per hour is deliberately placed after a step that catches the same class of
mistake for free.

Where a claim came from a command, the command is shown. Where it came from
reading code rather than running it, that is stated.

---

## 0. What this deploys, and what it does not

| Deployed | Source of truth |
| --- | --- |
| VPC, two AZs, one NAT gateway, EKS, three `t4g.small` Spot nodes | `aegis-infrastructure/envs/lab` |
| Nine ECR repositories, one per (namespace, service) | `aegis-infrastructure/modules/ecr` |
| AWS Load Balancer Controller, Pod Identity role and association | `modules/cluster`, plus `aegis-gitops/platform/ingress` |
| Argo CD 3.6.2 (chart 10.19.0) with a CMP sidecar | `aegis-gitops/argocd/bootstrap/values.yaml` |
| PostgreSQL 16 and NATS 2.11 in `aegis-data` | `aegis-gitops/platform/data` |
| `aegis-dev`, `aegis-staging`, `aegis-prod-sim`, PSS `restricted` | `aegis-gitops/overlays/` |

**Not deployed by this guide:** RDS (the lab uses an in-cluster PostgreSQL on
`emptyDir`), a domain name or certificate (R-018 removed the domain, so there is
no HTTPS listener), and a second cluster.

**What it costs.** Ceiling USD 15.00; measured burn about $5.60/day
(`docs/ARCHITECTURE_SHOWCASE.md` §2). Plan two days, not three: a tidy
three-day window is already 99.6% of the ceiling.

---

## 1. Prerequisites

These are the versions the deployment in `docs/ARCHITECTURE_SHOWCASE.md` was
actually done with. They are not a minimum-version claim; they are the tested
combination.

| Tool | Version used | Why |
| --- | --- | --- |
| OpenTofu | `1.12.5` | `init / plan / apply` in `envs/lab`. The roots require `>= 1.6.0`; `terraform` is not installed. |
| AWS CLI | `2.42.7` | ECR login, `eks update-kubeconfig`, residual scans at teardown. |
| kubectl | `1.36.3` (kustomize `5.8.1`) | Every cluster step, and `kubectl kustomize` for render checks. |
| Helm | `4.2.3` | The Argo CD release, and `--enable-helm` for the ALB controller chart. |
| Docker | `29.7.2` with buildx | Builds the service images, which must be `linux/arm64` (§3). |
| Ruby | 3.x, ships with macOS | `tools/verify-overlays.rb` and ad-hoc YAML checks. |
| Go | `1.26.1` | `tools/verify-argocd.sh` renders the ApplicationSet template with `go run`. |

```bash
export PATH="$HOME/.local/bin:$PATH"
export KUBECONFIG="$HOME/.kube/config"
export AWS_PROFILE=aegis
aws sts get-caller-identity            # confirm the account before anything
curl -s https://checkip.amazonaws.com  # the value for public_access_cidrs
```

The credentials need to create VPC, EKS, IAM, ECR, KMS, CloudWatch and Budgets
resources. The root creates a customer-managed KMS key, so `kms:CreateKey` and
the ability to set a key policy are both needed.

### 1.1 The variables that deliberately have no default

`envs/lab/variables.tf` has no default for `region`, `availability_zones`,
`owner`, `expiry` or `budget_alert_email`, and `public_access_cidrs` is rejected
when empty while `endpoint_public_access = true`. A defaulted region is a region
nobody chose, and a budget whose alert goes nowhere reports nothing.

```bash
cd aegis-infrastructure/envs/lab
cp terraform.tfvars.example terraform.tfvars
# edit: owner, expiry, region, availability_zones, public_access_cidrs,
#       budget_alert_email
```

`terraform.tfvars` is gitignored because it holds your public IP.

> **Check your values against the working deployment.** It runs **two** AZs
> (`ap-southeast-2a`, `ap-southeast-2b`) with **three** nodes
> (`node_desired_size = 3`). The example file still shows one AZ and
> `node_desired_size = 2`; the root's default is 3 because two nodes cannot hold
> the stack (§Lessons, VPC CNI pod density). A third AZ is not required; a third
> *node* is. Three nodes spread over two private subnets is what ran.

---

## 2. ECR first, because it is the only step that is free

### 2.1 Why ECR first

| Step | Per hour | What a mistake costs |
| --- | --- | --- |
| Nine empty ECR repositories | **$0.00** | minutes of waiting |
| EKS control plane | $0.10 | $0.10 per hour spent debugging, whether or not a pod ever starts |
| EKS + nodes + NAT + ALB | ~$0.23 | the above, plus an ALB that exists before anything serves from it |

Everything that can fail about **images** — wrong architecture, a digest typo, an
instance role that cannot pull, a repository path that does not match the
overlay — is discoverable while the only resource in the account is nine
repositories with nothing in them. An ECR repository holds no data until
something is pushed, so nine are free. The alternative is finding
`ImagePullBackOff` after the control plane has been billing for forty minutes and
the node group has already been replaced once.

### 2.2 Apply ECR alone with `-target`

`envs/lab` is one root and one state, so this split is a `-target`, not a second
root. `-target` is the exception, not the habit: it is safe here because the ECR
module depends on the KMS key and nothing else, and the next apply (without
`-target`) reconciles the whole graph.

```bash
cd aegis-infrastructure/envs/lab
tofu init                  # hashicorp/aws ~> 6.74, hashicorp/tls ~> 4.0
tofu plan -target=module.ecr -out=ecr.plan
```

Read the plan: it should hold the KMS key, nine `aws_ecr_repository` resources
and nine lifecycle policies — `dev`, `staging` and `prod-sim`, each x
`aegis-api` and `aegis-shipment`. If it plans nothing because the key does not
exist yet, apply the full root instead (§6) and accept the more expensive order
deliberately.

```bash
tofu apply ecr.plan
tofu output -json ecr_repository_urls
```

The registry **host** is part of every overlay's image reference as the
placeholder `${AWS_ACCOUNT_ID}.dkr.ecr.ap-southeast-2.amazonaws.com`. You do not
write the account ID into any file in this repository; it lives in one Kubernetes
Secret and is substituted at render time (§5.2).

---

## 3. Build and push `linux/arm64` images

### 3.1 The architecture is not a free choice

Every node is Graviton (`t4g.small`, `ami_type = AL2023_ARM_64_STANDARD`), so the
images must be `linux/arm64`. Nothing checks architecture at admission: an amd64
image schedules happily and then every container dies with

```
exec /usr/local/bin/aegis-api: exec format error
```

which reads like a corrupt image and is a build-architecture mistake.

```bash
cd aegis-api
docker buildx build --platform linux/arm64 -t aegis-api:<git-sha> .
docker image inspect aegis-api:<git-sha> --format '{{.Architecture}}/{{.Os}}'
# expect: arm64/linux
```

Same for `aegis-shipment`. Both Dockerfiles are two-stage with a digest-pinned
`rust:1.97-bookworm` builder and a digest-pinned distroless `cc-debian12:nonroot`
runtime at uid 65532; nothing changes per environment.

Measured image sizes — these matter for the NAT line in the cost model, not for
the push:

| Image | Size |
| --- | --- |
| `aegis-api` | 57.1 MB |
| `aegis-shipment` | 70.5 MB |

### 3.2 Push to each environment's repository

Repositories are `IMMUTABLE` with `scan_on_push`, so re-pushing a tag fails
rather than overwriting. The tag is a build identifier; the overlay references a
**digest**.

```bash
aws ecr get-login-password --region ap-southeast-2 \
  | docker login --username AWS --password-stdin <registry-host>

for ns in dev staging prod-sim; do
  for svc in aegis-api aegis-shipment; do
    docker tag "$svc:$SHA" "<registry-host>/$ns/$svc:$SHA"
    docker push "<registry-host>/$ns/$svc:$SHA"
  done
done
```

Six pushes. `prod-sim` gets its own repositories even though it is a simulation,
because the overlay carries the path it would need, so the difference between
environments shows in a diff.

### 3.3 Read back the digest ECR computed, not the local one

```bash
aws ecr describe-images --region ap-southeast-2 \
  --repository-name dev/aegis-api --image-ids imageTag="$SHA" \
  --query 'imageDetails[0].imageDigest' --output text
```

Write it into **one** overlay — `overlays/dev/kustomization.yaml` — commit, and
promote it to the other two as a reviewed diff.

```bash
ruby tools/verify-overlays.rb        # must print RESULT: PASS
./tools/verify-cloud-readiness.sh    # must print RESULT: PASS
```

Both fail on a placeholder digest, deliberately: a check that accepts
`DIGEST_FOR_DEV` accepts whatever was typed.

---

## 4. Kubernetes Secrets, by hand, before anything needs them

These are created by hand and are the only manual `kubectl` step in the delivery
path besides the root Application. None is in Git and none may be.

Names and purposes only; values are generated per deployment.

| Secret | Namespace | Keys | Purpose | Consumed by |
| --- | --- | --- | --- | --- |
| `aegis-pg` | `aegis-data` | `POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_DB` | Credentials for the shared PostgreSQL 16. Read with `envFrom`, which creates the superuser on first boot and is never consulted again — a disagreement here silently yields a database whose owner is not the one the migrations connect as. | `platform/data/postgres.yaml` |
| `aegis-shipment-db` | each of `aegis-dev`, `aegis-staging`, `aegis-prod-sim` | `database-url` | The **whole DSN** for that environment's database role, password included. One per environment because three environments share one database and each gets its own role. `scripts/seed-env.sh` reads this and nothing else. | `base/workload/shipment-deployment.yaml` |
| `aegis-api-jwt` | each of the three environment namespaces | `JWT_KEY` | The RSA **public** key the API verifies tokens with. The private key never enters the cluster: it stays on the operator's machine and exists only to mint short-lived tokens. Per environment, so a token minted for `dev` is not valid in `staging`. | `base/workload/deployment.yaml` |
| `aegis-repo-env` | `argocd` | `AWS_ACCOUNT_ID`, `CLUSTER_SERVICE_CIDR`, `CLUSTER_POD_CIDR`, `CLUSTER_DNS_IP`, `CLUSTER_ALB_CIDR` | The five values the CMP plugin substitutes at render time. The account ID is here rather than in an overlay because an account identifier must not be committed; the four CIDRs are here because they differ per cluster and a wrong one produces a **valid** NetworkPolicy that denies everything. `CLUSTER_ALB_CIDR` is the public-subnet supernet the load balancer's ENIs live in, and it is the only peer that can admit the ALB on 8080. | `repoServer.envFrom` and the sidecar |
| `aegis-gitops-repo` | `argocd` | four keys: repository type, URL, and the credential (username/password or an SSH key) | Argo CD's credential for the Git remote. Which keys you fill depends on how that remote authenticates. | Argo CD's repository list |

```bash
# Shape only. Generate the values; never copy a real one into a file.
kubectl -n aegis-data create secret generic aegis-pg \
  --from-literal=POSTGRES_USER=aegis_admin \
  --from-literal=POSTGRES_PASSWORD="$(openssl rand -hex 16)" \
  --from-literal=POSTGRES_DB=aegis
```

Two rules that matter more than the commands:

1. **`aegis-shipment-db` holds a DSN, not a password.** In the lab overlays the
   DSN carries `?sslmode=disable`, because the in-cluster PostgreSQL has no TLS
   listener and the service refuses plaintext by default. That opt-out lives in
   the overlay, per environment, set by someone who decided the hop is trusted;
   it is not in `base/`.
2. **The role's password must exist in the DSN *and* in the database.** The seed
   script reads the DSN and applies the password to the role. Either half alone
   produces `password authentication failed`, which names neither.

### 4.1 The JWT keypair, and why the private half must not be in the cluster

`aegis-api-jwt` carries the **public** half. The service only ever verifies; it
has no endpoint that mints a token (ADR-0004 item 4), so a private key in the
namespace would be a credential with no user and one obvious misuse.

```bash
# Generate once, per environment. The private key stays here and is never
# copied into a Secret, a ConfigMap, a container image or a repository.
mkdir -p ~/.aegis && chmod 700 ~/.aegis
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 \
  -out ~/.aegis/dev-jwt-private.pem
openssl pkey -in ~/.aegis/dev-jwt-private.pem -pubout \
  -out ~/.aegis/dev-jwt-public.pem

kubectl -n aegis-dev create secret generic aegis-api-jwt \
  --from-file=JWT_KEY="$HOME/.aegis/dev-jwt-public.pem" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl -n aegis-dev rollout restart deploy/aegis-api
```

Mint a token with the fixture binary in `aegis-api` — never with a service
endpoint, and never commit the result:

```bash
# run from an aegis-api checkout
JWT_ALGORITHM=RS256 JWT_ISSUER=aegis-local JWT_AUDIENCE=aegis-api \
JWT_KEY="$(cat ~/.aegis/dev-jwt-private.pem)" \
  cargo run --quiet --bin aegis-token-fixture -- --subject demo --ttl 900 \
  > /tmp/aegis-token.jwt
```

The observed state on 2026-12-02 was worse than this section implies: all three
namespaces held a public key whose private counterpart was not retained anywhere,
so **no token could be minted at all** and every authenticated request failed
with `401`. `/healthz` and `/readyz` are unauthenticated by contract, which is
why the deployment looked healthy while nothing else could be called. A keypair
is only useful if both halves are kept, and only one of them belongs in AWS.

---

## 5. Argo CD, and the two things that are easy to get wrong

### 5.1 Install

Chart `argo-cd` **10.19.0**, appVersion **v3.6.2**, Apache-2.0, from
`https://argoproj.github.io/argo-helm`. Five pods: no dex, no notifications
controller.

```bash
helm repo add argo https://argoproj.github.io/argo-helm && helm repo update argo

helm upgrade --install argocd argo/argo-cd --version 10.19.0 \
  --namespace argocd --create-namespace \
  --values argocd/bootstrap/values.yaml \
  --wait --timeout 6m
```

Two minutes is typical. `6m`, not `5m`: the Argo CD image is about 219 MB and the
first pull on a cold node competes with everything else.

```bash
kubectl -n argocd get pods
# expect five Running: application-controller-0, applicationset-controller,
# repo-server (2/2 once the sidecar is up), server, redis
```

> **State of the reference release, 2026-12-02.** `helm list -n argocd` reports
> revision 8 as `failed` while revision 3 is `deployed`. Three superseded
> revisions failed at the `argocd-redis-secret-init` pre-upgrade hook with
> `Job in progress` / `context deadline exceeded`; the last failed on a
> ServerSideApply field conflict on the two `NetworkPolicy` objects
> (`.spec.ingress`). The running pods are the ones the values describe, but the
> release is not clean. Do not report this release as `deployed`.

### 5.2 The CMP sidecar, and what it is for

The overlays carry `${AWS_ACCOUNT_ID}` in their image names and five
`*_PLACEHOLDER` tokens in the network policies. Something must substitute them
inside the cluster without the account ID being committed.

**Easy mistake #1 — `kustomize.buildEnvironment` does not do this.** The
`kustomize.buildEnvironment` field in `argocd-cm` looks like the obvious place.
It does not substitute into `images:`, `patches:` or any other kustomize input:
it sets environment variables for **kustomize plugins**, a separate extension
mechanism declared in `kustomization.yaml`. With `buildEnvironment` set and no
plugin, the render succeeds and the literal `${AWS_ACCOUNT_ID}` reaches the
cluster, where it fails as `ErrImageNeverPull` — a host that cannot be resolved
— with nothing pointing at the substitution.

The working pattern is a **Config Management Plugin sidecar** on the repo server
that runs `kustomize build | sed` and injects the account ID from a Secret.

```yaml
# argocd/bootstrap/values.yaml, abridged: the parts that must be right
repoServer:
  envFrom:
    - secretRef: { name: aegis-repo-env }
  extraContainers:
    - name: aegis-cmp
      command: [/var/run/argocd/argocd-cmp-server]
      envFrom:                      # <- mistake #2a
        - secretRef: { name: aegis-repo-env }
configs:
  cmp:
    create: true
    plugins:
      aegis-kustomize:
        discover:
          find: { glob: kustomization.yaml }
        generate:
          command: [sh, -c]
          args:                     # <- mistake #2b
            - |
              kustomize build --load-restrictor LoadRestrictionsNone . \
                | sed 's|${AWS_ACCOUNT_ID}|'"$AWS_ACCOUNT_ID"'|g'
```

**Easy mistake #2a — the sidecar needs its own `envFrom`.**
`repoServer.envFrom` reaches only the **main** repo-server container. The sidecar
is a separate container in the same pod and inherits nothing from it. Without its
own `envFrom`, the plugin exits with

```
cmp: AWS_ACCOUNT_ID is not set (aegis-repo-env)
```

and the Application reports "CMP processing failed", which names the plugin and
not the missing mount. Both are set in the working release and both are needed.

**Easy mistake #2b — `generate.args` must be a LIST, not a YAML scalar.** The
chart renders `configs.cmp.plugins.<name>.generate.args` into the plugin's
`generate.args`, which is a sequence. Written as a scalar:

```yaml
generate:
  args: |                # WRONG: this is a string
    kustomize build .
```

the plugin configuration is a single string where a list is expected: the plugin
either refuses to start or is invoked with a one-element argument list that
`sh -c` treats as the whole script, and every Application fails at once with
"CMP processing failed". The working form is a sequence containing one block
scalar:

```yaml
generate:
  command: [sh, -c]
  args:
    - |                  # RIGHT: a list with one block-scalar element
      kustomize build .
```

**Easy mistake #3 — `envsubst` is not in the image.** The first version used it
and failed at render time with `sh: envsubst: not found`. The argocd image ships
`kustomize` and GNU `sed`; it does not ship `envsubst`. `sed` matches the literal
token, so no other `${...}` in the manifests is touched.

Confirm the plugin is registered before debugging anything else:

```bash
kubectl -n argocd get cm argocd-cmp-cm -o yaml           # the plugin definition
kubectl -n argocd get pod -l app.kubernetes.io/name=argocd-repo-server \
  -o jsonpath='{.items[0].spec.containers[*].name}'
# expect: repo-server aegis-cmp
```

### 5.3 The root Application

```bash
kubectl apply -f argocd/root-app.yaml
kubectl -n argocd get applications
```

Expected after a couple of minutes: `root` Synced/Healthy, `platform-data`, and
one Application per overlay — `dev` and `staging` auto-synced, `prod-sim`
`OutOfSync` until somebody syncs it. The last one is the design, not a fault.

Observed on the reference cluster:

```
NAME            SYNC STATUS   HEALTH STATUS
dev             Synced        Healthy
platform-data   Synced        Healthy
prod-sim        Unknown       Degraded
staging         Synced        Healthy
```

**The repository is currently served from a snapshot, not from GitHub.**
`argocd/lab/git-daemon.yaml` serves a read-only copy from inside the cluster,
because the repository is local-only and the GitHub remote had no manifests. It
has **no authentication** and must be republished after every commit. Four
`repoURL` values and the AppProject's `sourceRepos` point at it. Delete that
directory and switch those values in one commit once the remote has the
manifests.

---

## 6. The rest of the infrastructure

```bash
cd aegis-infrastructure/envs/lab
tofu plan        # read it: control plane, node group, NAT, IAM, budget
tofu apply
```

About fifteen minutes, dominated by the control plane (~10 min, not
interruptible) and the node group (~3 min). What hurts is a node group rejected
**after** the control plane is up — §Lessons, arm64 AMI pinning. The module now
sets `ami_type` explicitly, so that rejection is a plan-time failure rather than
an apply-time one.

```bash
tofu output                     # configure_kubectl, ecr_repository_urls, vpc_id
$(tofu output -raw configure_kubectl)
kubectl get nodes               # expect three Ready, all aarch64
```

### 6.1 The AWS Load Balancer Controller

The controller is **not** an Argo CD Application. `platform/ingress` renders a
Helm chart, which needs `kubectl kustomize --enable-helm`, so it is installed by
hand in a documented step; `argocd/applications/platform.yaml` says why, and the
honest state is "installed by hand, recorded here" rather than a green
Application that silently renders nothing.

Three things go wrong, in order of how much time they waste.

**6.1.1 The CRDs in the chart's `crds/` are not applied by the kustomize
inflator.** The chart ships `crds/crds.yaml` with `IngressClassParams` and
`TargetGroupBinding`. Helm applies a chart's `crds/` directory itself; the
`HelmChartInflationGenerator` does **not**. Without them, the render fails to
resolve the kinds:

```
no matches for kind "IngressClassParams" in version "elbv2.k8s.aws/v1beta1"
```

— or, if the objects render and the API server is the one complaining, every
Ingress fails to reconcile because the controller's webhook cannot admit the
`IngressClassParams` it needs. Apply the CRDs from the vendored chart first:

```bash
kubectl apply -f platform/ingress/charts/aws-load-balancer-controller-1.7.2/\
aws-load-balancer-controller/crds/crds.yaml
kubectl get crd | grep elbv2     # ingressclassparams, targetgroupbindings
```

**6.1.2 IMDS is unreachable from pods, so `region` and `vpcId` must be set.** The
nodes run under a launch template that sets `http_tokens = required` and
`http_put_response_hop_limit = 1`. The hop limit is the operative value: IMDS is
reachable from the node itself, which is one hop, and from no pod. `aws-node` runs
with `hostNetwork`, so the CNI is unaffected.

**Codified, not inherited.** Until 2026-12-03 the node group had no launch
template, so the posture above was EKS's default: correct, but a default this
repository did not decide and could not see change in a diff. It is now
`aws_launch_template.nodes` in `modules/cluster` of `aegis-infrastructure`
(commit `47ef733`, local, not yet pushed), with `http_endpoint = enabled`,
`http_tokens = required`, `http_put_response_hop_limit = 1`, and the node group
attached with `launch_template.version = latest_version`. A change to the
template is then a node-group update that EKS rolls, visible in the plan.

Verified on `lab-aegis`, 2026-12-03:

| Check | Command | Result |
| --- | --- | --- |
| Instance metadata, all three nodes | `aws ec2 describe-instances` filtered on `tag:eks:cluster-name` | `HttpTokens=required`, hop limit `1`, endpoint `enabled` |
| Node group uses the template | `aws eks describe-nodegroup` | `launchTemplate` present, version `2`, status `ACTIVE`, no health issues |
| No drift from the configuration | `tofu plan -detailed-exitcode` in `envs/lab` | exit `0`, "No changes" |

The `lt-` template ID is not reproduced here: it is per-account state, and the
plan above is the proof that matters.

The controller is a pod, so it cannot introspect the instance metadata and exits
with:

```
failed to introspect vpcID from EC2Metadata or Node name ... status code: 401
```

`platform/ingress/values.yaml` therefore sets `region` and `vpcId` explicitly.
They are cluster facts: **wrong if you point this release at another cluster**,
and marked in that file as the two values to change.

The alternative is `http_put_response_hop_limit = 2`, which lets the controller
introspect IMDS and also lets every pod on the node read the node role's
credentials. This repository takes the first side of that trade deliberately:
the two values are cheaper than reopening the credential path.

**6.1.2a A launch template that names a security group can stop the node group
from ever becoming `ACTIVE`.** Measured, not predicted: the first version of the
node launch template set `vpc_security_group_ids = [<network module node SG>]`.
The node group sat in `CREATING` for 30 minutes, EKS launched three instances
and replaced two of them, and the apply failed with:

```
NodeCreationFailure: Instances failed to join the kubernetes cluster
```

The cause is not the launch template, it is the group. `modules/network` creates
`lab-aegis-nodes` with the description "ingress from the cluster group" and no
ingress rules at all. Nodes in that group cannot reach the private API endpoint
(the EKS-managed cluster group allows 443 only from itself) and never register.

Two independent pieces of evidence, because "the node did not join" is a symptom:
the three instance addresses never appeared in the API audit log as
`system:node:...`, and the cluster group's only ingress peers are itself and the
ALB group.

The fix is to omit the field: EKS then attaches the cluster group, which is what
a node group without a launch template already gets. Attaching the empty group
"as well" does not help; a packet is allowed if **any** attached group allows it,
and that group allows nothing.

**6.1.3 The subnets need `kubernetes.io/role/elb`.** The controller discovers
subnets by tag. Without it, every Ingress fails to reconcile with:

```
couldn't auto-discover subnets: unable to resolve at least one subnet
(0 match VPC and tags: [kubernetes.io/role/elb])
```

`modules/network` tags the **public** subnets `kubernetes.io/role/elb = 1` and
the **private** ones `kubernetes.io/role/internal-elb = 1`. Tagging the private
ones `elb` as well would make the controller consider private subnets for an
internet-facing ALB, which fails because they have no route to the internet
gateway. Verified on the live account:

```
aws ec2 describe-subnets --query 'Subnets[].[CidrBlock, <elb>, <internal-elb>]'
10.0.1.0/24   ap-southeast-2a  1     None
10.0.2.0/24   ap-southeast-2b  1     None
10.0.11.0/24  ap-southeast-2a  None  1
10.0.12.0/24  ap-southeast-2b  None  1
```

Install:

```bash
kubectl apply -k platform/ingress --enable-helm
kubectl -n kube-system rollout status deploy/aws-load-balancer-controller
kubectl -n kube-system get deploy aws-load-balancer-controller \
  -o jsonpath='{.spec.template.spec.containers[0].args}'
# expect --cluster-name, --ingress-class, --aws-region, --aws-vpc-id, --default-tags
```

Two consequences worth knowing:

- `replicaCount: 1`, not the chart default of 2. A `t4g.small` allocates 11 pods
  and there is no room for a second replica at three nodes. During a controller
  restart no new Ingress reconciles; existing ALBs keep serving, because their
  target groups live in AWS.
- There is **no** `eks.amazonaws.com/role-arn` annotation anywhere and adding one
  does nothing. Pod Identity binds `(cluster, kube-system,
  aws-load-balancer-controller)` to a role in AWS. `tools/verify-overlays.rb`
  asserts the annotation is absent so it cannot return by habit.

### 6.2 Remedies that are in the cluster but not in this repository

The state bucket does not exist yet (that root, `bootstrap/`, has not been
written), so the ALB controller CRDs (6.1.1) were applied by hand and are **not
reproducible from this repository as committed**. The subnet tags (6.1.3) and the
node launch template (6.1.2) are in OpenTofu. Add the CRD apply to the tree
before this lab is torn down; a hand-applied step recorded only in a document is
the pattern that lets a rebuild fail six months later with no error naming the
cause.

---

### 6.3 Turning on NetworkPolicy enforcement, and the two things that break

A NetworkPolicy object proves nothing on its own. For weeks this cluster had a
`default-deny-all` in every environment namespace and enforced none of it,
because the VPC CNI shipped with `--enable-network-policy=false` and no policy
agent existed. `dev -> staging:50051` stayed reachable the whole time.

Enforcement is a property of the dataplane, so it is set in OpenTofu, on the
add-on that owns the dataplane:

```hcl
resource "aws_eks_addon" "vpc_cni" {
  cluster_name  = aws_eks_cluster.this.name
  addon_name    = "vpc-cni"
  addon_version = var.vpc_cni_addon_version        # pinned to the running build

  configuration_values = jsonencode({
    enableNetworkPolicy = "true"
  })

  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"
}
```

`resolve_conflicts_on_create = OVERWRITE` is what makes this an adoption rather
than a no-op: the `aws-node` DaemonSet already exists, and `PRESERVE` would keep
the self-managed pod spec, including `--enable-network-policy=false`, while
reporting the add-on active. Healthy and enforcing nothing is the worst state to
debug.

**6.3.1 Adopt the add-on after the node group is `ACTIVE`, not in the same
apply.** The first attempt did both at once and ended after thirty-three minutes
with `NodeCreationFailure`, not an add-on error: there were no nodes to run the
agent on, so the enforcement half was never exercised. Bundling two changes also
made the failure unattributable — it was the launch template's security group
(§6.1.2a), and the add-on had nothing to do with it. One change per apply is the
only way the error message names the change.

**What "enforcing" looks like on this cluster, measured.** The enforcement agent
is not a separate DaemonSet and is not named `aws-network-policy-agent`. It is the
`aws-eks-nodeagent` container inside the `aws-node` DaemonSet, running the
`aws-network-policy-agent:v1.4.0-eksbuild.4` image with
`--enable-network-policy=true`. The add-on is `vpc-cni` `v1.22.4-eksbuild.14`
with `enableNetworkPolicy: "true"`. A check that only looks for the add-on is not
enough: the container and its flag are the things that program the dataplane.

The denial is an active refusal, not a silent drop. `./tools/verify-network-policy.sh`
on 2026-12-03 returned:

| Source to target | Expected | Observed |
| --- | --- | --- |
| `aegis-dev` to `aegis-staging/aegis-shipment:50051` | denied | denied, RST (refused) |
| `aegis-dev` to `aegis-staging/aegis-api:8080` | denied | denied, RST (refused) |
| `aegis-dev` to `aegis-data/postgres:5432` | open | open |
| `aegis-dev` to `aegis-data/nats:4222` | open | open |
| cluster DNS from `aegis-dev` | resolves | resolves |

A timeout would also count as denied: the script accepts either. This dataplane
produces RST, so a reader expecting a silent drop should not read the refusal as
a missing server. The script first proves the staging listeners are Ready, so a
refusal cannot be a dead target.

**6.3.2 Every allowed path that is missing an allow starts failing, and the
symptom is not a policy error.** The two that matter here:

- **The ALB had no ingress allow.** Default-deny denies ingress, and the only
  ingress rule was api -> shipment on 50051. `base/network/40-allow-alb-ingress.yaml`
  admits the public-subnet supernet on 8080 to `aegis-api`. Without it, the ALB's
  targets go unhealthy and the failure looks like a load balancer fault.
- **The api -> shipment rule needs the `ipBlock` as well as the pod selector.**
  The CNI evaluates egress before the service DNAT, so the destination is the
  ClusterIP (172.20.0.0/16), not the shipment pod. A podSelector-only rule is a
  valid policy that drops every call.

The verification is a packet, not a policy listing:

```bash
./tools/verify-network-policy.sh
```

It creates one probe pod in `aegis-dev`, proves the targets are listening
**before** it probes them, then reports which denial the dataplane produced. The
distinction matters, because "the connection failed" is what a missing server
looks like too:

- The listener is proved first: a `staging` `aegis-api` pod is `Ready` only when
  its `/readyz` gRPC call to `aegis-shipment:50051` succeeds, so a Ready target
  is a live listener rather than an assumption.
- The probe then connects from `aegis-dev` and reports `open`, `blocked` (no
  reply) or `refused` (RST).

Measured on this cluster, a denied TCP connection comes back as **RST**, so
`refused` is the normal denial here and insisting on a timeout would have
reported a working policy as broken. Both are accepted as denial; `open` is the
only failure.

---

## 7. Seeding the database

PostgreSQL is a `Deployment` on `emptyDir`, so a pod restart destroys every row
*and* the schema. That is acceptable for a throwaway lab only because restoring
is one command.

```bash
./scripts/seed-env.sh aegis-dev
./scripts/seed-env.sh aegis-staging
./scripts/seed-env.sh aegis-prod-sim
```

The namespace is the only argument and there is no default. The migration order
is not numeric:

| Migration | Needs |
| --- | --- |
| `0001_shipment` | tables, from the owner role |
| `0002_roles` | runtime and migrate roles, still NOLOGIN |
| `0005_migration_role_can_create` | `GRANT CREATE`, which 0003 and 0004 need |
| `0003_deferrable_event_fk` | an `ALTER` that needs 0005's grant |
| `0004_outbox_idempotency_key` | an index that needs 0005's grant |

Run in numeric order, `0003` silently produces a database **missing** the
deferrable constraint, and every create then returns `Unavailable` at runtime.
The script verifies the constraint survived:

```sql
select condeferrable from pg_constraint where contype='f' limit 1  -- must be t
```

It then sets the environment role's password from `aegis-shipment-db` and grants
table privileges explicitly — see §Lessons, `GRANT role TO other`.

**It does not delete the Postgres pod.** One PostgreSQL serves all three
environments, so deleting it to reseed `aegis-dev` would destroy `staging` and
`prod-sim` as well. `REBUILD=1` does that, and says so first.

```bash
./scripts/seed-env.sh aegis-dev
# ==> applying migrations in the documented non-numeric order
#     0001_shipment                    ok
#     ...
# ==> setting the role password from aegis-dev/aegis-shipment-db
# ==> verifying the deferrable constraint survived
# ==> done: schema rebuilt, roles can log in, constraint verified
# shipment rows: 0
```

---

## 8. A DR drill in under 30 minutes

### 8.1 What this drill does and does not prove

It rebuilds the **Kubernetes layer** from Git after a destructive change and
measures how long the service is unavailable. It does **not** prove recovery from
loss of the AWS account or region: `envs/lab` uses a local backend, so losing the
machine holding `terraform.tfstate` means re-applying from scratch (~15 minutes,
§6), and the database on `emptyDir` is gone either way.

The honest claim is therefore "the cluster reconverges from Git in under X
minutes and its data was rebuildable", not "Aegis has disaster recovery".

### 8.2 Procedure

```bash
# T+0. Record the starting point. ~30 s.
kubectl -n argocd get applications
kubectl -n aegis-dev get pods
curl -s -H 'Host: aegis-dev.aegis.invalid' http://<alb-dns-name>/healthz   # ok
```

**Step 1 — simulate the loss (~2 min).** Stop dev healing itself, then delete
one environment and the shared data namespace.

```bash
kubectl -n argocd patch application dev --type=merge \
  -p '{"spec":{"syncPolicy":{"automated":null}}}'
kubectl delete namespace aegis-dev
kubectl delete namespace aegis-data
```

**Step 2 — restore (estimate 12–15 min).** Putting the `automated` block back is
also the proof that the recovery is Git-driven rather than hand-done.

```bash
kubectl -n argocd patch application dev --type=merge \
  -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
kubectl -n argocd get application dev \
  -o jsonpath='{.status.sync.status}{" "}{.status.health.status}{"\n"}'
```

**Step 3 — reseed. This is the step people forget.** The database is new and
empty, so `aegis-shipment` runs and every write fails until the schema exists:

```bash
./scripts/seed-env.sh aegis-dev
./scripts/seed-env.sh aegis-staging
./scripts/seed-env.sh aegis-prod-sim
```

**Step 4 — confirm (~1 min).**

```bash
kubectl -n argocd get applications          # all Synced
curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: aegis-dev.aegis.invalid' \
  http://<alb-dns-name>/healthz             # 200
```

### 8.3 Timing, as a model rather than a measurement

| Sub-step | Estimate | Basis |
| --- | --- | --- |
| Namespace deletion completes | 1–3 min | the namespace stays `Terminating` until its resources and finalizers are gone |
| `platform-data` re-syncs | ~1 min | two Deployments, four NetworkPolicies; no pull, images cached on the node |
| PostgreSQL starts, `initdb` runs | ~10–30 s | `emptyDir` means `initdb` on every boot; `startupProbe` allows 30 x 2 s |
| NATS starts | ~10 s | no persistence, nothing to recover |
| Environment Deployments start | ~1 min | images cached; readiness is a real dependency check |
| **Seeding** | **10–15 min** | five migrations plus role and grant statements, through `kubectl exec`, per environment |

**This table is a model, not a measurement.** The drill has not been run
time-boxed end to end. Expect **20–25 minutes** for one environment, and
`prod-sim` adds a manual sync that nothing performs for you — which is a design
property, not an oversight, and it is why prod-sim is not in the 30-minute
budget.

If 30 minutes is a real requirement, the only line worth attacking is seeding:
15 minutes of `kubectl exec` for five migrations. Moving seeding into an init
container or a migration Job removes most of it.

---

## 9. Teardown

**Not optional, and not delegable to memory.** A budget alerts; it does not stop
spending. At ~$5.60/day, a forgotten stack breaches the $15.00 ceiling in three
days.

### 9.1 Order, and why the ALB goes first

```
 1. Stop Argo CD recreating what you delete
 2. Delete the Ingress(es)            -> wait until zero ALBs remain
 3. tofu destroy                      -> envs/lab
 4. Residual scan                     -> Billing console, not the VPC console
```

**Why the ALB before `tofu destroy`.** The ALB is not in Terraform's state. The
AWS Load Balancer Controller created it, and only the controller deletes it —
through the `ingress.k8s.aws/resources` finalizer on the Ingress. Run
`tofu destroy` first and the nodes, the controller's Pod Identity association and
the controller itself disappear, leaving the ALB in AWS with nothing to reconcile
it: ~**$0.55/day** of billable object and no error anywhere saying it is still
there. Deleting it afterwards in the console works, and "in the console" is the
step that gets missed at midnight.

Three more things to get right:

- **Nothing may create an ELB during the destroy.** Suspend auto-sync first, or
  Argo CD recreates the Ingress the moment you delete it.
- **No `Service type=LoadBalancer` anywhere.** This repository has none and
  `tools/verify-overlays.rb` asserts it absent. If you added one while debugging,
  it owns its own ELB and its own finalizer.
- **After the destroy,** the NAT gateway and its Elastic IP are the usual
  survivors. The KMS key is scheduled for deletion after 7 days
  (`deletion_window_in_days = 7`), not gone instantly, and that is correct. Scan
  the **Billing** console rather than the VPC console: IAM and CloudWatch charges
  are invisible in the VPC console.

Cost of each survivor, from `docs/ARCHITECTURE_SHOWCASE.md` §2:

| Survivor | Per day | Per week |
| --- | --- | --- |
| ALB | ~$0.55 | ~$3.85 |
| NAT gateway + its EIP | ~$1.28 | ~$8.96 |
| EKS control plane | $2.40 | $16.80 |
| Three `t4g.small` Spot nodes | ~$0.75 | ~$5.25 |

### 9.2 `scripts/teardown-eks.sh`

The script exists and is the runbook. It is **preview by default**, and refuses
to act without `--yes` (or `CONFIRM_DESTROY=yes`):

```bash
AWS_PROFILE=aegis AWS_REGION=ap-southeast-2 ./scripts/teardown-eks.sh
# read the plan: cluster, region, who provisioned it, the four steps
AWS_PROFILE=aegis AWS_REGION=ap-southeast-2 ./scripts/teardown-eks.sh --yes
```

What it does, in its own order:

1. **Deletes every Ingress cluster-wide**, which is what makes the controller
   delete the ALBs. Namespaces are not deleted, because deleting a namespace
   races the controller and deleting the ALB by hand leaves Kubernetes
   advertising an address that no longer exists.
2. **Polls until zero ALBs remain** for this cluster (default 600 s, 10 s
   interval) and **stops** rather than proceeding, because an ALB still holding
   ENIs in a subnet makes the later VPC delete fail with a
   `DependencyViolation` that reads like a hang.
3. **Destroys the cluster by the path its provenance check selected.** It tells
   an `eksctl`-provisioned cluster (tag `alpha.eksctl.io/cluster-name` on its
   subnets, owned by CloudFormation, undone with `eksctl delete cluster`) from an
   OpenTofu stack (owned by `envs/lab`, undone with `tofu destroy`). If the
   `envs/lab` state names a *different* cluster, it refuses unless
   `ALLOW_NON_ADOPTED_DESTROY=yes`.
4. **Reports leftovers by id**: ALBs, NAT gateways tagged `project=aegis`, EIPs
   (and specifically *unassociated* ones), EKS clusters, `eksctl` CloudFormation
   stacks, worker instances, and whether the old kubeconfig is actually revoked
   (only a 401 counts as proof). Exit status is non-zero if anything is left.

It prints only the last four digits of the account number, never the account.

**Two limits to state before you rely on it.** It does not delete ECR
repositories (images cost money while the repositories exist) and it does not
delete `bootstrap/`, whose state bucket must outlive the environments it
describes. And it has **not been executed against the live stack**: this
deployment must not be destroyed, so everything in this section is read from the
script rather than observed from a run.

---

## 10. Checks to quote in the handoff

```bash
./tools/verify-argocd.sh               # the Argo CD values and the ApplicationSet
./tools/verify-cloud-readiness.sh      # repository shape and cluster-readiness rules
./tools/verify-network-cidr.sh         # CIDR placeholders in the overlays
./tools/verify-network-policy.sh       # enforcement, by packet
kubectl -n argocd get applications     # the actual reconcile state
```

Measured on 2026-12-03 against the live cluster, after the node group was
replaced and the add-on adopted:

```
$ ./tools/verify-argocd.sh
RESULT: PASS (install values)
RESULT: PASS (ApplicationSet template)         (exit 0)

$ ./tools/verify-cloud-readiness.sh
RESULT: PASS (0 errors, 0 warning(s))          (exit 0)

$ ./tools/verify-network-cidr.sh
RESULT: PASS (0 errors, 0 warning(s))          (exit 0)

$ ./tools/verify-network-policy.sh
0. the targets must be listening before a denial means anything
  ok   aegis-staging/aegis-shipment:50051 has a ready endpoint (10.0.12.211)
  ok   aegis-staging/aegis-api:8080 has a ready endpoint (10.0.12.152)
  ok   aegis-staging/aegis-api has 2 Ready replica(s): its /readyz call to shipment:50051 is working
1. a probe pod can start in aegis-dev
  ok   probe aegis-netprobe is Ready
2. cross-environment traffic must be DENIED
  ok   aegis-dev -> aegis-staging/aegis-shipment:50051 denied (RST, refused)
  ok   aegis-dev -> aegis-staging/aegis-api:8080 denied (RST, refused)
3. the data plane must still be OPEN
  ok   aegis-dev -> aegis-data/postgres:5432 open
  ok   aegis-dev -> aegis-data/nats:4222 open
4. DNS resolution must still work
  ok   cluster DNS resolves a service name from aegis-dev
all network-policy checks passed                 (exit 0)

$ kubectl -n argocd get applications
NAME            SYNC     HEALTH
dev             Synced   Healthy
platform-data   Synced   Healthy
prod-sim        Synced   Healthy
staging         Synced   Healthy
```

The end-to-end path was measured the same day, through the ALB, with a token
minted from the retained private key:

```
PASS  healthz (HTTP 200)
PASS  readyz (HTTP 200)
PASS  create shipment (HTTP 201)
PASS  replay returns the original (200, not 201) (HTTP 200)
PASS  legal transition (HTTP 200)
PASS  legal transition to delivered (HTTP 200)
PASS  illegal transition is refused (HTTP 409)
PASS  events returned 3 event(s)
all 8 steps passed against aegis-dev (aegis-dev.aegis.invalid)
```

Two facts behind those greens are worth stating, because the numbers alone
overstate the state:

- `staging` and `prod-sim` still hold a **public key with no retained private
  half**, so no authenticated call can be made against them. Only `dev` was
  re-keyed. That is a real gap, not a cosmetic one; it is in §11.
- `ruby tools/verify-overlays.rb` is still the only checker for the overlay
  policy rules, and it is the last Ruby in a repository whose tooling decision
  is Go (D-109). It passes; it is not quoted above because a command that needs
  an interpreter the project has retired is not a check a reader should copy.
  Its replacement is tracked as `AEGIS-021`.

### 10.1 The sequence to capture

Six commands, in order. Each one is a screenshot that shows something the
previous one cannot.

```bash
export AWS_PROFILE=aegis AWS_REGION=ap-southeast-2

# One reason to be on this cluster: the context name, not a retyped endpoint.
kubectl config current-context

# The two unauthenticated contracts, through the real load balancer.
ALB=$(kubectl -n aegis-dev get ingress aegis-api \
        -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
HOST=$(kubectl -n aegis-dev get ingress aegis-api \
        -o jsonpath='{.spec.rules[0].host}')
curl -s -o /dev/null -w 'healthz %{http_code}\n' -H "Host: ${HOST}" "http://${ALB}/healthz"
curl -s -o /dev/null -w 'readyz  %{http_code}\n' -H "Host: ${HOST}" "http://${ALB}/readyz"

# The end-to-end path: create, replay, legal transitions, an illegal one
# refused by the domain, and the event timeline. Needs the private key from 4.1.
AEGIS_TOKEN="$(JWT_ALGORITHM=RS256 JWT_ISSUER=aegis-local JWT_AUDIENCE=aegis-api \
  JWT_KEY="$(cat ~/.aegis/dev-jwt-private.pem)" \
  cargo run --quiet --bin aegis-token-fixture -- --subject demo --ttl 900)" \
  ./scripts/smoke-test.sh aegis-dev

# Enforcement, proved by packets rather than by a listing.
./tools/verify-network-policy.sh
```

The last command needs the `aegis-api` checkout on `PATH`'s working directory
because the fixture binary lives there; it prints one token and exits. Do not
write the token to a file in the repository, and do not paste it into an issue.

---

## 11. Known gaps on the reference deployment

Every row was observed on the live cluster. The first four were re-measured on
2026-12-03, after the node group was replaced and NetworkPolicy enforcement was
switched on; the rest were measured on 2026-12-02 and have not changed.

| Observed | Detail |
| --- | --- |
| `staging` and `prod-sim` cannot authenticate | Both namespaces hold an RSA **public** key in `aegis-api-jwt` whose private counterpart was not retained. No token can be minted for them, so every authenticated request returns `401` while `/healthz` and `/readyz` stay green. Only `aegis-dev` was re-keyed. The fix is §4.1, once per environment. |
| Argo CD pods are `BestEffort` — **the release is not running this file** | The live pods carry no requests or limits at all. `argocd/bootstrap/values.yaml` is correct: `helm template` with it renders requests and limits on all five containers (192Mi on the controller, 128Mi on repo-server and server, 64Mi on redis and the ApplicationSet controller). So the cause is that the installed revision was produced from a different values set and the four failed upgrades never replaced it. Until `helm upgrade` succeeds with this file, those pods violate the repository's requests-and-limits rule. |
| The Helm release is `failed` | Revision 8: ServerSideApply conflict on the two Argo CD `NetworkPolicy` objects. Three earlier revisions failed on the `redis-secret-init` hook timeout. |
| No `metrics-server` | `kubectl top nodes` and `kubectl top pods` both return `error: Metrics API not available`. There is no resource-usage measurement on this cluster (see `docs/ARCHITECTURE_SHOWCASE.md` §5). |
| One ALB, for `dev` only | Only `aegis-dev` has an Ingress. `staging` and `prod-sim` have none, so the "three separate ALBs" risk in the cost model is currently a risk, not a cost. |
| `modules/network` exports a node security group with **no ingress rules** | `lab-aegis-nodes` exists, is documented as "ingress from the cluster group", and admits nothing. Attaching it to a launch template makes the node group unjoinable; the first attempt failed exactly that way. Nodes currently reach the private API endpoint through the EKS-managed cluster group, which is what EKS attaches when a template names no group. The empty group is an unfixed defect: see §6.1.2a. |
| `staging` shipment pods carry 4–6 restarts | Each restart is a `28P01 password authentication failed` from before the database was reseeded on 2026-12-03. The pods are `1/1` and have not restarted since. The restarts are history, not a current failure, and they are left visible rather than deleted so the recovery is auditable. |
| `tools/verify-overlays.rb` and `tools/sum-cpu-requests.py` remain | Both work, both violate D-109 (Go tooling, no interpreters). `verify-overlays.rb` is the only checker for the overlay policy rules, so removing it without a replacement would lose coverage. Tracked as `AEGIS-021`. |
| The smoke test and the domain disagree about validation | `aegis-api` accepts any non-empty origin/destination up to 64 characters; the domain requires 1–8 characters of `A-Z` or `0-9`, and requires a `reference` of 4–64 characters. A request that passes the API's local check therefore fails at the domain with a generic `400 bad_request` that names no field. The script now sends contract-valid values and a `reference`; the API-side validation gap is unchanged and belongs in `aegis-api`. |

---

## Lessons that changed this procedure

Each was an error that cost real time during this deployment. They are written
up with their exact messages in `docs/ARCHITECTURE_SHOWCASE.md` §3, because a
procedure is read before the mistake and lessons are read after it.
