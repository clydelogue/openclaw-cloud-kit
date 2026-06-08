#!/usr/bin/env bash
# setup-email-intel.sh — Deploy the email intelligence pipeline
#
# Replaces the old himalaya-based email digest with a 4-stage Claude pipeline
# that produces situation cards, auto-files emails, and serves a web dashboard.
#
# Prerequisites:
#   - OpenClaw installed and running
#   - Python 3.9+
#   - credentials.json copied to the server (Gmail OAuth client)
#
# Usage: bash setup-email-intel.sh

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }

WORKSPACE="$HOME/.openclaw/workspace"
INTEL_DIR="$WORKSPACE/email-intel"
OPENCLAW_CONFIG="$HOME/.openclaw/openclaw.json"

# ── Preflight ────────────────────────────────────────────────
[[ $EUID -eq 0 ]] && error "Do NOT run as root. Run as the 'deploy' user."
[[ ! -f "$OPENCLAW_CONFIG" ]] && error "OpenClaw config not found. Run install-openclaw.sh first."

# Check Python 3
if ! command -v python3 &>/dev/null; then
    error "Python 3 not found. Install with: sudo apt install python3 python3-pip"
fi

PYTHON_VERSION=$(python3 -c "import sys; print(f'{sys.version_info.major}.{sys.version_info.minor}')")
info "Python $PYTHON_VERSION found"

# ── 1. Copy email-intel package ──────────────────────────────
info "Installing email-intel package..."

# If the workspace/email-intel directory exists in the repo (this script's dir),
# copy it to the OpenClaw workspace
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SOURCE_DIR="$SCRIPT_DIR/workspace/email-intel"

if [[ ! -d "$SOURCE_DIR" ]]; then
    error "Source directory not found: $SOURCE_DIR"
fi

# Copy, preserving data/ and output/ if they exist from a previous install
mkdir -p "$INTEL_DIR"
for item in fetch_emails.py pipeline.py file_emails.py build_dashboard.py notify.py run.sh requirements.txt; do
    cp "$SOURCE_DIR/$item" "$INTEL_DIR/$item"
done
cp -r "$SOURCE_DIR/prompts" "$INTEL_DIR/"
cp -r "$SOURCE_DIR/templates" "$INTEL_DIR/"
chmod +x "$INTEL_DIR/run.sh"

mkdir -p "$INTEL_DIR/data/processed" "$INTEL_DIR/output"

info "Package installed to $INTEL_DIR"

# ── 2. Install Python dependencies (venv) ────────────────────
info "Creating Python virtual environment..."
VENV_DIR="$INTEL_DIR/.venv"
if [[ ! -d "$VENV_DIR" ]]; then
    python3 -m venv "$VENV_DIR" || error "Failed to create venv. On Ubuntu: sudo apt install python3.12-venv"
fi
info "Installing Python dependencies..."
"$VENV_DIR/bin/pip" install -r "$INTEL_DIR/requirements.txt" --quiet
info "Dependencies installed in $VENV_DIR"

# ── 3. Check for credentials.json ────────────────────────────
echo ""
if [[ -f "$INTEL_DIR/credentials.json" ]]; then
    info "credentials.json found"
else
    echo "════════════════════════════════════════════════════════════"
    echo "  Gmail OAuth Credentials"
    echo ""
    echo "  You need to copy credentials.json from your Mac:"
    echo ""
    echo "    scp path/to/credentials.json deploy@<SERVER_IP>:$INTEL_DIR/"
    echo ""
    echo "  Then run the OAuth flow:"
    echo ""
    echo "    # On your Mac (SSH with port forwarding):"
    echo "    ssh -L 8080:localhost:8080 deploy@<SERVER_IP>"
    echo ""
    echo "    # On the server:"
    echo "    cd $INTEL_DIR"
    echo "    .venv/bin/python3 fetch_emails.py --auth-only"
    echo ""
    echo "  The browser will open on your Mac for consent."
    echo "  After consent, token.json is created on the server."
    echo "════════════════════════════════════════════════════════════"
