# Local cluster targets (AEGIS-061).
#
# These belong here rather than in aegis-project's Makefile: they operate on
# this repository's own values and manifests, and aegis-project's Makefile is
# explicitly limited to planning, validation and preflight.

SHELL := /bin/bash
.DEFAULT_GOAL := help

CILIUM_CHART_VERSION ?= 1.20.5

.PHONY: help
help: ## Show available targets
	@awk 'BEGIN {FS = ":.*##"} /^[a-zA-Z0-9_-]+:.*?##/ { printf "  \033[36m%-22s\033[0m %s\n", $$1, $$2 }' $(MAKEFILE_LIST)

.PHONY: cluster-up
cluster-up: ## Create the local k3d cluster with Cilium if it does not exist
	@./scripts/cluster-up.sh

.PHONY: cluster-down
cluster-down: ## Delete the local cluster and everything in it
	@k3d cluster delete aegis

.PHONY: cluster-status
cluster-status: ## Show node, CNI and Cilium pod state
	@kubectl get nodes -o wide
	@echo
	@kubectl -n kube-system get ds -l 'k8s-app in (cilium,cilium-operator)' 2>/dev/null || true
	@echo
	@kubectl -n kube-system get pods -l 'k8s-app in (cilium,cilium-operator,hubble-relay,hubble-ui)' -o wide 2>/dev/null || true

.PHONY: verify-cni
verify-cni: ## Fail if anything but Cilium is providing the CNI or enforcing policy
	@./scripts/verify-cni.sh

# The two AWS-facing targets take their arguments from the environment, so
# `make teardown-preview` is safe to run any time and `make smoke` cannot be run
# by accident without a namespace.
#
# A missing NS fails here rather than inside the script, where the message would
# be about an empty argument rather than about the missing variable.
.PHONY: smoke
smoke: ## Smoke-test a deployed environment through its ALB: make smoke NS=aegis-dev (needs AEGIS_TOKEN)
	@test -n "$(NS)" || { echo 'NS is required, e.g. make smoke NS=aegis-dev' >&2; exit 2; }
	@./scripts/smoke-test.sh "$(NS)"

.PHONY: teardown-preview
teardown-preview: ## Print what scripts/teardown-eks.sh would delete; deletes nothing
	@./scripts/teardown-eks.sh --dry-run
