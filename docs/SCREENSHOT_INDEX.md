# Screenshot index and redaction checklist

**Status: Draft.** Files marked *committed* are in `docs/screenshots/`. Files marked
*to save* have been captured but are not yet in the repository.
**Next action:** save each *to save* image under the name below, redact it as the
checklist says, then commit.

## Rules before any image is committed

1. **No AWS account ID.** The 12-digit number in ARNs must be covered. The repository
   rule forbids committing it, and an image is a copy of the text.
2. **No personal email or login name.** Shell prompts and Argo CD commit lines show the
   operator's email. Cover it.
3. **No credentials.** Never show the Argo CD admin password, a JWT, or a database
   password on screen. If one appears, retake the shot.
4. **Private IPs and node names are acceptable.** They are inside the VPC and are
   already in the documentation.
5. **Public ALB hostname is acceptable.** It is the demo endpoint, and the README
   already names it.

To redact, use Preview's Shape tool and fill with black, or ImageMagick:

```bash
magick in.png -fill black -draw "rectangle X1,Y1 X2,Y2" out.png
```

Check the output by opening it, not by trusting the coordinates.

## Index

| File | Shows | Status | Redact |
| --- | --- | --- | --- |
| `01-eks-graviton-argocd.png` | Nodes, `kubectl -n argocd get applications` 4 of 4 | to save | prompt email |
| `02-live-alb-smoke-test.png` | Smoke test, 8 of 8 PASS, live ALB | to save | prompt email |
| `03-ebpf-network-policy.png` | Packet test and PolicyEndpoints | to save | prompt email |
| `04-aws-eks-cluster.png` | EKS cluster overview | **committed** | account ID in the role ARN (done) |
| `05-aws-alb-lb-active.png` | Load balancers, `k8s-aegisdev` Active | to save | account ID in the Load balancer ARN row |
| `05b-alb-targets-healthy.png` | Target group, 1 healthy target on 8080 | to save | account ID in the target group ARN, at the top |
| `06-eks-compute-nodes.png` | Three `t4g.small` Spot nodes, node group Active | to save | none seen |
| `07-eks-access-entries.png` | Three IAM access entries | to save | account ID in all three ARNs |
| `08-eks-cluster-monitoring.png` | API server request graphs | to save | none seen |
| `09-eks-resources-workloads.png` | Workload status, pods and deployments | to save | none seen |
| `10-ebpf-tc-hook.png` | `tc filter show` on a pod ENI, `direct-action` and `jited` | **committed** | login email in the prompts (done) |
| `11-ebpf-agent-metrics.png` | `:8162` eBPF SDK counters | to save | prompt email |
| `12-argocd-ui-dev.png` | Argo CD app tree for `dev` | to save | commit author email in the header |
| `12b-argocd-ui-platform-data.png` | Argo CD app tree for `platform-data` | to save | commit author email |
| `12c-argocd-ui-staging.png` | Argo CD app tree for `staging` | to save | commit author email |
| `12d-argocd-ui-prod-sim.png` | Argo CD app tree for `prod-sim` | to save | commit author email |
| `13-outbox-rows.png` | Count from the `outbox` table | to save | none, if the output is a count only |

## Notes on what each image is *not*

- `11-ebpf-agent-metrics.png` shows eBPF SDK call counters only. It has **no
  packet-drop counter**, and the caption must not say it does.
- `10-ebpf-tc-hook.png` shows the hook is attached. It does not show per-packet
  verdicts, and it does not measure lookup cost.
- The Argo CD screenshots show sync and health state. They show no Argo Rollouts,
  canary or traffic split, because none is installed.
