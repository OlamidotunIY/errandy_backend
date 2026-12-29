# ==============================================================================
# Errandy Backend — AWS EC2 + K3s Deployment Makefile
# ==============================================================================

TF_DIR = infrastructure/terraform
AWS_OPS = powershell -NoProfile -ExecutionPolicy Bypass -File infrastructure/scripts/aws-ops.ps1
SECRETS_SYNC = powershell -NoProfile -ExecutionPolicy Bypass -File infrastructure/scripts/sync-secrets.ps1 -Prefix /errandy/errandy_backend -Region eu-north-1
ENV_FILE = $(if $(wildcard .env.production),.env.production,.env)
DEPLOY_BRANCH ?= main
CLOUDFLARE_ENV ?= infrastructure/tls/cloudflare.env
SSH_COMMON_OPTIONS = -o BatchMode=yes -o ConnectTimeout=20 -o ConnectionAttempts=5 -o ServerAliveInterval=15 -o ServerAliveCountMax=2 -o StrictHostKeyChecking=no
SSH_OPTIONS = -n $(SSH_COMMON_OPTIONS)
SCP_OPTIONS = $(SSH_COMMON_OPTIONS)
LOG_TAIL ?= 200

ifeq ($(OS),Windows_NT)
    SSH = C:\Windows\sysnative\OpenSSH\ssh.exe
    SCP = C:\Windows\sysnative\OpenSSH\scp.exe
    SSH_KEY ?= $(if $(wildcard $(USERPROFILE)\.ssh\id_ed25519),$(USERPROFILE)\.ssh\id_ed25519,$(USERPROFILE)\.ssh\id_rsa_aws)
    RM = node -e "try { require('fs').unlinkSync('errandy.tar.gz'); } catch(e){}"
    RUN_MAKE = cmd /c "$(MAKE)"
    VM_IP = $(shell $(AWS_OPS) ip)
else
    SSH = ssh
    SCP = scp
    SSH_KEY ?= $(if $(wildcard ~/.ssh/id_ed25519),~/.ssh/id_ed25519,~/.ssh/id_rsa_aws)
    RM = rm -f
    RUN_MAKE = $(MAKE)
    INSTANCE_ID = $(shell terraform -chdir=$(TF_DIR) output -raw instance_id)
    AWS_REGION = $(shell terraform -chdir=$(TF_DIR) output -raw aws_region)
    VM_IP = $(shell aws ec2 describe-instances --instance-ids $(INSTANCE_ID) --region $(AWS_REGION) --query "Reservations[0].Instances[0].PublicIpAddress" --output text)
endif

.PHONY: start stop deploy-stack build-image sync-source seed-db prune-runtime-images \
        status state ip pods ssh sync-dns configure-cloudflare \
        logs-api logs-worker logs-redis keepalive auto-shutdown-status \
        push-secrets pull-secrets list-secrets destroy-all

start:
ifeq ($(OS),Windows_NT)
	$(AWS_OPS) start
	@powershell -NoProfile -Command "$$ip = ($(AWS_OPS) ip); & '$(SSH)' $(SSH_OPTIONS) -i '$(SSH_KEY)' ubuntu@$$ip 'while ! command -v k3s >/dev/null 2>&1; do echo Waiting for K3s cloud-init...; sleep 5; done; while ! sudo k3s kubectl get node >/dev/null 2>&1; do echo Waiting for Kubernetes node...; sleep 5; done; sudo k3s kubectl get deployment errandy-api >/dev/null 2>&1'; if ($$LASTEXITCODE -eq 0) { Write-Host '=> Existing K3s deployment is running.' } else { exit 42 }" || $(RUN_MAKE) deploy-stack
else
	aws ec2 start-instances --instance-ids $(INSTANCE_ID) --region $(AWS_REGION) >/dev/null
	aws ec2 wait instance-running --instance-ids $(INSTANCE_ID) --region $(AWS_REGION)
endif

deploy-stack:
	$(if $(wildcard $(ENV_FILE)),,$(error Missing $(ENV_FILE). Run 'make pull-secrets' first.))
	$(call require_vm_ip)
	@echo "=> Checking if Docker and K3s are ready on $(VM_IP)..."
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "while ! command -v docker >/dev/null 2>&1; do sleep 5; done; while ! command -v k3s >/dev/null 2>&1; do sleep 5; done; while ! sudo k3s kubectl get node >/dev/null 2>&1; do sleep 5; done"
ifneq ($(wildcard $(CLOUDFLARE_ENV)),)
	$(RUN_MAKE) configure-cloudflare
