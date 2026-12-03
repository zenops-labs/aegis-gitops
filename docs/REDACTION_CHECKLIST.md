# Redaction checklist for published screenshots

**Status: Verified** for the files in `docs/screenshots/` as of this commit. Each file
was opened after redaction and checked. **Next action:** apply this checklist to any new
image before it is committed.

This file lists identifiers by **type**, not by value. The values are not written here,
because this repository must not contain an AWS account ID, a personal email address, a
workstation IP or a live resource identifier (`aegis-project` `AGENTS.md`).

## Rules

1. **Cover the whole value, not part of it.** A cover that leaves the first or last
   characters of an account ID or email still leaks it. Check the saved file.
2. **Keep the surrounding text readable.** Cover the value, not the command or the status.
3. **No credentials on any terminal screenshot.** An Argo CD admin password, a kubeconfig
   token, a JWT or a base64 Secret value must not appear. If one does, retake the shot.
4. **Check the file, not the screen.** Open the saved PNG and read it.
5. **Check the status bar.** Browser status lines show the full console URL on hover,
   including the account ID. It sits at the bottom edge of the image.

## Identifiers by type

| Type | Where it appears | Action |
| --- | --- | --- |
| AWS account ID (12 digits) | Console URLs, status-bar hover URLs, ARNs of roles and clusters | Cover every occurrence, including the parts of an ARN |
| Personal email | Shell prompts; Argo CD commit author lines | Cover |
| IAM user or account alias | Top-right of the console; `aws sts` output | Cover |
| Workstation public IP with `/32` | EKS Networking, public access source allowlist | Cover |
| EKS API server ID and OIDC issuer ID | API server endpoint; OIDC provider URL | Cover |
| VPC, subnet, security group, KMS key, ENI and EC2 instance IDs | Console pages and `kubectl` output | Not secret. Cover if a page is published outside this repository |
| Load balancer DNS name | EC2 Load Balancers; Ingress status | Not secret. The demo endpoint is named in the README |
| Node private DNS names and private IPs | `kubectl`; EKS and Argo CD pages | Not secret. Private RFC 1918 addresses |

## Files and what was covered

Names follow `docs/SCREENSHOT_INDEX.md`.

| File | Covered | Not covered, and why |
| --- | --- | --- |
| `01-argocd-applications-cli.png` | Prompt email | Nothing else |
| `03-ebpf-network-policy.png` | Prompt email | Nothing else |
| `11-ebpf-agent-metrics.png` | Prompt email | Nothing else |
| `12-argocd-ui-dev.png` | Commit author emails (sync and last sync) | Nothing else |
| `15-eks-nodes.png` | Node-group name, by the user | Node names are private |
| `16-eks-access.png` | Account ID in all three ARNs, principal and username | Nothing |
| `17-ec2-alb.png` | VPC ID, by the user | Load balancer name shows the public ALB prefix |
| `19-eks-pods-list.png` | Status-bar console URL, which holds the account ID | Nothing |
| `20-eks-node-detail.png` | Private node name, by the user | EC2 instance ID is visible. Not secret |
| `22-ebpf-tc-hook-node-inspect.png` | Prompt email | Nothing else |
| `23-policyendpoints-head.png` | Prompt email | Nothing else |
| `25-argocd-ui-dev-network.png` | Commit author emails | Nothing else |
| `26-argocd-ui-platform-data.png` | Commit author emails | Nothing else |
| `28-argocd-ui-staging-pods.png` | Commit author emails | Nothing else |
| `10-ebpf-tc-hook.png` | Prompt emails | Nothing else |
| `04-aws-eks-cluster.png` | Account ID in role ARN | Nothing else |

Files with no identifier that needs covering: `02`, `12b`, `13`, `14`, `18`, `21`, `24`,
`27`, `29`, `30`.

## Caption rule for `11-ebpf-agent-metrics.png`

The output is SDK call counts and latency summaries from the policy agent, metric names
`awsnodeagent_aws_ebpf_sdk_latency_ms_*`. It contains no packet-drop counter. The caption
must not say it counts dropped packets.

## Before any image is committed

- [ ] Every identifier in the table above that applies is covered in the saved file.
- [ ] The file was opened and read after covering. The status bar and the prompt were
      checked.
- [ ] No token, password or base64 Secret value is visible.
- [ ] The file name matches `SCREENSHOT_INDEX.md`.
- [ ] `git diff --cached` shows only the PNG and the Markdown that embeds it.
