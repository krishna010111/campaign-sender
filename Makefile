# Everything runs from your laptop with the lab's AWS credentials exported in this shell.
#
#   scripts/toolbox.sh    a shell with every tool below (only Docker needed on your Mac)
#   make check            who am I, are the tools installed
#   make up               ECR -> (EKS in background | build+push images) -> deploy STAGE=1
#   make deploy STAGE=n   move to scaling stage n (1..5), see docs/scaling-stages.md
#   make forward          port-forward api :8080 and provider :8081 to localhost
#   make watch            live view of nodes, worker pods, scalers, queue depth
#   make node-scaler      stages 4-5: adds/removes worker nodes (stand-in for Cluster Autoscaler)
#   make reset-data       wipe Redis + provider counters between experiments
#   make down             destroy everything (optional: the lab is wiped anyway)
#   make reset            forget local Terraform state (run at the start of every NEW lab)
#   make queue            SNS + SQS fan-out (IRSA=true for per-pod roles); then make deploy QUEUE=sqs
#
# End-to-end lab (after make up STAGE=6):
#   make auth             Cognito pool, hosted-UI domain, app clients, tenant groups
#   make user login       Cognito user (LOGIN_USER=bob TENANT=globex) and a CLI login with TOTP MFA
#   make edge             subnet tags, private zone, Kong + NLB, JWT consumer, Ingress, DNS record
#   make smoke            end-to-end checks; make ui serves the browser login page on :8080

SHELL       := /bin/bash
REGION      ?= us-east-1
CLUSTER     ?= campaign
STAGE       ?= 1
TF          ?= terraform
# Where batches wait: redis (default) or sqs (SNS fan-out to SQS: make queue, then deploy QUEUE=sqs).
QUEUE       ?= redis
# QUEUE=sqs only: true = per-pod IAM roles via IRSA (make queue IRSA=true), false = lab keys Secret.
IRSA        ?= false
# Image tag = git SHA. Uncommitted changes get a unique "-dirty-<time>" suffix: re-pushing the
# same tag would leave nodes running the image they already cached under that tag.
TAG         ?= $(shell git rev-parse --short HEAD)$(shell git diff --quiet HEAD 2>/dev/null || date +-dirty-%m%d%H%M%S)
# deploy uses the tag of the last `make images`, so both steps always agree.
DEPLOY_TAG   = $(shell cat .logs/image-tag 2>/dev/null || echo $(TAG))
SERVICES    := campaign-api campaign-worker fake-sms-provider
# 127.0.0.1 normally; the toolbox sets 0.0.0.0 so the forwarded ports reach your Mac.
PF_ADDRESS  ?= 127.0.0.1
# Read lazily (=, not :=) so it works right after `make ecr` in the same run.
REGISTRY     = $(shell $(TF) -chdir=infra/00-ecr output -json 2>/dev/null | jq -r '.registry.value // empty' 2>/dev/null)
WORKERS_ASG  = $(shell $(TF) -chdir=infra/10-eks output -json 2>/dev/null | jq -r '.workers_asg_name.value // empty' 2>/dev/null)
REDIS_HOST   = $(shell $(TF) -chdir=infra/10-eks output -json 2>/dev/null | jq -r '.redis_host.value // empty' 2>/dev/null)

export AWS_REGION := $(REGION)
export ANSIBLE_CONFIG := $(CURDIR)/ansible/ansible.cfg

.PHONY: check ecr images eks up deploy forward unforward watch node-scaler reset-data down reset auth user login edge ui smoke

check:
	@aws sts get-caller-identity --query '[Account,Arn]' --output text 2>/dev/null \
	  || echo "AWS     credentials not accepted: is a lab running, and are its keys in lab.env (no quotes)? Then restart the toolbox."
	@for t in $(TF) aws kubectl helm ansible-playbook mvn jq java; do \
	  command -v $$t >/dev/null && echo "ok      $$t" || echo "MISSING $$t"; done
	@python3 -c 'import kubernetes' 2>/dev/null && echo "ok      python kubernetes" || echo "MISSING python kubernetes (pip install kubernetes)"

ecr:
	$(TF) -chdir=infra/00-ecr init -input=false -upgrade >/dev/null
	$(TF) -chdir=infra/00-ecr apply -input=false -auto-approve

# Jib builds and pushes all three images from Maven: no Docker daemon needed, always linux/amd64
# (the nodes are x86), and only changed layers are uploaded. The ECR password is a 12-hour token.
images:
	@test -n "$(REGISTRY)" || { echo "no registry: run make ecr first"; exit 1; }
	mvn -B -q package -DskipTests jib:build \
	  -Dimage.registry=$(REGISTRY) -Dimage.tag=$(TAG) \
	  -Djib.to.auth.username=AWS -Djib.to.auth.password="$$(aws ecr get-login-password)"
	@mkdir -p .logs && echo "$(TAG)" > .logs/image-tag
	@for s in $(SERVICES); do echo "pushed $(REGISTRY)/$$s:$(TAG)"; done

