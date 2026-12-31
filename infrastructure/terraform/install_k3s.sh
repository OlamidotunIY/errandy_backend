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

# ── 2. Base tools ─────────────────────────────────────────────────────────────
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get upgrade -y
DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl gnupg jq unzip

# ── 3. Ensure AWS SSM Agent is running (for cloud-wake-plane compatibility) ──
if snap list amazon-ssm-agent >/dev/null 2>&1; then
  systemctl enable --now snap.amazon-ssm-agent.amazon-ssm-agent.service || true
elif systemctl list-unit-files | grep -q '^amazon-ssm-agent.service'; then
  systemctl enable --now amazon-ssm-agent.service || true
fi

# ── 4. Docker CE & Containerd ─────────────────────────────────────────────────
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

# ── 5. K3s with automatic image GC thresholds ─────────────────────────────────
curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC="server \
  --kubelet-arg=image-gc-high-threshold=75 \
  --kubelet-arg=image-gc-low-threshold=60 \
  --kubelet-arg=eviction-hard=imagefs.available<10%,nodefs.available<10%" sh -

sleep 15

mkdir -p /home/ubuntu/.kube
cp /etc/rancher/k3s/k3s.yaml /home/ubuntu/.kube/config
chown ubuntu:ubuntu /home/ubuntu/.kube/config
grep -q "KUBECONFIG=" /home/ubuntu/.bashrc || echo "export KUBECONFIG=/home/ubuntu/.kube/config" >> /home/ubuntu/.bashrc

# ── 6. Periodic Docker & K3s Garbage Collection ───────────────────────────────
cat <<'EOF' > /usr/local/bin/errandy-gc.sh
#!/bin/bash
set -euo pipefail
docker builder prune -af || true
docker image prune -af || true
k3s crictl rmi --prune || true
EOF
chmod +x /usr/local/bin/errandy-gc.sh

cat <<'EOF' > /etc/systemd/system/errandy-gc.service
[Unit]
Description=Errandy Docker and K3s Image Garbage Collection

[Service]
Type=oneshot
ExecStart=/usr/local/bin/errandy-gc.sh
EOF

cat <<'EOF' > /etc/systemd/system/errandy-gc.timer
[Unit]
Description=Run Errandy Docker and K3s GC daily

[Timer]
OnBootSec=30min
OnUnitActiveSec=24h

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now errandy-gc.timer

echo "K3s + AWS Cloud-Init setup complete. Idle shutdown is managed by cloud-wake-plane."
