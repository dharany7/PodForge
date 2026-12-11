SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

QUAY_USER ?= dharany7
IMAGE_TAG ?= latest
BUILDER ?= podman
COMPOSE ?= podman compose
PYTHON ?= $(shell command -v python3 >/dev/null 2>&1 && echo python3 || echo python)

ifeq ($(notdir $(BUILDER)),buildah)
BUILD_CMD := $(BUILDER) bud
else ifeq ($(findstring bud,$(BUILDER)),bud)
BUILD_CMD := $(BUILDER)
else
BUILD_CMD := $(BUILDER) build
endif

API_LOCAL_IMAGE := localhost/podforge-api:$(IMAGE_TAG)
NGINX_LOCAL_IMAGE := localhost/podforge-nginx:$(IMAGE_TAG)
API_QUAY_IMAGE := quay.io/$(QUAY_USER)/podforge-api:$(IMAGE_TAG)
NGINX_QUAY_IMAGE := quay.io/$(QUAY_USER)/podforge-nginx:$(IMAGE_TAG)

QUADLET_DIR := $(HOME)/.config/containers/systemd
MONITORING_DIR := $(HOME)/.config/podforge/monitoring
QUADLET_SERVICES := postgres.service redis.service api.service nginx.service prometheus.service grafana.service
QUADLET_SERVICES_REV := grafana.service prometheus.service nginx.service api.service redis.service postgres.service
SECRETS := postgres_password redis_password grafana_admin_password

.PHONY: help build push secrets up down logs install-quadlet quadlet-up quadlet-down quadlet-logs quadlet-status test lint verify

help: ## Show available PodForge targets
	@echo "PodForge Makefile targets:"
	@grep -E '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  %-18s %s\n", $$1, $$2}'

build: ## Build local UBI 9 images (podman build or buildah bud)
	$(BUILD_CMD) -t $(API_LOCAL_IMAGE) -f api/Containerfile api
	$(BUILD_CMD) -t $(NGINX_LOCAL_IMAGE) -f nginx/Containerfile nginx

push: ## Push local images to quay.io/$(QUAY_USER) using skopeo
	skopeo copy containers-storage:$(API_LOCAL_IMAGE) docker://$(API_QUAY_IMAGE)
	skopeo copy containers-storage:$(NGINX_LOCAL_IMAGE) docker://$(NGINX_QUAY_IMAGE)

secrets: ## Generate random secrets in .secrets/ and create Podman secrets
	@mkdir -p .secrets
	@chmod 700 .secrets
	@for name in $(SECRETS); do \
		if [ ! -s ".secrets/$$name" ]; then \
			openssl rand -base64 24 | tr -d '\r\n' > ".secrets/$$name"; \
			chmod 0444 ".secrets/$$name"; \
			echo "Generated .secrets/$$name"; \
		else \
			chmod 0444 ".secrets/$$name"; \
			echo "Keeping existing .secrets/$$name"; \
		fi; \
		if command -v podman >/dev/null 2>&1; then \
			if podman secret inspect "$$name" >/dev/null 2>&1; then \
				echo "Keeping existing podman secret $$name"; \
			else \
				podman secret create "$$name" ".secrets/$$name" >/dev/null; \
				echo "Created podman secret $$name"; \
			fi; \
		else \
			echo "Warning: podman not found; skipped podman secret $$name"; \
		fi; \
	done

up: ## Start the 6-service Compose dev stack
	@for name in $(SECRETS); do \
		if [ ! -s ".secrets/$$name" ]; then \
			echo "Missing .secrets/$$name — run 'make secrets' first." >&2; \
			exit 1; \
		fi; \
	done
	$(COMPOSE) -f compose.yaml up -d

down: ## Stop and remove the Compose dev stack
	$(COMPOSE) -f compose.yaml down

logs: ## Follow Compose stack logs
	$(COMPOSE) -f compose.yaml logs -f

install-quadlet: ## Install Quadlet units and monitoring configs for rootless RHEL 9
	@mkdir -p "$(QUADLET_DIR)" "$(MONITORING_DIR)"
	@for f in quadlet/*.network quadlet/*.volume quadlet/*.container; do \
		base="$$(basename "$$f")"; \
		sed -E 's|quay\.io/dharany7/|quay.io/$(QUAY_USER)/|g; s|(podforge-(api|nginx):)[[:alnum:]._-]*|\1$(IMAGE_TAG)|g' \
		    "$$f" > "$(QUADLET_DIR)/$$base"; \
	done
	@cp -r monitoring/. "$(MONITORING_DIR)/"
	@chmod -R a+rX "$(MONITORING_DIR)"
	systemctl --user daemon-reload
	loginctl enable-linger "$$USER"
	@echo "Installed Quadlet units to $(QUADLET_DIR) and monitoring configs to $(MONITORING_DIR)"

quadlet-up: ## Start PodForge Quadlet user services
	systemctl --user start $(QUADLET_SERVICES)

quadlet-down: ## Stop PodForge Quadlet user services
	systemctl --user stop $(QUADLET_SERVICES_REV)

quadlet-logs: ## Follow journald logs for all PodForge Quadlet services
	journalctl --user $(foreach svc,$(QUADLET_SERVICES),-u $(svc)) -f

quadlet-status: ## Show status of PodForge Quadlet services
	systemctl --user status $(QUADLET_SERVICES) --no-pager || true

test: ## Run Python syntax checks and API unit tests
	$(PYTHON) -m py_compile api/app/*.py api/tests/*.py
	@if $(PYTHON) -m pytest --version >/dev/null 2>&1; then \
		PYTHONPATH=api $(PYTHON) -m pytest -v api/tests; \
	else \
		PYTHONPATH=api $(PYTHON) -m unittest discover -s api/tests -v; \
	fi

lint: ## Run static validation checks on Python, JSON, shell scripts, and Quadlet units
	$(PYTHON) -m py_compile api/app/*.py api/tests/*.py
	$(PYTHON) -m json.tool monitoring/grafana-provisioning/dashboards/podforge-dashboard.json >/dev/null
	bash -n scripts/verify-stack.sh
	@if $(PYTHON) -c "import yaml" >/dev/null 2>&1; then \
		$(PYTHON) -c "import yaml, glob; [yaml.safe_load(open(f, encoding='utf-8')) for f in ['compose.yaml', 'monitoring/prometheus.yml'] + glob.glob('monitoring/grafana-provisioning/**/*.yml', recursive=True)]"; \
	fi
	@if [ -x /usr/lib/systemd/user-generators/podman-user-generator ]; then \
		QUADLET_UNIT_DIRS="$(CURDIR)/quadlet" /usr/lib/systemd/user-generators/podman-user-generator --dryrun >/dev/null; \
	fi
	@echo "Lint checks passed."

verify: ## Run non-destructive RHEL 9 stack verification script
	bash scripts/verify-stack.sh
