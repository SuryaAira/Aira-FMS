# Aira-FMS local setup. Targets that change the machine are explicit; 'preflight' is read-only.
COMPOSE = docker-compose -f deploy/local/compose.lite.yaml --env-file deploy/local/.env

.PHONY: help preflight colima-up colima-down cluster-up cluster-down \
        lite-env lite-up lite-bootstrap lite-smoke lite-logs lite-down lite-reset

help:
	@echo "Preflight and runtime"
	@echo "  make preflight       check disk, RAM and tools (read-only)"
	@echo "  make colima-up       start the Colima container runtime"
	@echo "  make colima-down     stop Colima"
	@echo "Lite local stack (PostgreSQL + OpenBao dev + SeaweedFS)"
	@echo "  make lite-env        generate local secrets and the S3 identity (git-ignored)"
	@echo "  make lite-up         start the stack"
	@echo "  make lite-bootstrap  enable OpenBao transit, create the key and buckets"
	@echo "  make lite-smoke      run the end-to-end smoke test"
	@echo "  make lite-logs       follow logs"
	@echo "  make lite-down       stop the stack (keeps data)"
	@echo "  make lite-reset      stop and DELETE all lite data volumes and local secrets"
	@echo "Kubernetes (later)"
	@echo "  make cluster-up      create the local k3d cluster (needs k3d, kubectl)"
	@echo "  make cluster-down    delete the local k3d cluster"

preflight:
	@./scripts/preflight.sh

colima-up:
	colima start

colima-down:
	colima stop

lite-env:
	@./scripts/lite-env.sh

lite-up: lite-env
	$(COMPOSE) up -d

lite-bootstrap:
	@./scripts/lite-bootstrap.sh

lite-smoke:
	@./scripts/lite-smoke.sh

lite-logs:
	$(COMPOSE) logs -f --tail=100

lite-down:
	$(COMPOSE) down

lite-reset:
	-$(COMPOSE) down -v
	rm -rf deploy/local/.env deploy/local/generated

cluster-up:
	k3d cluster create --config deploy/local/k3d-config.yaml

cluster-down:
	k3d cluster delete aira-fms
