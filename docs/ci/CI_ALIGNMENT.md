# CI/CD alignment across the Aegis repositories

**Status:** `Verified` by inspection on 2026-12-02. **No workflow has ever run
in any of the five repositories** — there is no runner — so everything below
describes what the files say, not what they do.
**Next action:** the four findings marked *actionable* in §4 need decisions
outside this repository; none was changed here.

Scope: every `.github/workflows/*` file in `aegis-api`, `aegis-shipment`,
`aegis-gitops`, `aegis-infrastructure` and `aegis-project`. That is exactly
**two files** — `aegis-api/.github/workflows/ci.yml` and
`aegis-shipment/.github/workflows/ci.yml`. `aegis-gitops`,
`aegis-infrastructure` and `aegis-project` have **no workflow** at all.

---

## 1. Are actions pinned by SHA?

**Yes, in both files. Every `uses:` is a 40-character commit SHA.** No action in
either repository is on a mutable tag, a major-version tag, or `master`.

| Repository | `uses:` steps | SHA-pinned | Mutable | Distinct actions |
| --- | --- | --- | --- | --- |
| `aegis-api` | 10 | **10** | 0 | `actions/checkout@3d3c42e5…` (v7.0.1), `actions/cache@55cc8345…` (v6.1.0), `actions/upload-artifact@cf430e03…` (v7.0.2) |
| `aegis-shipment` | 11 | **11** | 0 | the same three |
| `aegis-gitops` | 0 | — | — | no workflow |
| `aegis-infrastructure` | 0 | — | — | no workflow |

The version comment beside each SHA (`# v7.0.1`) is what makes a pin reviewable;
without it a SHA is opaque and the next person bumps it to whatever they
recognise.

## 2. Hardcoded credentials or account identifiers?

**None.** No access key, token, password, 12-digit account identifier, or
`secrets.` expression appears in either workflow.

| Check | `aegis-api` | `aegis-shipment` |
| --- | --- | --- |
| `secrets.` expressions | none | none |
| Access keys / tokens / PATs | none | none |
| 12-digit account IDs | none | none |
| `docker login` to a registry | none | none |
| Job-level `permissions:` | every job | every job |
| Workflow default permissions | `permissions: {}` | `permissions: {}` |
| Push to a registry | none | none |

The one password-shaped literal is `POSTGRES_PASSWORD: local-ci-only` in the
shipment integration job, and it is correct: it is generated inside the job for a
throwaway service container bound to loopback, is not a repository secret, and
dies with the job. A comment says so, which is what keeps the next reader from
"fixing" it into a secret.

## 3. Are images referenced by digest?

**Where images are referenced at all, yes. The product images are not referenced,
because no workflow builds or publishes one.**

| Image reference | Repository | Form |
| --- | --- | --- |
| `postgres@sha256:f9cf3e1f…` (`17-alpine`) | shipment, `integration` service | **digest** |
| `nats@sha256:e4bf19f1…` (`2.11-alpine`) | shipment, `integration` service | **digest** |
| `rust:1.97-bookworm@sha256:6e957ef0…` | both Dockerfiles | **digest** |
| `gcr.io/distroless/cc-debian12:nonroot@sha256:9ae63936…` | both Dockerfiles | **digest** |
| `aegis-api:ci`, `aegis-shipment:ci` | `image-scan` job | **local tag only** — built in the runner and never pushed, so there is no digest to reference |

The `image-scan` job builds with `docker build -t aegis-api:ci .` and never
pushes. That is a tag, and it is acceptable precisely because the image never
leaves the runner: nothing schedules it and nothing pulls it. The moment a push
job is added, the reference that reaches a cluster must be a digest, and that is
the gap in §4.1.

## 4. Findings

### 4.1 No workflow builds, scans or pushes an image to ECR — actionable

Both repositories build an image only inside `image-scan`, which runs on an
amd64 GitHub runner and does not push. Meanwhile:

- every cluster node is **arm64**, so an image built on an amd64 runner without
  `--platform linux/arm64` would be rejected at runtime with `exec format error`;
- the overlays expect `<registry>/<env>/<service>@sha256:…` in six places, which
  nothing produces;
- `docs/IMAGE_DIGESTS.md` §4 documents the manual push that a pipeline should
  replace.

This is the largest gap between the pipelines and the deployment. It is not fixed
here: a push job needs an OIDC role, a repository environment, and an
`id-token: write` permission, and approving that is a decision for
`coordination/APPROVALS.md` (AEGIS-067 covers image builds; AEGIS-056 covers
signing and is still `Awaiting approval`).

