# Screenshot index

**Status: Verified** for the files below. Each file was opened after redaction and
checked by eye. **Next action:** none for the set; the remaining gaps are listed at the
end.

Redaction rules and the checklist are in [`REDACTION_CHECKLIST.md`](REDACTION_CHECKLIST.md).

## Files

| File | Shows | Redaction applied |
| --- | --- | --- |
| `01-argocd-applications-cli.png` | `kubectl -n argocd get applications`: 4 of 4 Synced and Healthy | Email in prompt |
| `02-live-alb-smoke-test.png` | Authenticated 8-step smoke test, 8 of 8 PASS, live ALB | None needed |
| `03-ebpf-network-policy.png` | `verify-network-policy.sh`: cross-environment RST, data plane open | Email in prompt |
| `04-aws-eks-cluster.png` | EKS cluster overview | Account ID in role ARN |
| `10-ebpf-tc-hook.png` | `tc filter show` on a pod ENI: `direct-action`, `jited` | Email in prompts |
| `11-ebpf-agent-metrics.png` | `curl localhost:8162/metrics`: eBPF SDK call counts and latency | Email in prompt |
| `12-argocd-ui-dev.png` | Argo CD resource tree for `dev` (tree view) | Commit author emails |
| `12b-argocd-apps.png` | Argo CD applications tiles: dev, platform-data, prod-sim, staging, Healthy and Synced | None needed |
| `13-eks-cluster-overview.png` | EKS cluster list: `lab-aegis`, Active, Kubernetes 1.34 | None needed |
| `14-eks-workloads.png` | Workload status: 28 pods running, 3 DaemonSets | None needed |
| `15-eks-nodes.png` | Three `t4g.small` Spot nodes in one managed node group | Node-group name partly covered by the user |
| `16-eks-access.png` | Three IAM access entries | Account ID in each ARN |
| `17-ec2-alb.png` | EC2 load balancer: internet-facing, 2 AZs | VPC ID partly covered by the user |
| `18-eks-cluster-resources.png` | Cluster resources: 28 pods, 3 nodes, 3 access entries, 1 Pod Identity, EKS API and ConfigMap auth mode | None needed |
| `19-eks-pods-list.png` | Pods list, 28 running | Account ID in the status-bar console URL |
| `20-eks-node-detail.png` | One node: Ready, `linux/arm64`, `t4g.small`, Spot | Private node name partly covered by the user. EC2 instance ID visible |
| `21-eks-node-capacity.png` | Same node: 11 of 11 pods allocated | None needed |
| `22-ebpf-tc-hook-node-inspect.png` | `tc filter show` on the node ENI, run via a privileged inspection pod | Email in prompt |
| `23-policyendpoints-head.png` | `policyendpoints` list, first part, after verify | Email in prompt |
| `24-policyendpoints-tail.png` | `policyendpoints` list, remaining namespaces | None needed |
| `25-argocd-ui-dev-network.png` | Argo CD network view for `dev`: ALB, Service, Deployment, Pod | Commit author emails |
| `26-argocd-ui-platform-data.png` | Argo CD tree for `platform-data`: NATS, Postgres, NetworkPolicies | Commit author emails |
| `27-argocd-nats-jetstream-logs.png` | NATS pod log: JetStream started, ready on 4222 | None needed |
| `28-argocd-ui-staging-pods.png` | Argo CD pods view for `staging`, grouped by node | Commit author emails |
| `29-argocd-applicationsets.png` | Argo CD ApplicationSets: `aegis-environments-auto`, `aegis-environments-manual` | None needed |
| `30-argocd-resources-list.png` | Argo CD resources list across the four applications | None needed |

## Captions must not claim what the images do not show

- `11-ebpf-agent-metrics.png` shows SDK call counts and latency summaries from the
  policy agent. The metric names are `awsnodeagent_aws_ebpf_sdk_latency_ms_*`. There is
  no packet-drop counter in this output, so no caption may say packets were dropped.
- `10-ebpf-tc-hook.png` and `22-ebpf-tc-hook-node-inspect.png` show that the eBPF
  program is attached to the ENI. They do not show per-packet verdicts.
- The Argo CD images show sync and health state. None of them shows a canary, a traffic
  split or Argo Rollouts, because none is installed.

## Still missing

| Planned | What it would show | How to get it |
| --- | --- | --- |
| `05b-alb-targets-healthy.png` | Target group with one healthy target on 8080 | EC2 > Target Groups > the `k8s-aegisdev` group > Targets tab. Cover the account ID in the target group ARN |
| `31-outbox-rows.png` | Outbox rows after a create | A count query on the `outbox` table. Show the count, not the payloads |
| `32-teardown-summary.png` | Output of `teardown-eks.sh --yes` | Take it last, after teardown is approved |

Teardown has not been run. `docs/SCREENSHOT_INDEX.md` records that it is pending.
