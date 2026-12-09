# k8s-gitops: everything that runs inside the clusters. The only entrypoint; `make help` lists the targets.
# Every target takes CLUSTER=<inventory name in the infra repo>. One Helm release per component in components/,
# deployed in the order of components.txt. Argo CD will later read the same folders.

SHELL := /bin/bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help
.NOTPARALLEL:
MAKEFLAGS += --no-print-directory

# ---- Parameters ---------------------------------------------------------------------------------------
CLUSTER   ?=
COMPONENT ?=
# The infra k8s-cluster folder: its `make bootstrap` installs the pinned helm (+ helm-diff) and kubectl in .cache/bin.
# Default: the sibling folder in this repository. Set INFRA_DIR= once k8s-gitops lives in a repository of its own.
INFRA_DIR ?= $(abspath $(CURDIR)/../k8s-cluster)

# ---- Derived ------------------------------------------------------------------------------------------
TOOLS := $(INFRA_DIR)/.cache/bin
# Written by `make kubeconfig CLUSTER=...` in the infra repo. Set here, not taken from the shell, so a target can
# only ever reach the cluster named by CLUSTER.
export KUBECONFIG := $(HOME)/.kube/$(CLUSTER).conf
export PATH       := $(TOOLS):$(PATH)
COMPONENTS = $(shell awk '/^[a-z]/ { print $$1 }' components.txt)

.PHONY: help secrets diff deploy deploy-all status _cluster _component

help: ## Show this help
	@printf 'Usage: make <target> CLUSTER=<name> [COMPONENT=<name>] [INFRA_DIR=<infra k8s-cluster folder>]\n\n'
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "} {printf "  %-12s %s\n", $$1, $$2}'
	@printf '\nClusters (clusters/): %s\nComponents (components.txt, in deploy order): %s\n' "$$(ls -m clusters)" "$(COMPONENTS)"

secrets: _cluster ## Create the Secrets in secrets/README.md with random values where missing (never overwrites, never prints)
	scripts/ensure-secrets.sh "$(CLUSTER)"

diff: _component ## Show what deploy would change for COMPONENT (helm diff), changes nothing
	@helm diff version >/dev/null 2>&1 || { echo "helm-diff plugin missing: make bootstrap CLUSTER=$(CLUSTER) in $(INFRA_DIR)"; exit 2; }
	scripts/deploy.sh diff "$(CLUSTER)" "$(COMPONENT)"

deploy: _component ## Install or upgrade COMPONENT and wait until it is ready (rolled back if it fails)
	scripts/deploy.sh deploy "$(CLUSTER)" "$(COMPONENT)"

deploy-all: _cluster ## Deploy every component in components.txt order; each must be ready before the next
	for c in $(COMPONENTS); do scripts/deploy.sh deploy "$(CLUSTER)" "$$c"; done

status: _cluster ## Helm releases and pods of every component
	helm list --all-namespaces
	@echo
	kubectl get pods --all-namespaces -o wide -l 'app.kubernetes.io/instance in ($(shell echo $(COMPONENTS) | tr ' ' ,))'

# ---- Guards -----------------------------------------------------------------------------------------------
_cluster:
	@[ -n "$(CLUSTER)" ] || { echo "CLUSTER is required, e.g.: make $(firstword $(MAKECMDGOALS)) CLUSTER=single-cluster  (one of: $$(ls -m clusters))"; exit 2; }
	@[ -d "clusters/$(CLUSTER)" ] || { echo "No clusters/$(CLUSTER)/: the name must be an infra inventory name (one of: $$(ls -m clusters))"; exit 2; }
	@[ -x "$(TOOLS)/helm" ] && [ -x "$(TOOLS)/kubectl" ] \
	  || { echo "helm or kubectl missing in $(TOOLS): run make bootstrap CLUSTER=$(CLUSTER) in $(INFRA_DIR) (or set INFRA_DIR=)"; exit 2; }
	@[ -f "$(KUBECONFIG)" ] || { echo "No kubeconfig $(KUBECONFIG): run make kubeconfig CLUSTER=$(CLUSTER) in $(INFRA_DIR)"; exit 2; }

_component: _cluster
	@[ -n "$(COMPONENT)" ] || { echo "COMPONENT is required, one of: $(COMPONENTS)"; exit 2; }
