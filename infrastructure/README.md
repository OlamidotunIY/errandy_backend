# Infrastructure & Deployment Guide

This guide covers deploying **Errandy Backend** onto a single **AWS EC2 (`eu-north-1`, `t4g.medium`, ARM64)** node running **K3s**, with external **MongoDB Atlas** (`DATABASE_URL`), **Cloudflare Tunnel (`cloudflared`)** for `api.errandy.name.ng`, and **`cloud-wake-plane`** managing 30-minute idle shutdown and wake-on-demand.

---

## 1. Prerequisites & Secrets (AWS SSM Parameter Store)

Secrets for this repo are stored in AWS SSM Parameter Store under `/errandy/errandy_backend` (`eu-north-1`).

| Command | Description |
| :--- | :--- |
| `make list-secrets` | Lists secret files stored in SSM under `/errandy/errandy_backend`. |
| `make pull-secrets` | Pulls `.env`, Firebase service-account JSON, and `infrastructure/terraform/terraform.tfvars` from SSM. |
| `make push-secrets` | Uploads local gitignored secret files back to SSM. |

---

## 2. Makefile Automation (Run from `errandy_backend/`)

| Command | Description |
| :--- | :--- |
| `make start` | **Provision or Start:** Creates the EC2 instance in `eu-north-1` on first run (or starts it if stopped), waits for SSH/K3s, and deploys the stack if not yet deployed. |
| `make deploy-stack` | **Deploy/Update:** Syncs `.env` and Firebase JSON as K8s secrets, builds `errandy/app:latest` (if missing), applies `infrastructure/k8s/base`, and rolls out `errandy-api` & `errandy-worker`. |
| `make build-image` | **Force Rebuild:** Packages `DEPLOY_REF` (default `origin/main`; override with `DEPLOY_REF=HEAD`), builds the Docker image on the EC2 node, and imports it into K3s. |
| `make seed-db` | **Database Seed:** Runs `node dist/prisma/seed.js` inside `errandy-api` against MongoDB Atlas. |
| `make stop` | **Stop Compute:** Stops the EC2 instance (`$0/hr` compute, EBS disk preserved). Normally handled automatically by `cloud-wake-plane` after idle timeout. |
| `make status` | Shows EC2 instance state, public IP, and running K3s pods. |
| `make snapshot-ebs` | Takes an EBS snapshot of the root disk (keeps the newest 3). |
| `make ssh` | Connects to the running EC2 node via SSH. |
| `make logs-api` | Streams live logs for `errandy-api`. |
| `make logs-worker` | Streams live logs for `errandy-worker`. |
| `make logs-redis` | Streams live logs for `redis`. |
| `make destroy-all` | Permanently destroys the EC2 instance, VPC, and EBS volume (`terraform destroy`). |

---

## 3. Cloudflare Tunnel + `cloud-wake-plane` Integration

1. After `make start`, copy the `instance_id` output from `infrastructure/terraform`:
   ```powershell
   terraform -chdir=infrastructure/terraform output -raw instance_id
   ```
2. Install `cloudflared` on the EC2 instance (`make ssh`) and route `api.errandy.name.ng` to `http://localhost:80` (Traefik ingress).
3. Register `errandy` in `cloud-wake-plane/config/projects.json` with `hosts: ["api.errandy.name.ng"]`, `awsRegion: "eu-north-1"`, `idleTimeoutMinutes: 30`, and `enabled: true` (no `preStopSsmCommand` needed because MongoDB is hosted externally on MongoDB Atlas).
4. Add `api.errandy.name.ng/*` to `routes` and `HOST_MAP_JSON` in `cloud-wake-plane/packages/cloudflare-worker/wrangler.toml` and deploy the worker (`pnpm worker:deploy`).

---

## 4. Kubernetes Commands (Inside the EC2 Node)

After running `make ssh`:

- `kubectl get pods -o wide` — Check pod status
- `kubectl get ingress` — Confirm `api.errandy.name.ng` is mapped to `errandy-api:8080`
- `kubectl rollout restart deployment errandy-api errandy-worker` — Restart services without rebuilding