### 4.2 Action versions are ahead of their commonly advertised tags — verify

The pins are `actions/checkout` **v7.0.1**, `actions/cache` **v6.1.0` and
`actions/upload-artifact` **v7.0.2**. These are recorded as SHAs and were not
resolvable without network access to the API, so this document does **not** claim
they are right — only that they are consistent between the two repositories.
Before the first real run, resolve each one:

```bash
gh api repos/actions/checkout/git/ref/tags/v7.0.1 \
  --jq '.object.sha'   # must equal 3d3c42e5aac5ba805825da76410c181273ba90b1
```

A SHA that exists but belongs to a different release than its comment is a pin
that reads as reviewed and is not.

### 4.3 `aegis-gitops` has no CI at all — the repository with a live checker

`tools/verify-overlays.rb`, `tools/verify-argocd.sh`,
`tools/verify-cloud-readiness.sh` and `tools/verify-network-cidr.sh` are exactly
the checks a GitOps repository should run on every pull request, and they already
pass when run by hand:

```
$ ruby tools/verify-overlays.rb          -> RESULT: PASS
$ ./tools/verify-argocd.sh               -> RESULT: PASS (install values,
                                            ApplicationSet template)
$ ./tools/verify-cloud-readiness.sh      -> RESULT: PASS (0 errors)
$ ./tools/verify-network-cidr.sh         -> RESULT: PASS (0 errors)
```

Nobody runs them on a merge. `verify-argocd.sh` needs `helm`, `kubectl`, `ruby`
and `go`; `verify-network-cidr.sh` needs a live cluster and is therefore a
post-merge job or a labelled one, not a pull-request gate.

A minimal, honest workflow for this repository runs the three that need no
cluster (`verify-overlays.rb`, `verify-argocd.sh`, `verify-cloud-readiness.sh`)
on `pull_request`, with SHA-pinned actions, `permissions: {}` and one
`contents: read` per job — the same shape as the two service workflows.

This is safe to add and clearly wrong to omit, but it is a new file in a
repository whose commits must also satisfy `AGENTS.md`'s handoff rules, and the
author of this report is not the owner of that decision. Recorded, not applied.

### 4.4 `aegis-infrastructure` has no CI, and cannot have a useful one yet

`tofu fmt -check`, `tofu init -backend=false` and `tofu validate` are the three
local actions `AGENTS.md` permits without an apply. They need no credentials and
would catch a provider-schema break on every pull request. No workflow exists.

No `tofu plan` job is proposed: a plan needs credentials, and the repository's own
rule is that no cloud action happens without an approval recorded for it.

### 4.5 Not every check can be applied where it was written

Three of this repository's four checkers run on a laptop against a **live
cluster**, and that is worth stating before anyone automates them:

| Check | Needs | Runnable on a pull request? |
| --- | --- | --- |
| `verify-overlays.rb` | `kubectl` (`kubectl kustomize`), Ruby | yes, no cluster |
| `verify-argocd.sh` | `helm`, `kubectl`, Ruby, Go; downloads the chart | yes, no cluster (needs network) |
| `verify-cloud-readiness.sh` | `kubectl kustomize`, Ruby | yes, no cluster |
| `verify-network-cidr.sh` | **a live cluster** (reads the `kubernetes` Service) | **no** — post-merge only |

`verify-argocd.sh` is the one to be careful about automating: it renders the
chart from `https://argoproj.github.io/argo-helm`, so a pull-request job depends
on a third-party network endpoint and on the chart version still existing. A pin
that cannot be fetched is a red pipeline that says nothing about the change.

## 5. Summary

| Question | `aegis-api` | `aegis-shipment` | `aegis-gitops` | `aegis-infrastructure` |
| --- | --- | --- | --- | --- |
| Actions SHA-pinned | yes, 10/10 | yes, 11/11 | n/a | n/a |
| Mutable tags | none | none | n/a | n/a |
| Hardcoded credentials | none | none | n/a | n/a |
| Account identifiers | none | none | n/a | n/a |
| Images by digest | services yes, products not built | services yes, products not built | overlays yes, pseudo-digests* | n/a |
| Job permissions scoped | yes | yes | n/a | n/a |
| Pushes to a registry | no | no | n/a | n/a |
| Workflow has ever run | **no** | **no** | n/a | n/a |

\* The overlays carry real 64-hex digests for the ECR images, but those were
recorded during the EKS deployment and are not produced by CI. A digest nothing
can regenerate is a reviewed constant, not a pipeline output.