endif
	@echo "=> Syncing Secrets ($(ENV_FILE)) to EC2..."
	$(eval FIREBASE_JSON := $(firstword $(wildcard infrastructure/Firebase/*.json)))
	$(eval FIREBASE_JSON_NAME := $(notdir $(FIREBASE_JSON)))
	@$(SCP) -O $(SCP_OPTIONS) -i $(SSH_KEY) $(ENV_FILE) ubuntu@$(VM_IP):/tmp/.env
	$(if $(FIREBASE_JSON),@$(SCP) -O $(SCP_OPTIONS) -i $(SSH_KEY) $(FIREBASE_JSON) ubuntu@$(VM_IP):/tmp/$(FIREBASE_JSON_NAME),)
	$(RUN_MAKE) build-image
	@echo "=> Applying Kubernetes Secrets..."
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "export KUBECONFIG=/home/ubuntu/.kube/config && trap 'rm -f /tmp/.env' EXIT && sed -i 's/\r$$//' /tmp/.env && kubectl create secret generic errandy-secrets --from-env-file=/tmp/.env --dry-run=client -o yaml | kubectl apply -f - && kubectl delete secret firebase-secrets --ignore-not-found && if [ -f '/tmp/$(FIREBASE_JSON_NAME)' ]; then kubectl create secret generic firebase-secrets --from-file=/tmp/$(FIREBASE_JSON_NAME) && rm -f /tmp/$(FIREBASE_JSON_NAME); fi"
	@echo "=> Applying Kubernetes Manifests..."
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "export KUBECONFIG=/home/ubuntu/.kube/config && IMAGE=$$(cat /tmp/errandy-image) && kubectl apply -k /home/ubuntu/errandy/infrastructure/k8s/base && kubectl set image deployment/errandy-api errandy-api=$$IMAGE && kubectl set image deployment/errandy-worker errandy-worker=$$IMAGE && kubectl rollout status deployment/errandy-api --timeout=180s && kubectl rollout status deployment/errandy-worker --timeout=180s"
	$(RUN_MAKE) prune-runtime-images
	@echo "=> Errandy is up and running!"

sync-source:
	@echo "=> Packaging commit from origin/$(DEPLOY_BRANCH)..."
	git fetch origin $(DEPLOY_BRANCH)
	git archive --format=tar.gz --output=errandy.tar.gz origin/$(DEPLOY_BRANCH)
	@$(SCP) -O $(SCP_OPTIONS) -i $(SSH_KEY) errandy.tar.gz ubuntu@$(VM_IP):/tmp/errandy.tar.gz
	@$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "rm -rf /home/ubuntu/errandy && mkdir -p /home/ubuntu/errandy && tar -xzf /tmp/errandy.tar.gz -C /home/ubuntu/errandy && rm -f /tmp/errandy.tar.gz"
	-@$(RM) errandy.tar.gz

build-image: sync-source
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "cd /home/ubuntu/errandy && IMAGE=errandy/app:$$(date +%Y%m%d%H%M%S) && sudo docker build -t $$IMAGE . && sudo docker save $$IMAGE | sudo k3s ctr images import - && echo $$IMAGE | sudo tee /tmp/errandy-image >/dev/null"

seed-db:
	$(call require_vm_ip)
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "export KUBECONFIG=/home/ubuntu/.kube/config && kubectl exec deployment/errandy-api -- node dist/prisma/seed.js"

prune-runtime-images:
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "sudo docker builder prune -af && sudo docker image prune -af && sudo k3s crictl rmi --prune"

stop:
	$(AWS_OPS) stop

sync-dns:
	$(AWS_OPS) sync-dns

configure-cloudflare:
	$(if $(wildcard $(CLOUDFLARE_ENV)),,$(error Missing $(CLOUDFLARE_ENV).))
	$(SCP) -O $(SCP_OPTIONS) -i $(SSH_KEY) $(CLOUDFLARE_ENV) ubuntu@$(VM_IP):/tmp/cloudflare.env
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "sudo mkdir -p /etc/eduvia && sudo tr -d '\r' < /tmp/cloudflare.env | sudo tee /etc/eduvia/cloudflare.env >/dev/null && sudo rm -f /tmp/cloudflare.env && sudo chmod 600 /etc/eduvia/cloudflare.env && sudo /usr/local/bin/eduvia-update-cloudflare-dns.sh"

define require_vm_ip
	$(if $(strip $(VM_IP)),,$(error EC2 instance has no active public IP. Run 'make start' first))
endef

status:
	@$(AWS_OPS) status

state:
	@$(AWS_OPS) state

ip:
	@$(AWS_OPS) ip

pods:
	$(call require_vm_ip)
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "export KUBECONFIG=/home/ubuntu/.kube/config && kubectl get pods -o wide"

ssh:
	$(call require_vm_ip)
	$(SSH) -i $(SSH_KEY) -o StrictHostKeyChecking=no ubuntu@$(VM_IP)

logs-api:
	$(call require_vm_ip)
	$(SSH) $(SSH_COMMON_OPTIONS) -t -i $(SSH_KEY) ubuntu@$(VM_IP) "export KUBECONFIG=/home/ubuntu/.kube/config && kubectl logs -l app=errandy-api -c errandy-api --tail=$(LOG_TAIL) --follow"

logs-worker:
	$(call require_vm_ip)
	$(SSH) $(SSH_COMMON_OPTIONS) -t -i $(SSH_KEY) ubuntu@$(VM_IP) "export KUBECONFIG=/home/ubuntu/.kube/config && kubectl logs -l app=errandy-worker -c errandy-worker --tail=$(LOG_TAIL) --follow"

logs-redis:
	$(call require_vm_ip)
	$(SSH) $(SSH_COMMON_OPTIONS) -t -i $(SSH_KEY) ubuntu@$(VM_IP) "export KUBECONFIG=/home/ubuntu/.kube/config && kubectl logs -l app=redis -c redis --tail=$(LOG_TAIL) --follow"

keepalive:
	$(call require_vm_ip)
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "touch /tmp/eduvia-no-autoshutdown && echo 'Auto-shutdown paused until next reboot/stop.'"

auto-shutdown-status:
	$(call require_vm_ip)
	@$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "UP=$$(awk '{print int($$1/60)}' /proc/uptime); . /etc/eduvia/autoshutdown.conf 2>/dev/null || true; LIMIT=$${AUTO_SHUTDOWN_MINUTES:-360}; echo \"Auto-shutdown: $${UP}m / $${LIMIT}m elapsed\""

push-secrets:
	$(SECRETS_SYNC) push

pull-secrets:
	$(SECRETS_SYNC) pull

list-secrets:
	$(SECRETS_SYNC) list

destroy-all:
	cd $(TF_DIR) && terraform destroy
