#!/bin/bash
set -euo pipefail

# ── 1. Swap safety buffer (2 GiB) ─────────────────────────────────────────────
if [ ! -f /swapfile ]; then
  fallocate -l 2G /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# ── 2. Base tools & AWS CLI v2 (ARM64 / x86_64) ──────────────────────────────
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get upgrade -y
DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl gnupg jq unzip

if ! command -v aws >/dev/null 2>&1; then
  ARCH="$(uname -m)"
  curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-$${ARCH}.zip" -o /tmp/awscliv2.zip
  unzip -q /tmp/awscliv2.zip -d /tmp/awscli
  /tmp/awscli/aws/install
  rm -rf /tmp/awscliv2.zip /tmp/awscli
fi

# ── 3. Docker CE & Containerd ─────────────────────────────────────────────────
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg
echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu \
  $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | \
  tee /etc/apt/sources.list.d/docker.list > /dev/null
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
usermod -aG docker ubuntu

# ── 4. K3s with automatic image GC thresholds ─────────────────────────────────
curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC="server \
  --kubelet-arg=image-gc-high-threshold=75 \
  --kubelet-arg=image-gc-low-threshold=60 \
  --kubelet-arg=eviction-hard=imagefs.available<10%,nodefs.available<10%" sh -

sleep 15

mkdir -p /home/ubuntu/.kube
cp /etc/rancher/k3s/k3s.yaml /home/ubuntu/.kube/config
chown ubuntu:ubuntu /home/ubuntu/.kube/config
grep -q "KUBECONFIG=" /home/ubuntu/.bashrc || echo "export KUBECONFIG=/home/ubuntu/.kube/config" >> /home/ubuntu/.bashrc

# ── 5. Eduvia Host Config Directory ───────────────────────────────────────────
mkdir -p /etc/eduvia
cat <<'EOF' > /etc/eduvia/aws.env
BACKUP_BUCKET=${backup_bucket_name}
AWS_REGION=${aws_region}
EOF

cat <<'EOF' > /etc/eduvia/autoshutdown.conf
AUTO_SHUTDOWN_MINUTES=${auto_shutdown_minutes}
EOF

# ── 6. Cloudflare Dynamic DNS Updater (runs automatically on every boot) ──────
cat <<'EOF' > /usr/local/bin/eduvia-update-cloudflare-dns.sh
#!/bin/bash
set -euo pipefail

ENV_FILE="/etc/eduvia/cloudflare.env"
if [ ! -f "$ENV_FILE" ]; then
  echo "Cloudflare config $ENV_FILE not found; skipping DNS sync."
  exit 0
fi

# shellcheck disable=SC1090
source <(tr -d '\r' < "$ENV_FILE")

if [ -z "$${CF_API_TOKEN:-}" ] || [ -z "$${CF_ZONE_ID:-}" ]; then
  echo "CF_API_TOKEN or CF_ZONE_ID missing in $ENV_FILE; skipping."
  exit 0
fi

RECORDS="$${CF_RECORDS:-api.eduvia.name.ng,metrics.eduvia.name.ng}"
PROXIED="$${CF_PROXIED:-true}"

