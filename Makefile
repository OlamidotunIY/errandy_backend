# ==============================================================================
# Errandy Backend — AWS EC2 (eu-north-1) + K3s Deployment Makefile
# Idle shutdown & wake-on-demand are managed by cloud-wake-plane.
# ==============================================================================

TF_DIR = infrastructure/terraform
AWS_OPS = powershell -NoProfile -ExecutionPolicy Bypass -File infrastructure/scripts/aws-ops.ps1
SECRETS_SYNC = powershell -NoProfile -ExecutionPolicy Bypass -File infrastructure/scripts/sync-secrets.ps1 -Prefix /errandy/errandy_backend -Region eu-north-1
ENV_FILE = $(if $(wildcard .env.production),.env.production,.env)
DEPLOY_REF ?= origin/main
SSH_COMMON_OPTIONS = -o BatchMode=yes -o ConnectTimeout=20 -o ConnectionAttempts=5 -o ServerAliveInterval=15 -o ServerAliveCountMax=2 -o StrictHostKeyChecking=no
SSH_OPTIONS = -n $(SSH_COMMON_OPTIONS)
SCP_OPTIONS = $(SSH_COMMON_OPTIONS)
FIREBASE_JSON := $(firstword $(wildcard infrastructure/Firebase/*.json))
FIREBASE_JSON_NAME := $(notdir $(FIREBASE_JSON))

ifeq ($(OS),Windows_NT)
    SSH = C:\Windows\sysnative\OpenSSH\ssh.exe
    SCP = C:\Windows\sysnative\OpenSSH\scp.exe
    SSH_KEY ?= $(if $(wildcard $(USERPROFILE)\.ssh\id_rsa_aws),$(USERPROFILE)\.ssh\id_rsa_aws,$(USERPROFILE)\.ssh\id_rsa_azure)
    RM = node -e "try { require('fs').unlinkSync('errandy.tar.gz'); } catch(e){}"
    RUN_MAKE = cmd /c "$(MAKE)"
    VM_IP = $(shell $(AWS_OPS) ip)
else
    SSH = ssh
    SCP = scp
    SSH_KEY ?= $(if $(wildcard ~/.ssh/id_rsa_aws),~/.ssh/id_rsa_aws,~/.ssh/id_rsa_azure)
    RM = rm -f
    RUN_MAKE = $(MAKE)
    INSTANCE_ID = $(shell terraform -chdir=$(TF_DIR) output -raw instance_id)
    AWS_REGION = $(shell terraform -chdir=$(TF_DIR) output -raw aws_region)
    VM_IP = $(shell aws ec2 describe-instances --instance-ids $(INSTANCE_ID) --region $(AWS_REGION) --query "Reservations[0].Instances[0].PublicIpAddress" --output text)
endif

.PHONY: start stop deploy-stack build-image sync-source seed-db prune-runtime-images \
        status state ip pods ssh snapshot-ebs logs-api logs-worker logs-redis \
        push-secrets pull-secrets list-secrets destroy-all

define require_vm_ip
	$(if $(strip $(VM_IP)),,$(error EC2 instance has no active public IP (it is stopped or not provisioned). Run 'make start' first))
endef

# 1. Start (or provision on first run) the AWS EC2 instance in eu-north-1
start:
ifeq ($(OS),Windows_NT)
	$(AWS_OPS) start
	@powershell -NoProfile -Command "$$ip = ($(AWS_OPS) ip); & '$(SSH)' $(SSH_OPTIONS) -i '$(SSH_KEY)' ubuntu@$$ip 'while ! command -v k3s >/dev/null 2>&1; do echo Waiting for K3s cloud-init...; sleep 5; done; while ! sudo k3s kubectl get node >/dev/null 2>&1; do echo Waiting for Kubernetes node...; sleep 5; done; sudo k3s kubectl get deployment errandy-api >/dev/null 2>&1'; if ($$LASTEXITCODE -eq 0) { Write-Host '=> Existing K3s deployment is running.' } else { exit 42 }" || $(RUN_MAKE) deploy-stack
else
	@echo "=> Starting instance $(INSTANCE_ID) in $(AWS_REGION)..."
	aws ec2 start-instances --instance-ids $(INSTANCE_ID) --region $(AWS_REGION) >/dev/null
	aws ec2 wait instance-running --instance-ids $(INSTANCE_ID) --region $(AWS_REGION)
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "while ! command -v k3s >/dev/null 2>&1; do echo 'Waiting for K3s cloud-init...'; sleep 5; done; while ! sudo k3s kubectl get node >/dev/null 2>&1; do echo 'Waiting for Kubernetes node...'; sleep 5; done"
	@if $(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "sudo k3s kubectl get deployment errandy-api >/dev/null 2>&1"; then \
		echo "=> Existing K3s deployment is running at $(VM_IP)."; \
	else \
		$(RUN_MAKE) deploy-stack; \
	fi
endif

# 2. Deploy/update secrets, Docker image, and Kubernetes manifests
deploy-stack:
	$(if $(wildcard $(ENV_FILE)),,$(error Missing environment file: $(ENV_FILE). Run 'make pull-secrets' first))
	$(call require_vm_ip)
	@echo "=> Checking if Docker and K3s are installed and ready on $(VM_IP)..."
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "while ! command -v docker >/dev/null 2>&1; do echo 'Waiting for Docker...'; sleep 5; done; while ! command -v k3s >/dev/null 2>&1; do echo 'Waiting for K3s...'; sleep 5; done; while ! sudo k3s kubectl get node >/dev/null 2>&1; do echo 'Waiting for Kubernetes to be ready...'; sleep 5; done; echo 'Infrastructure is Ready!'"
	@echo "=> Syncing Secrets ($(ENV_FILE)) to EC2..."
	@$(SCP) -O $(SCP_OPTIONS) -i $(SSH_KEY) $(ENV_FILE) ubuntu@$(VM_IP):/tmp/.env
ifneq ($(strip $(FIREBASE_JSON)),)
	@$(SCP) -O $(SCP_OPTIONS) -i $(SSH_KEY) $(FIREBASE_JSON) ubuntu@$(VM_IP):/tmp/$(FIREBASE_JSON_NAME)
else
	@echo "=> No Firebase service-account JSON found in infrastructure/Firebase/."
endif
	@echo "=> Ensuring Docker Image errandy/app:latest exists in K3s..."
	@$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "sudo k3s ctr images ls | grep -q errandy/app:latest" || $(RUN_MAKE) build-image
	@echo "=> Applying Kubernetes Secrets..."
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "export KUBECONFIG=/home/ubuntu/.kube/config && trap 'rm -f /tmp/.env' EXIT && sed -i 's/\r$$//' /tmp/.env && kubectl create secret generic errandy-secrets --from-env-file=/tmp/.env --dry-run=client -o yaml | kubectl apply -f - && kubectl delete secret firebase-secrets --ignore-not-found && if [ -f '/tmp/$(FIREBASE_JSON_NAME)' ]; then kubectl create secret generic firebase-secrets --from-file=/tmp/$(FIREBASE_JSON_NAME) && rm -f /tmp/$(FIREBASE_JSON_NAME); fi"
	@echo "=> Syncing & Applying Kubernetes Manifests..."
	@$(RUN_MAKE) sync-source
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "export KUBECONFIG=/home/ubuntu/.kube/config && kubectl apply -k /home/ubuntu/errandy/infrastructure/k8s/base"
	@echo "=> Rolling out the Errandy API and Worker deployments..."
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "export KUBECONFIG=/home/ubuntu/.kube/config && kubectl rollout restart deployment/errandy-api deployment/errandy-worker && kubectl rollout status deployment/errandy-api --timeout=180s && kubectl rollout status deployment/errandy-worker --timeout=180s"
	$(RUN_MAKE) prune-runtime-images
	@echo "=> Environment is completely up and running!"

sync-source:
	@echo "=> Packaging git ref $(DEPLOY_REF)..."
ifeq ($(DEPLOY_REF),origin/main)
	git fetch origin main
endif
	git archive --format=tar.gz --output=errandy.tar.gz $(DEPLOY_REF)
	@echo "=> Uploading errandy.tar.gz to ubuntu@$(VM_IP):/tmp/..."
	@$(SCP) -O $(SCP_OPTIONS) -i $(SSH_KEY) errandy.tar.gz ubuntu@$(VM_IP):/tmp/errandy.tar.gz
	@echo "=> Extracting on remote EC2 at /home/ubuntu/errandy..."
	@$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "rm -rf /home/ubuntu/errandy && mkdir -p /home/ubuntu/errandy && tar -xzf /tmp/errandy.tar.gz -C /home/ubuntu/errandy && rm -f /tmp/errandy.tar.gz"
	-@$(RM) errandy.tar.gz

build-image: sync-source
	@echo "=> Building Docker Image and Loading into K3s..."
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "cd /home/ubuntu/errandy && sudo docker build -t errandy/app:latest . && sudo docker save errandy/app:latest | sudo k3s ctr images import -"

seed-db:
	$(call require_vm_ip)
	@echo "=> Running Prisma DB Seed inside errandy-api pod..."
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "export KUBECONFIG=/home/ubuntu/.kube/config && kubectl exec deployment/errandy-api -- node dist/prisma/seed.js"

prune-runtime-images:
	$(call require_vm_ip)
	@echo "=> Pruning unused Docker build cache and K3s images..."
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "sudo docker builder prune -af && sudo docker image prune -af && sudo k3s crictl rmi --prune"

# 3. Stop the EC2 instance ($0/hr compute, EBS disk preserved for cloud-wake-plane)
stop:
ifeq ($(OS),Windows_NT)
	$(AWS_OPS) stop
else
	aws ec2 stop-instances --instance-ids $(INSTANCE_ID) --region $(AWS_REGION) && aws ec2 wait instance-stopped --instance-ids $(INSTANCE_ID) --region $(AWS_REGION)
endif

snapshot-ebs:
ifeq ($(OS),Windows_NT)
	$(AWS_OPS) snapshot
else
	@echo "=> Use Windows make or aws ec2 create-snapshot."
endif

status:
ifeq ($(OS),Windows_NT)
	@$(AWS_OPS) status
else
	@aws ec2 describe-instances --instance-ids $(INSTANCE_ID) --region $(AWS_REGION) --query "Reservations[0].Instances[0].{InstanceId:InstanceId,State:State.Name,PublicIp:PublicIpAddress}" --output table
endif
ifneq ($(strip $(VM_IP)),)
	@$(RUN_MAKE) pods
endif

state:
ifeq ($(OS),Windows_NT)
	@$(AWS_OPS) state
else
	@aws ec2 describe-instances --instance-ids $(INSTANCE_ID) --region $(AWS_REGION) --query "Reservations[0].Instances[0].State.Name" --output text
endif

ip:
ifeq ($(OS),Windows_NT)
	@$(AWS_OPS) ip
else
	@echo "$(VM_IP)"
endif

pods:
	$(call require_vm_ip)
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "export KUBECONFIG=/home/ubuntu/.kube/config && kubectl get pods -o wide"

ssh:
	$(call require_vm_ip)
	@echo "=> Connecting to EC2 $(VM_IP)..."
	$(SSH) -i $(SSH_KEY) -o StrictHostKeyChecking=no ubuntu@$(VM_IP)

logs-api:
	$(call require_vm_ip)
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "export KUBECONFIG=/home/ubuntu/.kube/config && kubectl logs -f -l app=errandy-api"

logs-worker:
	$(call require_vm_ip)
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "export KUBECONFIG=/home/ubuntu/.kube/config && kubectl logs -f -l app=errandy-worker"

logs-redis:
	$(call require_vm_ip)
	$(SSH) $(SSH_OPTIONS) -i $(SSH_KEY) ubuntu@$(VM_IP) "export KUBECONFIG=/home/ubuntu/.kube/config && kubectl logs -f -l app=redis"

# Sync gitignored secrets (.env, tfvars, Firebase) to/from AWS SSM Parameter Store
push-secrets:
	$(SECRETS_SYNC) push

pull-secrets:
	$(SECRETS_SYNC) pull

list-secrets:
	$(SECRETS_SYNC) list

# Destructive teardown (permanently removes EC2, VPC, and EBS)
destroy-all:
	cd $(TF_DIR) && terraform destroy
