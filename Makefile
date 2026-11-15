# Everything runs from your laptop with the lab's AWS credentials exported in this shell.
#
#   make check            who am I, are the tools installed
#   make up               ECR -> (EKS in background | build+push images) -> deploy STAGE=1
#   make deploy STAGE=n   move to scaling stage n (1..5), see docs/scaling-stages.md
#   make forward          port-forward api :8080 and provider :8081 to localhost
#   make watch            live view of nodes, worker pods, scalers, queue depth
#   make reset-data       wipe Redis + provider counters between experiments
#   make down             destroy everything (optional: the lab is wiped anyway)
#   make reset            forget local Terraform state (run at the start of every NEW lab)

SHELL       := /bin/bash
REGION      ?= us-east-1
CLUSTER     ?= campaign
STAGE       ?= 1
TF          ?= terraform
TAG         ?= $(shell git rev-parse --short HEAD)
SERVICES    := campaign-api campaign-worker fake-sms-provider
# Read lazily (=, not :=) so it works right after `make ecr` in the same run.
REGISTRY     = $(shell $(TF) -chdir=infra/00-ecr output -json 2>/dev/null | jq -r '.registry.value // empty' 2>/dev/null)

export AWS_REGION := $(REGION)
export ANSIBLE_CONFIG := $(CURDIR)/ansible/ansible.cfg

.PHONY: check ecr images eks up deploy forward unforward watch reset-data down reset

check:
	@aws sts get-caller-identity --query '[Account,Arn]' --output text
	@for t in $(TF) aws kubectl helm ansible-playbook docker mvn jq java; do \
	  command -v $$t >/dev/null && echo "ok      $$t" || echo "MISSING $$t"; done
	@python3 -c 'import kubernetes' 2>/dev/null && echo "ok      python kubernetes" || echo "MISSING python kubernetes (pip install kubernetes)"

ecr:
	$(TF) -chdir=infra/00-ecr init -input=false -upgrade >/dev/null
	$(TF) -chdir=infra/00-ecr apply -input=false -auto-approve

# --platform linux/amd64: the nodes are x86 (t3). An image built on an Apple Silicon Mac is arm64
# by default and fails on the node with "exec format error".
images:
	@test -n "$(REGISTRY)" || { echo "no registry: run make ecr first"; exit 1; }
	mvn -B -q package -DskipTests
	aws ecr get-login-password | docker login --username AWS --password-stdin $(REGISTRY)
	@for s in $(SERVICES); do \
	  echo ">> $(REGISTRY)/$$s:$(TAG)"; \
	  docker buildx build --platform linux/amd64 -t $(REGISTRY)/$$s:$(TAG) --push $$s || exit 1; \
	done

eks:
	$(TF) -chdir=infra/10-eks init -input=false -upgrade >/dev/null
	$(TF) -chdir=infra/10-eks apply -input=false -auto-approve -var cluster_name=$(CLUSTER) -var region=$(REGION)

up:
	STAGE=$(STAGE) scripts/up.sh

deploy:
	@test -n "$(REGISTRY)" || { echo "no registry: run make ecr first"; exit 1; }
	ansible-galaxy collection install -r ansible/requirements.yml >/dev/null
	ansible-playbook ansible/deploy.yml -e stage=$(STAGE) -e registry=$(REGISTRY) \
	  -e image_tag=$(TAG) -e cluster_name=$(CLUSTER) -e region=$(REGION)

forward: unforward
	@mkdir -p .logs
	@kubectl -n campaign port-forward svc/api 8080:8080 >.logs/pf-api.log 2>&1 & echo $$! > .logs/pf.pids
	@kubectl -n campaign port-forward svc/provider 8081:8081 >.logs/pf-provider.log 2>&1 & echo $$! >> .logs/pf.pids
	@sleep 2; curl -sf localhost:8080/queue && echo "  <- api ok"; curl -sf localhost:8081/stats >/dev/null && echo "provider ok"

unforward:
	@[ -f .logs/pf.pids ] && xargs kill <.logs/pf.pids 2>/dev/null; rm -f .logs/pf.pids; true

watch:
	scripts/watch-cluster.sh

reset-data:
	kubectl -n campaign exec deploy/redis -- redis-cli FLUSHALL
	curl -sf -X POST localhost:8081/stats/reset >/dev/null && echo "provider stats reset (needs make forward)"

down: unforward
	-helm uninstall cluster-autoscaler -n cluster-autoscaler
	$(TF) -chdir=infra/10-eks destroy -input=false -auto-approve -var cluster_name=$(CLUSTER) -var region=$(REGION)
	$(TF) -chdir=infra/00-ecr destroy -input=false -auto-approve

# A new lab is a new, empty AWS account: the old state describes resources that no longer exist.
reset:
	rm -rf infra/*/terraform.tfstate* infra/*/.terraform .logs
