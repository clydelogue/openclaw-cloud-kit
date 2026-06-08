#!/usr/bin/env bash
# configure-media.sh — Enable voice memo transcription and image understanding
# Run as the 'deploy' user on the server AFTER install-openclaw.sh
#
# Usage: bash configure-media.sh
#
# Requires: GROQ_API_KEY environment variable (for free Whisper transcription)
#   Get one at: https://console.groq.com/keys

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }

OPENCLAW_CONFIG="$HOME/.openclaw/openclaw.json"

# ── Preflight ────────────────────────────────────────────────────────────────
[[ ! -f "$OPENCLAW_CONFIG" ]] && error "OpenClaw config not found. Run install-openclaw.sh first."
command -v node >/dev/null 2>&1 || error "Node.js not found."

# ── 1. Get Groq API key ─────────────────────────────────────────────────────
if [[ -z "${GROQ_API_KEY:-}" ]]; then
    echo ""
    echo "════════════════════════════════════════════════════════════"
    echo "  Groq API Key (for voice memo transcription)"
    echo ""
    echo "  Get a free key at: https://console.groq.com/keys"
    echo "  Groq's Whisper transcription is free tier."
    echo "════════════════════════════════════════════════════════════"
    echo ""
    read -rp "  Enter your Groq API key: " GROQ_API_KEY
    [[ -z "$GROQ_API_KEY" ]] && error "No API key provided."
fi

# ── 2. Update OpenClaw config ───────────────────────────────────────────────
info "Updating OpenClaw config..."

# Use Node to safely merge JSON (no jq dependency)
node -e "
const fs = require('fs');
const configPath = '$OPENCLAW_CONFIG';
const config = JSON.parse(fs.readFileSync(configPath, 'utf8'));

// Set Groq API key in providers
if (!config.models) config.models = {};
if (!config.models.providers) config.models.providers = {};
config.models.providers.groq = {
  ...config.models.providers?.groq,
  apiKey: '$GROQ_API_KEY'
};

// Enable media pipeline
if (!config.tools) config.tools = {};
if (!config.tools.media) config.tools.media = {};

// Audio: Groq Whisper for voice memo transcription
config.tools.media.audio = {
  enabled: true,
  maxBytes: 20971520,  // 20 MB
  models: [
    { provider: 'groq', model: 'whisper-large-v3-turbo' }
  ]
};

// Image: uses existing Anthropic/Claude API (no extra key needed)
config.tools.media.image = {
  enabled: true,
  maxBytes: 10485760  // 10 MB
};

// Bump Telegram media size limit to match
if (!config.channels) config.channels = {};
if (!config.channels.telegram) config.channels.telegram = {};
config.channels.telegram.mediaMaxMb = 20;

fs.writeFileSync(configPath, JSON.stringify(config, null, 2) + '\n');
console.log('Config updated successfully.');
"

# ── 3. Set env var for the session + persist it ──────────────────────────────
export GROQ_API_KEY
if ! grep -q 'GROQ_API_KEY' "$HOME/.bashrc" 2>/dev/null; then
    echo "export GROQ_API_KEY='$GROQ_API_KEY'" >> "$HOME/.bashrc"
    info "GROQ_API_KEY added to ~/.bashrc"
fi

# ── 4. Restart OpenClaw to pick up changes ───────────────────────────────────
info "Restarting OpenClaw..."
if systemctl --user is-active openclaw &>/dev/null; then
    systemctl --user restart openclaw
    info "OpenClaw restarted."
else
    warn "OpenClaw service not running. Start it with: systemctl --user start openclaw"
fi

# ── Summary ──────────────────────────────────────────────────────────────────
echo ""
echo "════════════════════════════════════════════════════════════"
info "Media pipeline configured!"
echo ""
echo "  Voice memos:  Groq Whisper (free tier)"
echo "                whisper-large-v3-turbo"
echo "                Max: 20 MB (~20 min of audio)"
echo ""
echo "  Images:       Claude vision (via Anthropic API)"
echo "                Max: 10 MB"
echo ""
echo "  Telegram:     mediaMaxMb bumped to 20 MB"
echo ""
echo "  Test it:"
echo "    1. Send a voice memo to your bot in Telegram"
echo "    2. Send a photo to your bot"
echo "    3. Check logs: journalctl --user -u openclaw -f"
echo "════════════════════════════════════════════════════════════"
