# kubespray-k8s-ha-cluster-automation/k8s-cluster: the only entrypoint. `make help` lists the targets.
# Every cluster target takes CLUSTER=<directory in inventories/>. The inventory alone decides the topology:
# 1 control-plane node = single master, no load balancer; 3+ = HA behind HAProxy + keepalived.

SHELL := /bin/bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help
.NOTPARALLEL:
MAKEFLAGS += --no-print-directory

# ---- Parameters ---------------------------------------------------------------------------------------
CLUSTER  ?=
NODE     ?=
FROM     ?=
LIMIT    ?=
# extra ansible-playbook arguments, e.g. EXTRA="--check --diff" or EXTRA="-e foo=bar"
EXTRA    ?=

# ---- Derived paths and versions (versions come from the cluster's inventory only) ---------------------------
ROOT          := $(CURDIR)
CACHE         := $(ROOT)/.cache
LOG_DIR       := $(ROOT)/logs
INV_DIR       := $(ROOT)/inventories/$(CLUSTER)
INVENTORY     := $(INV_DIR)/hosts.yml
VERSIONS_FILE := $(INV_DIR)/group_vars/all/versions.yml
yaml_scalar    = $(shell sed -n -E 's/^$(1):[[:space:]]*"?([^"#[:space:]]+)"?.*/\1/p' $(VERSIONS_FILE) 2>/dev/null)
KUBESPRAY_VERSION := $(call yaml_scalar,kubespray_version)
KUBE_VERSION      := $(call yaml_scalar,kube_version)
HELM_VERSION      := $(call yaml_scalar,helm_client_version)
HELM_DIFF_VERSION := $(call yaml_scalar,helm_diff_version)
KUBESPRAY_DIR := $(CACHE)/kubespray-$(KUBESPRAY_VERSION)
VENV          := $(CACHE)/venv-$(KUBESPRAY_VERSION)
DEV_VENV      := $(CACHE)/venv-dev
TS            ?= $(shell date +%Y%m%d-%H%M%S)

export PATH           := $(VENV)/bin:$(CACHE)/bin:$(PATH)
export ANSIBLE_CONFIG := $(ROOT)/ansible.cfg

# $(call playbook,<file in playbooks/>,<args>)   playbooks in playbooks/; log in logs/<target>-<cluster>-<time>.log
playbook  = ANSIBLE_LOG_PATH=$(LOG_DIR)/$@-$(CLUSTER)-$(TS).log \
            ansible-playbook -i $(INVENTORY) $(ROOT)/playbooks/$(1) $(if $(LIMIT),--limit=$(LIMIT)) $(2) $(EXTRA)
# $(call kubespray,<Kubespray playbook>,<args>)  run from the pinned checkout with Kubespray's own ansible.cfg.
# Logged through ANSIBLE_LOG_PATH (not tee), so interactive prompts such as upgrade_node_confirm stay visible.
kubespray = cd $(KUBESPRAY_DIR) && ANSIBLE_CONFIG=$(KUBESPRAY_DIR)/ansible.cfg \
            ANSIBLE_LOG_PATH=$(LOG_DIR)/$@-$(CLUSTER)-$(TS).log \
            ansible-playbook -i $(INVENTORY) -b $(1) $(2) $(EXTRA)
# $(call confirm,<message>)   destructive targets: the operator must type the cluster name
confirm   = read -r -p "$(1) Type the cluster name to continue: " answer && [ "$$answer" = "$(CLUSTER)" ] \
            || { echo "Aborted: nothing was changed."; exit 1; }

.PHONY: help bootstrap lint new-cluster ping bootstrap-sudo preflight prepare lb kubespray kubeconfig cluster test \
        backup upgrade add-node remove-node reset _cluster _kubespray _node

help: ## Show this help
	@printf 'Usage: make <target> CLUSTER=<name> [NODE=<host>] [LIMIT=<pattern>] [EXTRA="..."]\nAll cluster values live in inventories/CLUSTER/ (hosts.yml, group_vars/).\n\n'
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "} {printf "  %-15s %s\n", $$1, $$2}'
	@printf '\nClusters (inventories/): %s\n' "$$(ls -m inventories)"

# ---- Ansible VM -------------------------------------------------------------------------------------------
bootstrap: _cluster ## Ansible VM: OS packages, Kubespray checkout + venv, kubectl, Helm + helm-diff (versions from the inventory)
	$(ROOT)/scripts/bootstrap-ansible-vm.sh "$(KUBESPRAY_VERSION)" "$(KUBE_VERSION)" "$(CACHE)" "$(HELM_VERSION)" "$(HELM_DIFF_VERSION)"

