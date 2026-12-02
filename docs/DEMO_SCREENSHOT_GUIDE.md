# Demo screenshot guide

**Status: Verified** for sections 1 to 3, with the commands run on `lab-aegis` on
2026-12-03. Section 4 is **Draft**: the teardown preview was run and deletes nothing,
but the destructive step has not been run and must not be run until the screenshots
are taken.

**Next action:** capture the screenshots in the order below, then run section 4
only when you have decided the cluster is no longer needed.

This guide reproduces the demo from a fresh shell. Nothing here creates AWS
resources. Sections 1 to 3 read the cluster, and two commands write to it in a
controlled way: the packet test creates and deletes one probe pod, and the smoke
test creates one shipment in `aegis-dev`.

## 0. Before you start

You need `aws`, `kubectl`, `curl`, `cargo` and the repositories checked out side by side.
The AWS profile must be logged in. Check it first:

```bash
export AWS_PROFILE=aegis AWS_REGION=ap-southeast-2
aws sts get-caller-identity --query Arn --output text
```

If that fails with `ExpiredToken`, run `aws login --profile aegis` in an interactive
terminal and try again. Every command below depends on it.

The kubeconfig for `lab-aegis` must point at the cluster. Confirm it:

```bash
kubectl config current-context    # must contain lab-aegis
```

## 1. EKS on Graviton, and Argo CD reconciling four applications

**Show:** three `arm64` nodes of type `t4g.small`, all `Ready`, and four Argo CD
applications that are `Synced` and `Healthy`.

```bash
kubectl get nodes -L kubernetes.io/arch,node.kubernetes.io/instance-type
kubectl -n argocd get applications
```

**Expected:** three rows with `arm64` and `t4g.small`, then `dev`, `platform-data`,
`prod-sim` and `staging`, each `Synced` and `Healthy`.

**Why it matters:** the images are arm64-only, and the instance type is pinned in
the IaC, so a wrong architecture fails at plan time, not at runtime. The four
applications show that the GitOps loop is closed.

Also capture the node group, which shows the managed node group is `ACTIVE`:

```bash
aws eks describe-nodegroup --cluster-name lab-aegis \
  --nodegroup-name "$(aws eks list-nodegroups --cluster-name lab-aegis \
    --query 'nodegroups[0]' --output text)" \
  --query 'nodegroup.{status:status,types:instanceTypes,launchTemplate:launchTemplate.version}'
```

## 2. The live ALB, end to end

**Show:** the ALB hostname discovered from the Ingress, then the smoke test passing
8 of 8.

First discover the hostname. Do not type it:

```bash
kubectl -n aegis-dev get ingress aegis-api \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}{"\n"}'
```

Then mint a token in memory. The key stays on your machine, and the token is never
printed or written to disk:

```bash
TOKEN="$(cd /path/to/aegis-api && \
  JWT_ALGORITHM=RS256 JWT_ISSUER=aegis-local JWT_AUDIENCE=aegis-api \
  JWT_KEY="$(cat ~/.aegis/dev-jwt-private.pem)" \
  cargo run --quiet --bin aegis-token-fixture -- --subject demo --ttl 900 2>/dev/null)"
```

Run the smoke test, from the `aegis-gitops` checkout:

```bash
AEGIS_TOKEN="$TOKEN" ./scripts/smoke-test.sh aegis-dev
```

**Expected:** `PASS` for `healthz` 200, `readyz` 200, `create shipment` 201, the
replay returning 200 with the same shipment, two legal transitions returning 200,
the illegal transition returning 409, and events returning 200 with three events.
The last line reads `all 8 steps passed`.

A single curl for the liveness check, to show the endpoint without the script:

```bash
curl -s -o /dev/null -w '%{http_code}\n' \
  -H 'Host: aegis-dev.aegis.invalid' \
  "http://$(kubectl -n aegis-dev get ingress aegis-api \
    -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')/healthz"
```

**Expected:** `200`.

Show the ALB target group as healthy in the EC2 console, or from the CLI:

```bash
LB_ARN="$(aws elbv2 describe-load-balancers \
  --query "LoadBalancers[?contains(DNSName,'k8s-aegisdev')].LoadBalancerArn" --output text)"
TG_ARN="$(aws elbv2 describe-target-groups --load-balancer-arn "$LB_ARN" \
  --query 'TargetGroups[0].TargetGroupArn' --output text)"
aws elbv2 describe-target-health --target-group-arn "$TG_ARN" \
  --query 'TargetHealthDescriptions[].TargetHealth.State' --output text
```

**Expected:** `healthy`.

## 3. Kernel-level NetworkPolicy enforcement

This section has three parts. Capture them in order.

### 3a. The packet test

```bash
cd aegis-gitops && ./tools/verify-network-policy.sh
```

**Expected:** `dev -> staging` on 50051 and 8080 is `denied (RST, refused)`.
`dev -> data` on postgres 5432 and nats 4222 is `open`. DNS resolves. The last
line is `all network-policy checks passed`.

The denial is a refused connection, not a silent drop. Say so when you show it.
A timeout would also count, and the script accepts either.