fi

# Secure credentials if they exist
for f in credentials.json token.json; do
    [[ -f "$INTEL_DIR/$f" ]] && chmod 600 "$INTEL_DIR/$f"
done

# ── 4. Set up dashboard server ───────────────────────────────
info "Setting up dashboard server (port 8080)..."

SYSTEMD_DIR="$HOME/.config/systemd/user"
mkdir -p "$SYSTEMD_DIR"

cat > "$SYSTEMD_DIR/email-intel-dashboard.service" <<EOF
[Unit]
Description=Email Intelligence Dashboard
After=network.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 -m http.server 8080 --directory $INTEL_DIR/output
WorkingDirectory=$INTEL_DIR/output
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
EOF

systemctl --user daemon-reload
systemctl --user enable email-intel-dashboard
systemctl --user start email-intel-dashboard 2>/dev/null || true
info "Dashboard server started on port 8080"

# ── 5. Update OpenClaw cron job ──────────────────────────────
info "Updating email digest cron job..."

# Remove old email-digest cron if it exists
if openclaw cron list 2>/dev/null | grep -q "email-digest"; then
    warn "Existing email-digest cron job found. Please update it manually:"
    echo "  openclaw cron list  # find the job ID"
    echo "  openclaw cron edit <id> --system-event 'EMAIL DIGEST TIME: Run the email intelligence pipeline: bash ~/.openclaw/workspace/email-intel/run.sh — then confirm to the user that the digest was sent.'"
else
    openclaw cron add \
        --name "email-digest" \
        --cron "0 6,10,14,18,22 * * *" \
        --tz "America/New_York" \
        --session main \
        --system-event "EMAIL DIGEST TIME: Run the email intelligence pipeline: bash ~/.openclaw/workspace/email-intel/run.sh — then confirm to the user that the digest was sent. If there are errors, report them." \
        --wake now \
    && info "Cron job created: 5x daily (6am/10am/2pm/6pm/10pm ET)." \
    || warn "Could not create cron job. Create it manually."
fi

# ── 6. Firewall (optional) ──────────────────────────────────
echo ""
echo "════════════════════════════════════════════════════════════"
echo "  Dashboard Access"
echo ""
echo "  The dashboard is running on port 8080."
echo ""
echo "  Options:"
echo "    1. SSH tunnel:  ssh -L 8080:localhost:8080 deploy@<SERVER_IP>"
echo "       Then visit:  http://localhost:8080/dashboard.html"
echo ""
echo "    2. Open firewall:  sudo ufw allow 8080/tcp"
echo "       Then visit:  http://<SERVER_IP>:8080/dashboard.html"
echo ""
echo "    3. Use ngrok (already set up for voice):"
echo "       ngrok http 8080"
echo "════════════════════════════════════════════════════════════"

# ── Summary ──────────────────────────────────────────────────
echo ""
echo "════════════════════════════════════════════════════════════"
info "Email Intelligence Pipeline installed!"
echo ""
echo "  Package:    $INTEL_DIR"
echo "  Dashboard:  http://localhost:8080/dashboard.html"
echo "  Schedule:   5x daily at 6am/10am/2pm/6pm/10pm ET (OpenClaw cron)"
echo "  Filing:     Auto dry-run for first 3 runs"
echo ""
echo "  Test it now:"
echo "    cd $INTEL_DIR"
echo "    bash run.sh --print-only    # test without sending Telegram"
echo ""
echo "  Manage:"
echo "    openclaw cron list                # note the job id"
echo "    openclaw cron run <job-id>        # force-runs by default"
echo "    systemctl --user status email-intel-dashboard"
echo "    tail -50 $INTEL_DIR/data/run.log"
echo "════════════════════════════════════════════════════════════"