lint: export PATH := $(DEV_VENV)/bin:$(PATH)
lint: ## yamllint, ansible-lint (production profile), shellcheck, syntax-check of every playbook
	[ -x "$(DEV_VENV)/bin/ansible-lint" ] || { python3 -m venv "$(DEV_VENV)" && "$(DEV_VENV)/bin/pip" install -q -U pip \
	  && "$(DEV_VENV)/bin/pip" install -q -r requirements-dev.txt; }
	yamllint --strict .
	ansible-lint
	shellcheck scripts/*.sh tests/restart/*.sh
	for p in playbooks/*.yml; do ansible-playbook --syntax-check -i inventories/ha-cluster/hosts.yml "$$p" >/dev/null && echo "syntax ok: $$p"; done

new-cluster: ## Create another inventory: inventories/CLUSTER copied from FROM=single-cluster|ha-cluster
	@[ -n "$(CLUSTER)" ] && [ -n "$(FROM)" ] || { echo "usage: make new-cluster CLUSTER=ha-cluster-dc2 FROM=ha-cluster"; exit 2; }
	@[ -d "inventories/$(FROM)" ] || { echo "no template inventories/$(FROM)"; exit 2; }
	@[ ! -e "$(INV_DIR)" ] || { echo "$(INV_DIR) already exists"; exit 2; }
	@cp -r "inventories/$(FROM)" "$(INV_DIR)"
	@echo "Created $(INV_DIR). Edit hosts.yml and group_vars/, then: make bootstrap preflight CLUSTER=$(CLUSTER)"

# ---- Build ------------------------------------------------------------------------------------------------
ping: _kubespray ## Check SSH + sudo to every node
	ansible all -i $(INVENTORY) -b -m ansible.builtin.ping

bootstrap-sudo: _kubespray ## First contact: SSH key + passwordless sudo for ansible_user; asks for the SSH and sudo passwords
	$(call playbook,bootstrap-sudo.yml,--ask-pass --ask-become-pass)

preflight: _kubespray ## Read-only checks of inventory and nodes; fails with what to fix
	$(call playbook,preflight.yml,$(PREFLIGHT_ARGS))

prepare: _kubespray ## OS baseline Kubespray does not manage (firewalld policy, journald)
	$(call playbook,prepare.yml,)

lb: _kubespray ## HAProxy + keepalived + API name (HA inventories only; no-op for single master)
	$(call playbook,loadbalancer.yml,)

kubespray: _kubespray ## Kubespray cluster.yml (install or converge the cluster)
	$(call kubespray,cluster.yml,)

kubeconfig: _kubespray ## Admin kubeconfig to kubeconfig_dest (ansible-vm.yml); record versions on the nodes
	$(call playbook,post-install.yml,)

cluster: _kubespray ## Full build: preflight -> prepare -> lb -> kubespray -> kubeconfig
	$(MAKE) preflight prepare lb kubespray kubeconfig CLUSTER=$(CLUSTER) TS=$(TS)

test: _kubespray ## Acceptance tests (PASS/FAIL/WARN/SKIP); report in logs/
	TEST_LOG_DIR=$(LOG_DIR) $(ROOT)/scripts/cluster-test.sh "$(INV_DIR)"

# ---- Day 2 ------------------------------------------------------------------------------------------------
backup: _kubespray ## etcd snapshot to etcd_backup_local_dir (ansible-vm.yml), mode 0600, old ones pruned
	$(call playbook,etcd-backup.yml,)

upgrade: _kubespray ## Raise versions.yml first: gate -> test -> backup -> rolling upgrade -> kubeconfig -> test
	$(MAKE) preflight CLUSTER=$(CLUSTER) TS=$(TS) PREFLIGHT_ARGS="-e preflight_upgrade=true"
	$(MAKE) test backup CLUSTER=$(CLUSTER) TS=$(TS)
	$(call kubespray,upgrade-cluster.yml,)
	$(MAKE) kubeconfig test CLUSTER=$(CLUSTER) TS=$(TS)

add-node: _kubespray _node ## Add worker NODE (add it to hosts.yml kube_node first)
	ansible -i $(INVENTORY) 'kube_node:!kube_control_plane' --list-hosts | grep -qw -- "$(NODE)" \
	  || { echo "$(NODE) must be in kube_node and not a control-plane node (control-plane changes: Kubespray docs)"; exit 2; }
	$(MAKE) preflight prepare CLUSTER=$(CLUSTER) TS=$(TS) LIMIT=$(NODE)
	$(call kubespray,playbooks/facts.yml,)
	$(call kubespray,scale.yml,--limit=$(NODE))

remove-node: _kubespray _node ## Drain, remove and wipe NODE (still in hosts.yml); asks for the cluster name
	$(call confirm,This drains $(NODE) and wipes Kubernetes from it.)
	$(call kubespray,remove-node.yml,-e node=$(NODE) -e skip_confirmation=true)
	@echo "Done. Now delete $(NODE) from $(INVENTORY)."

reset: _kubespray ## DESTROY the cluster on all nodes (Kubespray reset.yml); asks for the cluster name
	$(call confirm,This DESTROYS cluster $(CLUSTER) and all its data.)
	$(call kubespray,reset.yml,-e reset_confirmation=yes)

# ---- Guards -----------------------------------------------------------------------------------------------
_cluster:
	@[ -n "$(CLUSTER)" ] || { echo "CLUSTER is required, e.g.: make $(firstword $(MAKECMDGOALS)) CLUSTER=ha-cluster  (one of: $$(ls -m inventories))"; exit 2; }
	@[ -f "$(INVENTORY)" ] || { echo "No inventory $(INVENTORY)"; exit 2; }
	@[ -n "$(KUBESPRAY_VERSION)" ] && [ -n "$(KUBE_VERSION)" ] \
	  || { echo "kubespray_version and kube_version must be set in $(VERSIONS_FILE)"; exit 2; }

_kubespray: _cluster
	@[ -x "$(VENV)/bin/ansible-playbook" ] && [ -d "$(KUBESPRAY_DIR)" ] \
	  || { echo "Kubespray $(KUBESPRAY_VERSION) is not set up: make bootstrap CLUSTER=$(CLUSTER)"; exit 2; }
	@[ "$$(git -C $(KUBESPRAY_DIR) describe --tags --exact-match 2>/dev/null)" = "$(KUBESPRAY_VERSION)" ] \
	  || { echo "$(KUBESPRAY_DIR) is not at $(KUBESPRAY_VERSION): rm -rf it and run make bootstrap"; exit 2; }
	@mkdir -p $(LOG_DIR)

_node:
	@[ -n "$(NODE)" ] || { echo "NODE=<inventory host name> is required"; exit 2; }