# create_eks_roles: see infra/10-eks/iam.tf. Decided here, not in Terraform, so it stays stable
# across applies (once Terraform created the roles, it keeps owning them).
eks:
	$(TF) -chdir=infra/10-eks init -input=false -upgrade >/dev/null
	@if $(TF) -chdir=infra/10-eks state list 2>/dev/null | grep -q '^aws_iam_role.cluster'; then roles=true; \
	elif aws iam get-role --role-name eksClusterRole >/dev/null 2>&1; then roles=false; \
	else roles=true; fi; \
	echo ">> create_eks_roles=$$roles"; \
	$(TF) -chdir=infra/10-eks apply -input=false -auto-approve -var cluster_name=$(CLUSTER) -var region=$(REGION) -var create_eks_roles=$$roles

up:
	STAGE=$(STAGE) scripts/up.sh

deploy:
	@test -n "$(REGISTRY)" || { echo "no registry: run make ecr first"; exit 1; }
	ansible-galaxy collection install -r ansible/requirements.yml >/dev/null
	ansible-playbook ansible/deploy.yml -e stage=$(STAGE) -e registry=$(REGISTRY) \
	  -e image_tag=$(DEPLOY_TAG) -e cluster_name=$(CLUSTER) -e region=$(REGION) -e redis_host=$(REDIS_HOST) -e workers_asg=$(WORKERS_ASG) \
	  -e queue_mode=$(QUEUE) -e tf=$(TF)

# SNS topic + SQS work/dead-letter/audit queues (infra/40-queue). IRSA=true adds per-pod roles.
queue:
	$(TF) -chdir=infra/40-queue init -input=false -upgrade >/dev/null
	@# IRSA=true: reuse the cluster's OIDC provider if another layer (infra/20-lab30) already made it;
	@# creating a second one fails with EntityAlreadyExists. Keep it if this layer created it.
	@oidc=true; \
	if [ "$(IRSA)" = true ] && ! $(TF) -chdir=infra/40-queue state list 2>/dev/null | grep -q '^aws_iam_openid_connect_provider.cluster'; then \
	  id=$$(aws eks describe-cluster --name $(CLUSTER) --region $(REGION) --query cluster.identity.oidc.issuer --output text | sed 's#.*/##'); \
	  [ -n "$$id" ] && aws iam list-open-id-connect-providers --output text | grep -q "/id/$$id" && { oidc=false; echo "OIDC provider exists: reusing it"; }; \
	fi; \
	$(TF) -chdir=infra/40-queue apply -input=false -auto-approve -var irsa=$(IRSA) -var create_oidc_provider=$$oidc -var cluster_name=$(CLUSTER) -var region=$(REGION)

forward: unforward
	@mkdir -p .logs
	@kubectl -n campaign port-forward --address $(PF_ADDRESS) svc/api 8080:8080 >.logs/pf-api.log 2>&1 & echo $$! > .logs/pf.pids
	@kubectl -n campaign port-forward --address $(PF_ADDRESS) svc/provider 8081:8081 >.logs/pf-provider.log 2>&1 & echo $$! >> .logs/pf.pids
	@for i in 1 2 3 4 5 6 7 8 9 10; do curl -sf localhost:8080/queue >/dev/null && curl -sf localhost:8081/stats >/dev/null && break; sleep 1; done; \
	  curl -sf localhost:8080/queue && echo "  <- api ok" && curl -sf localhost:8081/stats >/dev/null && echo "provider ok" \
	  || { echo "port-forward not ready: see .logs/pf-api.log .logs/pf-provider.log"; exit 1; }

unforward:
	@[ -f .logs/pf.pids ] && xargs kill <.logs/pf.pids 2>/dev/null; rm -f .logs/pf.pids; true

watch:
	scripts/watch-cluster.sh

# Stages 4-5: our stand-in for Cluster Autoscaler (see the script's header). Own terminal.
node-scaler:
	TF=$(TF) scripts/node-scaler.sh

reset-data:
	scripts/rcli.sh FLUSHALL
	curl -sf -X POST localhost:8081/stats/reset >/dev/null && echo "provider stats reset (needs make forward)"

down: unforward
	-$(TF) -chdir=infra/40-queue destroy -input=false -auto-approve -var cluster_name=$(CLUSTER) -var region=$(REGION) 2>/dev/null
	@roles=$$($(TF) -chdir=infra/10-eks state list 2>/dev/null | grep -q '^aws_iam_role.cluster' && echo true || echo false); \
	$(TF) -chdir=infra/10-eks destroy -input=false -auto-approve -var cluster_name=$(CLUSTER) -var region=$(REGION) -var create_eks_roles=$$roles
	$(TF) -chdir=infra/00-ecr destroy -input=false -auto-approve

# ---- End-to-end lab (Day 30): Cognito, Kong ingress + NLB, Route 53 -------------------------
auth:
	$(TF) -chdir=infra/30-auth init -input=false -upgrade >/dev/null
	$(TF) -chdir=infra/30-auth apply -input=false -auto-approve

user:
	TF=$(TF) labs/e2e/cognito-user.sh $(or $(LOGIN_USER),bob) $(or $(TENANT),globex)

login:
	TF=$(TF) labs/e2e/cognito-login.sh $(or $(LOGIN_USER),bob)

edge:
	TF=$(TF) labs/e2e/edge.sh $(or $(LOGIN_USER),bob)

ui:
	TF=$(TF) labs/e2e/ui.sh

smoke:
	TF=$(TF) labs/e2e/smoke.sh $(or $(LOGIN_USER),bob)

# A new lab is a new, empty AWS account: the old state describes resources that no longer exist.
reset:
	rm -rf infra/*/terraform.tfstate* infra/*/.terraform .logs
