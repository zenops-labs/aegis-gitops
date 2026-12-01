# The local-cluster image override

**Status:** `Verified` — renders, and the lab cluster reconciles the tag this
produces (`kubectl -n aegis-dev get deploy -o jsonpath='{..image}'` reports
`aegis-api:tpfinal`).
**Next action:** delete this directory and the two exceptions in
`tools/verify-overlays.rb` when the lab gains a registry, because none of it is
needed once images arrive by digest locally too.

## What this directory is

`overlays/<env>/` is the **source of truth** for what runs in an environment. Its
`images:` block writes the EKS reference at a digest:

```
AWS_ACCOUNT_ID.dkr.ecr.ap-southeast-2.amazonaws.com/dev/aegis-api@sha256:DIGEST_FOR_DEV_AEGIS_API
```

That cannot run on the k3d lab. There is no registry: `k3d image import` puts a
locally built image into the node's containerd with a local tag, and an imported
image has no digest because nothing pushed it anywhere. Pointing the lab at
`<something>.amazonaws.com/...@sha256:...` produces `ErrImageNeverPull`, because
the registry host does not resolve.

So each environment has a thin override here that changes **only the image
name**:

```
overlays/local/<env>/  ->  resources: [../../<env>]
                            images: [replace the ECR name with the local tag]
```

## Why a second directory, and not a switch inside the environment overlay

- **Kustomize cannot read the overlay path.** Relative paths in `resources:` are
  resolved from the parent overlay directory, so an override has to live at
  `overlays/local/<env>/` to reach `../../<env>`. Putting it at
  `overlays/<env>-local/` is refused by the load restrictor.
- **`--enable-alpha-plugins` is not available** in the kubectl-bundled kustomize
  this repository is verified against, so a `--load-restrictor` swap is not a
  candidate either.
- **Post-renderers are applied after build**, so a sed-based substitution would
  bypass every structural check in `tools/verify-overlays.rb` — it would prove
  nothing about the bytes the cluster receives.

## Two rules this directory must keep

1. **Nothing else is overridden here.** A field copied from `overlays/<env>/`
   becomes a second writer for that field, and the two drift. If the lab needs a
   different replica count, that is a decision for the environment overlay.
2. **The mutable tag lives here and nowhere else.** These three directories are
   the only ones where `tools/verify-overlays.rb` accepts a tag without a
   digest, and it checks that the tag it accepts is the one the override
   produces, not an arbitrary string. It also fails if any other overlay, or
   `base/`, renders a mutable tag.

## How the lab applies it

```bash
kubectl apply -k overlays/local/dev
```

Argo CD does **not** apply these. `argocd/applications/applicationset.yaml`
enumerates `overlays/dev`, `overlays/staging` and `overlays/prod-sim`
explicitly, so nothing under `overlays/local/` can become an Application by
being added here. That is deliberate: the local override is for a person
building an image on a laptop, not for the GitOps loop, which should keep
reporting the drift between the lab and the declared state.
