# Image references: what runs where, and how the digest is injected

**Status:** `Proposed` — the mechanism is in place and renders; no digest has been
injected because no image has been pushed. Two verification scripts disagree by
design until one is (see "Why verify-overlays.rb is red").
**Next action:** follow §4 once `tofu apply` has created the repositories and CI
has pushed the first images. Record the digests, then delete `overlays/local/`
when the lab gains a registry.

## 1. What each overlay currently renders

```
$ kubectl kustomize overlays/dev | grep image:
image: AWS_ACCOUNT_ID.dkr.ecr.ap-southeast-2.amazonaws.com/dev/aegis-api@sha256:DIGEST_FOR_DEV_AEGIS_API
image: AWS_ACCOUNT_ID.dkr.ecr.ap-southeast-2.amazonaws.com/dev/aegis-shipment@sha256:DIGEST_FOR_DEV_AEGIS_SHIPMENT
```

staging and prod-sim are identical except for the `dev` path segment and the
digest placeholder token. Nothing is shared, so promoting one environment does
not move another.

## 2. The ECR repository names, and where they come from

`aegis-infrastructure/modules/ecr/main.tf` creates one repository per service,
named `"${var.env}/${each.value}"`, from `repository_names = ["aegis-api",
"aegis-shipment"]`.

So the repository name is **namespace-prefixed, and the prefix is `var.env`, not
the GitOps overlay name**. With the only environment that has a configuration in
this repository today, `envs/lab` (`env` defaults to `"lab"`), `tofu apply`
creates:

```
lab/aegis-api
lab/aegis-shipment
```

and the registry URL from the `ecr_repository_urls` output follows:

```
<account>.dkr.ecr.ap-southeast-2.amazonaws.com/lab/aegis-api
```

There is **no** `dev/aegis-api` or `staging/aegis-api` repository until a
configuration that sets `env = "dev"` (or `"staging"`) is applied. That
mismatch is the single largest gap between this repository and a working EKS
deploy, and it is recorded here rather than papered over: the overlays below
carry `dev/`, `staging/` and `prod-sim/` because those are the environment
identities Argo CD and the namespaces already use, and the infrastructure must
be changed to match them (or one overlay must be introduced for `lab`). See
§6.

`prod-sim` is a local simulation of production, not an AWS environment. It has
no ECR repository and will not get one; its overlay carries the path it would
need so that the shape is uniform and the difference is visible in a diff.

## 3. Why the host is a placeholder and not a number

`AWS_ACCOUNT_ID.dkr.ecr.ap-southeast-2.amazonaws.com` is written literally into
every overlay and every check. It stands for the registry host, which is:

```
<aws account id>.dkr.ecr.<region>.amazonaws.com
```

The substitution happens at deploy time from the `ecr_repository_urls` output of
`aegis-infrastructure`. Three reasons it is not committed:

1. `modules/ecr/outputs.tf` marks `registry_id` `sensitive` precisely because it
   is an account identifier, and this repository's rules forbid committing one.
2. The value does not exist until the apply that creates the account's estate.
3. A committed account id is a value that is right for one account and silently
   wrong for every fork.

So the placeholder is honoured where it can be checked and substituted where it
must be: `tools/verify-overlays.rb` asserts every image starts with it, which is
what catches a typo in the repository path.

## 4. How to inject a digest

```bash
# 1. Push, and read back the digest ECR computed. The digest is not the local
#    one: ECR's is authoritative for what it stores.
aws ecr describe-images \
  --region ap-southeast-2 \
  --repository-name lab/aegis-api \
  --image-ids imageTag=<git-sha> \
  --query 'imageDetails[0].imageDigest' --output text

# 2. Write it into the ONE overlay that should run it. No script rewrites the
#    other two: promotion is a reviewed diff, which is the whole point of
#    keeping one file per environment.

# 3. Prove it before syncing.
ruby tools/verify-overlays.rb        # must print RESULT: PASS
./tools/verify-cloud-readiness.sh    # must print RESULT: PASS

# 4. At deploy time only, replace the host. Kustomize is not used for this: the
#    render that reaches the cluster is produced by whichever tool applies it,
#    so the substitution belongs there, not in a post-processed file that no
#    check has seen.
```

A digest is 64 lowercase hex characters. `tools/verify-overlays.rb` and
`tools/verify-cloud-readiness.sh` both reject anything else, because kustomize
accepts `sha256:ANYTHING` without complaint and an unfilled digest fails on the
cluster as `ImagePullBackOff` — a symptom that names the registry, not the
variable.

## 5. Why the local cluster keeps a tag

`k3d image import` loads a locally built image into the node's containerd under a
local tag. Nothing pushed it to a registry, so it has no digest, and inventing
one would be worse than naming the tag honestly.

`overlays/local/<env>/` therefore overrides **only the image name**. It is
registered with neither Argo CD (whose ApplicationSet enumerates the three
environment paths explicitly) nor the cloud-readiness or CIDR checks (which skip
it). `tools/verify-overlays.rb` checks it the other way round: that it differs
from its environment overlay in the images and in nothing else. See
`overlays/local/README.md`.

This is the one place a mutable tag is permitted. It does not reach production:
an image with no digest cannot be built by any environment overlay, and none of
`base/`, `overlays/<env>/` or `platform/` renders one.

## 6. Why `verify-overlays.rb` is red, and why that is not a weakened check

The old rule in that script accepted two literal strings — `aegis-api:tpfinal`
and `aegis-shipment:metrics` — anywhere, because the environment overlays carried
them. That was the bug this work removes: it let the state that reaches EKS be a
mutable local tag.

The rule now is that an environment overlay carries a digest, a real one. All
six are placeholders today, so the script fails. Making it pass by tolerating
`DIGEST_FOR_…` would restore exactly the hole that was just closed — a check
that accepts a placeholder is a check that accepts whatever was typed.

The split between the two scripts is deliberate and is stated in both:

| question | script | today |
|---|---|---|
| Is this tree internally coherent, and could it reach EKS? | `verify-cloud-readiness.sh` | **FAIL** (3 unfilled digests) |
| May this be promoted to EKS? | `verify-overlays.rb` | **FAIL** (same 6) |

Both are red, and neither red is a regression in a rule — it is the honest state
of a tree whose images have not been built. Before this change both were green,
because the overlays carried a mutable tag and the cloud-readiness check
*exempted* it (`grep -v 'REPLACED-BY-OVERLAY'` and a "accepted locally" warning)
while `verify-overlays.rb` whitelisted the two tag strings. A green here meant
"a tag is fine", which is the opposite of the non-negotiable.

The tree is not blocked by this: the lab runs `overlays/local/<env>/`, which is
checked and passes. What is blocked is promotion, which should be blocked until
there is a digest to promote.

## 7. What still has to change, outside this repository

- A configuration with `env` set to `dev` and `staging`, or a decision that the
  EKS environment is called `lab`. Without it the repository paths in the
  overlays do not exist (§2).
- CI must push and record the digest per environment (§4), and must not push
  the same build to two environment paths by accident — each push is a separate
  ECR image with a separate digest.
- The host substitution must exist in whatever applies the manifests. Nothing in
  this repository can do it, and doing it with a rendered manifest committed
  back to Git would defeat the point.