# Read current ephemeral public IPv4 via IMDSv2 (fallback to checkip)
TOKEN=$(curl -fsS -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 60" || true)
PUBLIC_IP=""
if [ -n "$TOKEN" ]; then
  PUBLIC_IP=$(curl -fsS -H "X-aws-ec2-metadata-token: $TOKEN" "http://169.254.169.254/latest/meta-data/public-ipv4" || true)
fi
if [ -z "$PUBLIC_IP" ]; then
  PUBLIC_IP=$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')
fi

if [ -z "$PUBLIC_IP" ]; then
  echo "Failed to detect public IPv4." >&2
  exit 1
fi

IFS=',' read -ra HOST_LIST <<< "$RECORDS"
for RECORD_NAME in "$${HOST_LIST[@]}"; do
  RECORD_NAME=$(echo "$RECORD_NAME" | xargs)
  [ -z "$RECORD_NAME" ] && continue

  RESP=$(curl -fsS -X GET "https://api.cloudflare.com/client/v4/zones/$${CF_ZONE_ID}/dns_records?type=A&name=$${RECORD_NAME}" \
    -H "Authorization: Bearer $${CF_API_TOKEN}" \
    -H "Content-Type: application/json")

  RECORD_ID=$(echo "$RESP" | jq -r '.result[0].id // empty')
  CURRENT_IP=$(echo "$RESP" | jq -r '.result[0].content // empty')

  if [ "$CURRENT_IP" = "$PUBLIC_IP" ] && [ -n "$RECORD_ID" ]; then
    echo "Cloudflare $RECORD_NAME already points to $PUBLIC_IP"
    continue
  fi

  PAYLOAD=$(jq -n --arg type "A" --arg name "$RECORD_NAME" --arg content "$PUBLIC_IP" --argjson proxied "$PROXIED" \
    '{type: $type, name: $name, content: $content, ttl: 1, proxied: $proxied}')

  if [ -n "$RECORD_ID" ]; then
    curl -fsS -X PUT "https://api.cloudflare.com/client/v4/zones/$${CF_ZONE_ID}/dns_records/$${RECORD_ID}" \
      -H "Authorization: Bearer $${CF_API_TOKEN}" \
      -H "Content-Type: application/json" \
      --data "$PAYLOAD" > /dev/null
    echo "Updated Cloudflare A record: $RECORD_NAME -> $PUBLIC_IP"
  else
    curl -fsS -X POST "https://api.cloudflare.com/client/v4/zones/$${CF_ZONE_ID}/dns_records" \
      -H "Authorization: Bearer $${CF_API_TOKEN}" \
      -H "Content-Type: application/json" \
      --data "$PAYLOAD" > /dev/null
    echo "Created Cloudflare A record: $RECORD_NAME -> $PUBLIC_IP"
  fi
done
EOF
chmod +x /usr/local/bin/eduvia-update-cloudflare-dns.sh

cat <<'EOF' > /etc/systemd/system/eduvia-cf-dns.service
[Unit]
Description=Update Cloudflare DNS with EC2 public IP
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/eduvia-update-cloudflare-dns.sh

[Install]
WantedBy=multi-user.target
EOF

# ── 7. Auto-Shutdown Safety Timer (runs backup before poweroff) ───────────────
cat <<'EOF' > /usr/local/bin/eduvia-auto-shutdown.sh
#!/bin/bash
set -euo pipefail

CONF="/etc/eduvia/autoshutdown.conf"
AUTO_SHUTDOWN_MINUTES=360
if [ -f "$CONF" ]; then
  # shellcheck disable=SC1090
  source "$CONF"
fi

if [ "$${AUTO_SHUTDOWN_MINUTES:-0}" -le 0 ]; then
  exit 0
fi

if [ -f /tmp/eduvia-no-autoshutdown ]; then
  exit 0
fi

UPTIME_MIN=$(awk '{print int($1/60)}' /proc/uptime)
if [ "$UPTIME_MIN" -lt "$AUTO_SHUTDOWN_MINUTES" ]; then
  exit 0
fi

logger -t eduvia-autoshutdown "Uptime $${UPTIME_MIN}m reached limit $${AUTO_SHUTDOWN_MINUTES}m. Running final MySQL backup before shutdown..."

export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
if kubectl get cronjob mysql-s3-backup >/dev/null 2>&1; then
  JOB_NAME="autoshutdown-backup-$(date +%s)"
  kubectl create job --from=cronjob/mysql-s3-backup "$JOB_NAME"
  if ! kubectl wait --for=condition=complete "job/$JOB_NAME" --timeout=120s; then
    logger -t eduvia-autoshutdown "ERROR: Pre-shutdown DB backup failed! Aborting shutdown to prevent data loss."
    exit 1
  fi
  kubectl delete job "$JOB_NAME" --ignore-not-found
fi

logger -t eduvia-autoshutdown "Backup verified. Powering off EC2 instance now."
systemctl poweroff
EOF
chmod +x /usr/local/bin/eduvia-auto-shutdown.sh

cat <<'EOF' > /etc/systemd/system/eduvia-auto-shutdown.service
[Unit]
Description=Eduvia Auto-Shutdown Safety Check

[Service]
Type=oneshot
ExecStart=/usr/local/bin/eduvia-auto-shutdown.sh
EOF

cat <<'EOF' > /etc/systemd/system/eduvia-auto-shutdown.timer
[Unit]
Description=Run Eduvia Auto-Shutdown Safety Check every 5 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
EOF

# ── 8. Periodic Docker & K3s Garbage Collection ───────────────────────────────
cat <<'EOF' > /usr/local/bin/eduvia-gc.sh
#!/bin/bash
set -euo pipefail
docker builder prune -af || true
docker image prune -af || true
k3s crictl rmi --prune || true
EOF
chmod +x /usr/local/bin/eduvia-gc.sh

cat <<'EOF' > /etc/systemd/system/eduvia-gc.service
[Unit]
Description=Eduvia Docker and K3s Image Garbage Collection

[Service]
Type=oneshot
ExecStart=/usr/local/bin/eduvia-gc.sh
EOF

cat <<'EOF' > /etc/systemd/system/eduvia-gc.timer
[Unit]
Description=Run Eduvia Docker and K3s GC daily

[Timer]
OnBootSec=30min
OnUnitActiveSec=24h

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable eduvia-cf-dns.service
systemctl enable --now eduvia-auto-shutdown.timer
systemctl enable --now eduvia-gc.timer

echo "K3s + AWS Cloud-Init setup complete."