### 3b. The policy chain as objects

```bash
kubectl -n aegis-staging get networkpolicies
kubectl -n aegis-staging get policyendpoints
kubectl -n aegis-staging get policyendpoints -o yaml | head -60
```

**Expected:** the `NetworkPolicy` objects, then the `PolicyEndpoint` objects the
controller generated from them. The endpoint lists pod IPs and host IPs, which is
how a name-based policy becomes an address-based kernel rule.

Also confirm the enforcer is on:

```bash
kubectl -n kube-system get ds aws-node \
  -o jsonpath='{range .spec.template.spec.containers[*]}{.name}{" "}{.image}{"\n"}{end}'
aws eks describe-addon --cluster-name lab-aegis --addon-name vpc-cni \
  --query 'addon.{status:status,version:addonVersion,config:configurationValues}' --output json
```

**Expected:** a container named `aws-eks-nodeagent` running the
`aws-network-policy-agent` image, and an add-on that is `ACTIVE` with
`enableNetworkPolicy` set to `"true"`.

### 3c. The metrics endpoint, and what it does not show

Port-forward to the agent's metrics port on one node's pod, then query it:

```bash
POD="$(kubectl -n kube-system get pods -l k8s-app=aws-node -o jsonpath='{.items[0].metadata.name}')"
kubectl -n kube-system port-forward "pod/$POD" 8162:8162 &
PF=$!; sleep 3
curl -s http://127.0.0.1:8162/metrics | grep -E '^awsnodeagent_aws_ebpf_sdk_latency_ms_count' | head
kill $PF
```

**Expected:** eBPF SDK call counters such as `LoadBpfFile`,
`attachIngressBPFProbe`, `attachEgressBPFProbe` and `updateEbpfMap-ingress`.

**Do not claim packet-drop counters.** The endpoint has none. The denial is
evidenced by the packet test in 3a, not by a metric.

### 3d. The kernel hook, on one node (optional, creates a short-lived privileged pod)

This needs a pod slot on the node. If the node is full, the pod stays `OutOfpods`.
Pick a node that has room, and delete the pod afterward.

```bash
NODE=ip-10-0-12-242.ap-southeast-2.compute.internal
kubectl run node-inspect --image=public.ecr.aws/docker/library/alpine:3.20 --restart=Never \
  --overrides="{\"spec\":{\"nodeName\":\"$NODE\",\"hostNetwork\":true,\"hostPID\":true,\"containers\":[{\"name\":\"node-inspect\",\"image\":\"public.ecr.aws/docker/library/alpine:3.20\",\"command\":[\"sleep\",\"600\"],\"securityContext\":{\"privileged\":true}}]}}"
kubectl wait --for=condition=Ready pod/node-inspect --timeout=180s
kubectl exec node-inspect -- sh -c 'apk add --no-cache iproute2 >/dev/null 2>&1
  D=$(ip -br link | awk "/^eni/{print \$1; exit}" | cut -d@ -f1)
  echo "== $D ingress"; tc filter show dev $D ingress
  echo "== $D egress";  tc filter show dev $D egress'
kubectl delete pod node-inspect --now
```

**Expected:** a `bpf` filter in both directions with `direct-action` and `jited`.

## 4. Clean teardown (Draft, not run)

**Do not run this until the screenshots are taken and you have decided to destroy the
cluster.** The destructive step is one flag. The preview is the default and deletes
nothing.

Preview:

```bash
cd aegis-gitops
AWS_PROFILE=aegis AWS_REGION=ap-southeast-2 ./scripts/teardown-eks.sh
```

**Expected:** the script lists what it would delete. It ends with
`PREVIEW: nothing was deleted`. The first step is to delete every Ingress, because
that is what makes the AWS Load Balancer Controller remove the ALB. Destroying the
cluster first would leave the ALB, and its hourly charge, behind.

When you are ready to act, and only then:

```bash
AWS_PROFILE=aegis AWS_REGION=ap-southeast-2 ./scripts/teardown-eks.sh --yes
```

The script then accounts for anything left over, such as a load balancer, a NAT
gateway, an unattached volume or a stack that did not delete. Capture its final
summary.

**Not in this guide:** `tofu destroy` by hand. The script drives it in the right
order. Running it directly skips the Ingress step.

## 5. AWS console views to capture

Capture these after section 2, while the cluster is still up:

- EKS console: the `lab-aegis` cluster, Compute tab (the node group `ACTIVE`), and
  Access tab. The three access entries are the AWS-managed EKS service role, the
  node role and the operator role. The authentication mode is `API_AND_CONFIG_MAP`,
  so the `aws-auth` ConfigMap still exists. It maps only the node role to
  `system:nodes`. Do not describe the cluster as having removed `aws-auth`.
- EC2 console: Load Balancers, the `k8s-aegisdev` ALB in state `Active`.
- EC2 console: Target groups, `healthy` targets. The targets are pod IPs on port
  8080, not node instance IDs, because the ALB uses `target-type: ip`.
- EC2 console: Instances, one of the three, with the Metadata options showing
  IMDSv2 required and a hop limit of 1.
