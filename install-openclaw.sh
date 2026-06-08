#!/usr/bin/env bash
# install-openclaw.sh — Install OpenClaw and set up systemd daemon
# Run as the 'deploy' user (not root)
#
# Usage: ssh deploy@<server-ip> 'bash -s' < install-openclaw.sh
#
# NOTE (June 2026, UNVERIFIED): OpenClaw now ships a one-line installer that also
# installs Node, build tools, pnpm, and the gateway daemon:
#     curl -fsSL https://openclaw.ai/install.sh | bash
# This script keeps the explicit npm + systemd path that is known to work here.
# The one-liner is simpler but has not been tested over non-interactive SSH —
# try it only if you want to consolidate, and confirm the daemon comes up.

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }

# ── Preflight ────────────────────────────────────────────────────────────────
[[ $EUID -eq 0 ]] && error "Do NOT run as root. Run as the 'deploy' user."

command -v node >/dev/null 2>&1 || error "Node.js not found. Run server-setup.sh first."

NODE_MAJOR=$(node -v | cut -d. -f1 | tr -d v)
[[ "$NODE_MAJOR" -lt 22 ]] && error "Node 22.19+ required, 24 recommended (found: $(node -v))."

info "Node $(node -v) detected. Starting OpenClaw install..."

# ── 1. Install OpenClaw globally ─────────────────────────────────────────────
info "Installing OpenClaw via npm..."
sudo npm install -g openclaw@latest

# Verify
command -v openclaw >/dev/null 2>&1 || error "openclaw command not found after install."
info "OpenClaw installed: $(openclaw --version 2>/dev/null || echo 'version unknown')"

# ── 2. Run onboarding wizard ────────────────────────────────────────────────
echo ""
echo "════════════════════════════════════════════════════════════"
echo "  OpenClaw Onboarding Wizard"
echo ""
echo "  You'll be prompted to configure:"
echo "    1. Anthropic API key (for Claude)"
echo "    2. Brave Search API key"
echo "    3. Telegram bot token"
echo "    4. Workspace directory"
echo ""
echo "  Have your API keys ready."
echo "════════════════════════════════════════════════════════════"
echo ""

openclaw onboard --install-daemon

# ── 3. Verify systemd daemon ────────────────────────────────────────────────
info "Checking systemd service..."

# The onboard wizard with --install-daemon should create a systemd user service
# Typical location: ~/.config/systemd/user/openclaw.service
if systemctl --user is-active openclaw &>/dev/null; then
    info "OpenClaw daemon is running."
elif systemctl --user is-enabled openclaw &>/dev/null; then
    info "OpenClaw daemon is enabled but not active. Starting..."
    systemctl --user start openclaw
else
    warn "systemd service not found. Creating manually..."

    mkdir -p ~/.config/systemd/user

    cat > ~/.config/systemd/user/openclaw.service <<'UNITEOF'
[Unit]
Description=OpenClaw Gateway
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=%h/.local/bin/openclaw gateway
Restart=on-failure
RestartSec=10
Environment=NODE_ENV=production

[Install]
WantedBy=default.target
UNITEOF

    systemctl --user daemon-reload
    systemctl --user enable openclaw
    systemctl --user start openclaw
    info "Manual systemd service created and started."
fi

# Enable lingering so user services run without an active login session
sudo loginctl enable-linger "$USER"

# ── 4. Telegram channel setup ───────────────────────────────────────────────
echo ""
echo "════════════════════════════════════════════════════════════"
echo "  Telegram Setup"
echo ""
echo "  If the onboard wizard didn't capture it, set the Telegram bot token in"
echo "  ~/.openclaw/openclaw.json (channels.telegram.botToken) or via the"
echo "  TELEGRAM_BOT_TOKEN env var, then restart the gateway."
echo ""
echo "  After your first DM, approve yourself (first approval also sets owner):"
echo "    openclaw pairing list telegram"
echo "    openclaw pairing approve telegram <CODE>"
echo ""
echo "  You'll need your bot token from @BotFather."
echo "════════════════════════════════════════════════════════════"

# ── Summary ──────────────────────────────────────────────────────────────────
GATEWAY_PORT=18789
echo ""
echo "════════════════════════════════════════════════════════════"
info "OpenClaw installation complete!"
echo ""
echo "  Status:     systemctl --user status openclaw"
echo "  Logs:       journalctl --user -u openclaw -f"
echo "  Gateway:    http://localhost:$GATEWAY_PORT"
echo "  Config:     ~/.openclaw/openclaw.json"
echo "  Workspace:  ~/.openclaw/workspace"
echo ""
echo "  Approve your Telegram DM (your first message returns a code):"
echo "    openclaw pairing list telegram"
echo "    openclaw pairing approve telegram <CODE>"
echo ""
echo "  Next: Run setup-vault-sync.sh for Obsidian vault sync."
echo "════════════════════════════════════════════════════════════"
