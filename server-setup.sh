#!/usr/bin/env bash
# server-setup.sh — Harden a fresh Ubuntu 24.04 server and install Node 24
# Run as root on a fresh Hetzner CX22 (or similar)
#
# Usage: ssh root@<server-ip> 'bash -s' < server-setup.sh

set -euo pipefail

# ── Colors ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }

# ── Preflight ────────────────────────────────────────────────────────────────
[[ $EUID -ne 0 ]] && error "Run this script as root."
[[ ! -f /etc/os-release ]] && error "Cannot detect OS."
source /etc/os-release
[[ "$ID" != "ubuntu" ]] && warn "Tested on Ubuntu 24.04. Proceed with caution on $PRETTY_NAME."

info "Starting server setup..."

# ── 1. System updates ───────────────────────────────────────────────────────
info "Updating packages..."
apt-get update -qq
apt-get upgrade -y -qq
apt-get install -y -qq \
    curl \
    git \
    ufw \
    fail2ban \
    unattended-upgrades \
    apt-transport-https \
    ca-certificates \
    gnupg

# ── 2. Create deploy user ───────────────────────────────────────────────────
DEPLOY_USER="deploy"

if id "$DEPLOY_USER" &>/dev/null; then
    info "User '$DEPLOY_USER' already exists."
else
    info "Creating user '$DEPLOY_USER'..."
    useradd -m -s /bin/bash -G sudo "$DEPLOY_USER"
    # Copy root's authorized_keys so you can SSH in as deploy
    mkdir -p /home/$DEPLOY_USER/.ssh
    cp /root/.ssh/authorized_keys /home/$DEPLOY_USER/.ssh/authorized_keys
    chown -R $DEPLOY_USER:$DEPLOY_USER /home/$DEPLOY_USER/.ssh
    chmod 700 /home/$DEPLOY_USER/.ssh
    chmod 600 /home/$DEPLOY_USER/.ssh/authorized_keys
    # Passwordless sudo
    echo "$DEPLOY_USER ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/$DEPLOY_USER
    chmod 440 /etc/sudoers.d/$DEPLOY_USER
fi

# ── 3. SSH hardening ────────────────────────────────────────────────────────
info "Hardening SSH..."
SSHD_CONFIG="/etc/ssh/sshd_config"

# Backup original
cp "$SSHD_CONFIG" "${SSHD_CONFIG}.bak"

# Apply hardening settings
cat > /etc/ssh/sshd_config.d/99-hardening.conf <<'SSHEOF'
PermitRootLogin no
PasswordAuthentication no
PubkeyAuthentication yes
AuthenticationMethods publickey
X11Forwarding no
MaxAuthTries 3
LoginGraceTime 30
AllowUsers deploy
SSHEOF

# Validate config before restarting
# Ubuntu 24.04 uses ssh.service (not sshd.service)
/usr/sbin/sshd -t && systemctl restart ssh || {
    warn "sshd config test failed — restoring backup."
    cp "${SSHD_CONFIG}.bak" "$SSHD_CONFIG"
    rm -f /etc/ssh/sshd_config.d/99-hardening.conf
    systemctl restart ssh
    error "SSH hardening failed. Original config restored."
}

info "SSH hardened: root login disabled, password auth off, key-only."

# ── 4. Firewall (UFW) ───────────────────────────────────────────────────────
info "Configuring firewall..."
ufw default deny incoming
ufw default allow outgoing
ufw allow ssh
# OpenClaw gateway (only if you need remote access to the web UI)
# ufw allow 18789/tcp comment 'OpenClaw Gateway'
# ufw allow 18790/tcp comment 'OpenClaw Bridge'
ufw --force enable

info "Firewall active: SSH allowed, all other incoming blocked."

# ── 5. fail2ban ──────────────────────────────────────────────────────────────
info "Configuring fail2ban..."
cat > /etc/fail2ban/jail.local <<'F2BEOF'
[DEFAULT]
bantime  = 1h
findtime = 10m
maxretry = 3

[sshd]
enabled = true
port    = ssh
filter  = sshd
logpath = /var/log/auth.log
F2BEOF

systemctl enable fail2ban
systemctl restart fail2ban

# ── 6. Automatic security updates ───────────────────────────────────────────
info "Enabling unattended security upgrades..."
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'APTEOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
APTEOF

# ── 7. Install Node.js 24 via NodeSource ────────────────────────────────────
# OpenClaw recommends Node 24 (22.19+ also supported).
info "Installing Node.js 24..."
curl -fsSL https://deb.nodesource.com/setup_24.x | bash -
apt-get install -y -qq nodejs

# Verify
NODE_VERSION=$(node --version)
info "Node.js $NODE_VERSION installed."

# Enable corepack for pnpm support (OpenClaw uses pnpm)
corepack enable

# ── 8. Set timezone ─────────────────────────────────────────────────────────
timedatectl set-timezone America/New_York

# ── Summary ──────────────────────────────────────────────────────────────────
echo ""
echo "════════════════════════════════════════════════════════════"
info "Server setup complete!"
echo ""
echo "  SSH:        ssh deploy@$(hostname -I | awk '{print $1}')"
echo "  Node:       $NODE_VERSION"
echo "  Firewall:   UFW active (SSH only)"
echo "  fail2ban:   Enabled (3 attempts, 1hr ban)"
echo "  Auto-update: Security patches applied daily"
echo ""
echo "  ⚠  Root SSH login is now DISABLED."
echo "  ⚠  Test 'ssh deploy@<ip>' in a NEW terminal before"
echo "     closing this session!"
echo ""
echo "  Next: Run install-openclaw.sh as the deploy user."
echo "════════════════════════════════════════════════════════════"
