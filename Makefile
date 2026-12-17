SHELL := /bin/bash
.ONESHELL:

TF_DIR := providers/hetzner
ANSIBLE_DIR := ansible
INVENTORY ?= $(ANSIBLE_DIR)/inventory.yml

.PHONY: help tofu-init tofu-plan tofu-apply tofu-output ansible-deps ansible-ping ansible-site ansible-add ansible-remove ansible-upgrade-k3s kubeconfig check-clean

help: ## Show available commands
	@grep -E '^[a-zA-Z0-9_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-22s\033[0m %s\n", $$1, $$2}'

tofu-init: ## Initialize OpenTofu for Hetzner provider (uses backend.hcl if present)
	cd $(TF_DIR) && \
	if [ -f backend.hcl ]; then \
		tofu init -backend-config=backend.hcl; \
	else \
		tofu init; \
	fi

tofu-plan: ## Plan Hetzner infrastructure changes
	cd $(TF_DIR) && tofu plan -var-file=terraform.tfvars

tofu-apply: ## Apply Hetzner infrastructure changes and regenerate ansible/inventory.yml
	cd $(TF_DIR) && tofu apply -var-file=terraform.tfvars

tofu-output: ## Show OpenTofu outputs (node IPs, network)
	cd $(TF_DIR) && tofu output

ansible-deps: ## Install required Ansible Galaxy collections
	cd $(ANSIBLE_DIR) && ansible-galaxy collection install -r requirements.yml

ansible-ping: ## Verify SSH connectivity to all nodes in inventory
	cd $(ANSIBLE_DIR) && ansible -i $(notdir $(INVENTORY)) all -m ping

ansible-site: ## Provision/converge all nodes (OS tuning, firewall, HA k3s, Argo CD)
	cd $(ANSIBLE_DIR) && ansible-playbook -i $(notdir $(INVENTORY)) site.yml

ansible-add: ## Provision a newly added node: make ansible-add NODE=wk-5
	@test -n "$(NODE)" || (echo "Usage: make ansible-add NODE=<node-name>" && exit 1)
	cd $(ANSIBLE_DIR) && ansible-playbook -i $(notdir $(INVENTORY)) site.yml --limit "$(NODE),control_plane[0]"

ansible-remove: ## Safely drain and remove a node before deleting its VM: make ansible-remove NODE=wk-4
	@test -n "$(NODE)" || (echo "Usage: make ansible-remove NODE=<node-name>" && exit 1)
	cd $(ANSIBLE_DIR) && ansible-playbook -i $(notdir $(INVENTORY)) remove-node.yml -e "target_node=$(NODE)"

ansible-upgrade-k3s: ## Rolling zero-downtime k3s upgrade (1 node at a time)
	cd $(ANSIBLE_DIR) && ansible-playbook -i $(notdir $(INVENTORY)) upgrade-k3s.yml

kubeconfig: ## Fetch k3s kubeconfig into ./kubeconfig (API_HOST defaults to 127.0.0.1 for SSH tunnel, or pass API_HOST=<tailscale-ip>)
	@CP_IP=$$(cd $(ANSIBLE_DIR) && ansible-inventory -i $(notdir $(INVENTORY)) --list | python3 -c 'import sys,json; d=json.load(sys.stdin); h=d["control_plane"]["hosts"][0]; print(d["_meta"]["hostvars"][h]["ansible_host"])'); \
	TARGET_HOST="$${API_HOST:-127.0.0.1}"; \
	ssh root@$$CP_IP 'cat /etc/rancher/k3s/k3s.yaml' | sed "s/127.0.0.1/$$TARGET_HOST/g" > kubeconfig && \
	chmod 600 kubeconfig && \
	if [ "$$TARGET_HOST" = "127.0.0.1" ]; then \
		echo "Saved ./kubeconfig (server=https://127.0.0.1:6443). Port 6443 is firewalled on public IPs — open an SSH tunnel first:"; \
		echo "  ssh -N -L 6443:127.0.0.1:6443 root@$$CP_IP"; \
		echo "Or re-run with your Tailscale IP: make kubeconfig API_HOST=<cp-1-tailscale-ip>"; \
	else \
		echo "Saved ./kubeconfig (server=https://$$TARGET_HOST:6443)."; \
	fi

check-clean: ## Guard against accidentally committing unignored secrets/state
	@if git status --short | grep -E '(\.env$$|\.tfstate|(^|/)inventory\.yml$$|(^|/)all\.yml$$|(^|/)terraform\.tfvars$$|(^|/)backend\.hcl$$|(^|/)kubeconfig$$|\.age$$)'; then \
		echo "ERROR: Sensitive file tracked or staged!"; \
		exit 1; \
	else \
		echo "OK: No sensitive files detected in git status."; \
	fi
