## What changed

<!-- One paragraph. What exists now that did not before. -->

## Why

<!-- The requirement, decision or finding this serves. Link it: R-0xx, D-0xx, ADR-0xxx, AEGIS-0xx. -->

## How it was verified

<!-- The exact command and its result. "Tests pass" is not verification. -->

```
$ 
```

Evidence path (if any): `coordination/reports/<task-id>/`

## What could break

<!-- Blast radius, especially for infrastructure or contract changes. -->

## Rollback

<!-- The specific revert or destroy step. -->

## Checklist

- [ ] Acceptance criteria were not modified after approval
- [ ] An independent person (not the author) reviewed this diff, or the review gap is stated below
- [ ] No credential, token, state file, plan output, kubeconfig or account identifier is included
- [ ] Documentation updated, including newly discovered failure modes
- [ ] `make validate` passes
- [ ] Task status in `coordination/tasks.yaml` reflects reality

## Reviewer

<!-- Name, or "no reviewer available — see OPEN_QUESTIONS Q-01". Do not leave blank. -->
