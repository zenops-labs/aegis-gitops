# Redaction checklist for published screenshots

**Status: Draft.** **Next action:** for each image listed below, check it against
the table, cover every item that is present, open the result and confirm the cover
holds, then commit the image.

This file lists identifiers by **type**, not by value. The values are not written
here, because this repository must not contain an AWS account ID, a personal email
address, a workstation IP or a resource identifier from the live account
(`aegis-project` `AGENTS.md`). Find each value on the screen and cover it.

## Rules

1. **Cover, do not crop, when an identifier is in the middle of a useful line.**
   A crop can leave part of the value in the file metadata or the clipboard. Use a
   solid black fill over the value.
2. **Keep the surrounding text readable.** A reviewer must still see the command, the
   status and the count. Cover the value only.
3. **Zero credentials on any terminal screenshot.** An Argo CD admin password, a
   kubeconfig token, a JWT or a base64 Secret value must not appear. If one does,
   retake the screenshot. Covering is not enough, because the value was on screen.
4. **Check the file, not the screen.** Open the saved PNG and confirm each cover.
5. **Metadata.** Screenshots from macOS carry no location data, but a file saved from
   a browser can carry the page URL. Check the URL bar before saving.

## Identifiers by type

| Type | Where it appears | Cover? |
| --- | --- | --- |
| AWS account ID (12 digits) | Console header and URLs; ARNs of the cluster, the cluster role and the node roles | Yes, every occurrence |
| IAM user or account alias | Top-right of the AWS Console; any `aws sts` output | Yes |
| Personal email | Shell prompts in terminal captures; Argo CD commit author lines | Yes |
| Workstation public IP, with `/32` | EKS cluster, Networking, public access source allowlist | Yes |
| EKS API server ID and OIDC issuer ID | API server endpoint; OIDC provider URL | Yes, both occurrences |
| VPC, subnet, security group and KMS key IDs | VPC, Subnets, Security Groups, KMS, EKS Networking | Not secret, but cover if the page is public. Keep the resource names |
| Load balancer DNS name | EC2 Load Balancers; Ingress status | No. The demo endpoint is public and named in the README. Cover if the page shows a different one |
| Node private DNS names | `kubectl get nodes`; EKS compute pages | No. Private, and in the docs. Cover only if an account ID is in the same line |
| Node and pod private IPs | `kubectl`, the policy output | No. Private RFC 1918 addresses |

## Images and what to check

File names follow `docs/SCREENSHOT_INDEX.md`. Images marked *not on disk* have not
been saved in the repository yet.

| File | Shows | Cover |
| --- | --- | --- |
| `04-aws-eks-cluster.png` | EKS cluster overview | Done: account ID in the role ARN |
| `10-ebpf-tc-hook.png` | `tc filter show` on a pod ENI | Done: email in both prompt lines |
| `10-eks-cluster-overview.png` (*not on disk*) | Cluster status, Kubernetes version, node count | Account ID in the ARN; allowlist CIDR; API server ID; email in prompt |
| `10a-eks-workloads.png` (*not on disk*) | Workloads, pod counts | Email in prompt, if shown |
| `10b-eks-nodes.png` (*not on disk*) | Node utilization | Node private DNS names: no. Account ID if the page header is visible |
| `10c-eks-access.png` (*not on disk*) | Access entries, authentication mode, Pod Identity | Account ID in each role ARN; IAM user or alias |
| `10d-ec2-alb.png` (*not on disk*) | Load balancer provisioned by the controller | Account ID in the ARN; VPC and subnet IDs if you want them hidden |
| `11-ebpf-agent-metrics.png` (*not on disk*) | `ebpf_sdk` counters from `:8162/metrics` | Email in prompt. Check that no pod name shows an account ID |
| `12-argocd-ui-dev.png` (*not on disk*) | Argo CD resource tree for `dev` | Commit author email; repository URL if it shows a fork owner |
| `12b-argocd-apps.png` (*not on disk*) | Four applications, Synced and Healthy | Commit author email |

## Caption rule for `11-ebpf-agent-metrics.png`

The `:8162/metrics` endpoint does not expose packet-drop counters. The caption must
say the counters are SDK call counts for the policy agent. It must not say they count
dropped packets. The `10-ebpf-tc-hook.png` capture shows only that the hook is
attached.

## Before any image is committed

- [ ] Every row above that applies is covered in the PNG, and the PNG opened and checked.
- [ ] No account ID, email, workstation IP, API server ID or OIDC ID is visible.
- [ ] No token, password or base64 Secret value is visible.
- [ ] The file name matches the index.
- [ ] `git diff --cached` shows only the PNG and the Markdown that embeds it.
