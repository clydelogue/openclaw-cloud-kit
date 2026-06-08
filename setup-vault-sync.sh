#!/usr/bin/env bash
# setup-vault-sync.sh — Clone Obsidian vault and set up bidirectional Git sync
# Run as the 'deploy' user on the server
#
# Prerequisites:
#   - Git installed (done by server-setup.sh)
#   - SSH key or PAT for GitHub access
#   - Private GitHub repo with your Obsidian vault
#
# Usage: bash setup-vault-sync.sh <github-repo-url>
# Example: bash setup-vault-sync.sh git@github.com:YOUR_GITHUB_USER/YOUR_VAULT_REPO.git

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }

# ── Args ─────────────────────────────────────────────────────────────────────
REPO_URL="${1:-}"
[[ -z "$REPO_URL" ]] && error "Usage: $0 <github-repo-url>"

# Derive owner/repo from the URL (git@ or https) for accurate GitHub links
REPO_PATH=$(echo "$REPO_URL" | sed -E 's#(git@github.com:|https://github.com/)##; s#\.git$##')

VAULT_DIR="$HOME/.openclaw/workspace/vault"
SYNC_SCRIPT="$HOME/.local/bin/vault-sync.sh"
SYNC_LOG="$HOME/.openclaw/vault-sync.log"

# ── 1. SSH key for GitHub ────────────────────────────────────────────────────
if [[ ! -f "$HOME/.ssh/id_ed25519" ]]; then
    info "Generating SSH key for GitHub..."
    ssh-keygen -t ed25519 -C "openclaw-server" -f "$HOME/.ssh/id_ed25519" -N ""
    echo ""
    echo "════════════════════════════════════════════════════════════"
    echo "  Add this as a DEPLOY KEY on your vault repo (not a user SSH key):"
    echo "  Go to: github.com/$REPO_PATH/settings/keys"
    echo "  Click 'Add deploy key', check 'Allow write access'"
    echo ""
    echo "  (Deploy keys are repo-scoped — if compromised, only this repo is affected)"
    echo ""
    cat "$HOME/.ssh/id_ed25519.pub"
    echo ""
    echo "════════════════════════════════════════════════════════════"
    echo ""
    read -rp "Press Enter after adding the key to GitHub..."
fi

# Add GitHub to known_hosts
ssh-keyscan -t ed25519 github.com >> "$HOME/.ssh/known_hosts" 2>/dev/null || true

# ── 2. Clone vault ──────────────────────────────────────────────────────────
if [[ -d "$VAULT_DIR/.git" ]]; then
    info "Vault already cloned at $VAULT_DIR"
else
    info "Cloning vault..."
    mkdir -p "$(dirname "$VAULT_DIR")"
    git clone "$REPO_URL" "$VAULT_DIR"
    info "Vault cloned to $VAULT_DIR"
fi

# Configure git for commits from OpenClaw
cd "$VAULT_DIR"
git config user.name "OpenClaw"
git config user.email "openclaw@server"

# ── 3. Create sync script ───────────────────────────────────────────────────
info "Creating sync script..."
mkdir -p "$(dirname "$SYNC_SCRIPT")"

cat > "$SYNC_SCRIPT" <<'SYNCEOF'
#!/usr/bin/env bash
# vault-sync.sh — Pull remote changes, commit local changes, push
# Called by cron every 5 minutes

set -euo pipefail

VAULT_DIR="$HOME/.openclaw/workspace/vault"
LOG="$HOME/.openclaw/vault-sync.log"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG"; }

cd "$VAULT_DIR" || { log "ERROR: vault dir not found"; exit 1; }

# Pull remote changes (rebase to avoid merge commits)
if ! git pull --rebase --autostash 2>>"$LOG"; then
    log "ERROR: pull failed, attempting reset"
    git rebase --abort 2>/dev/null || true
    git pull --no-rebase --autostash 2>>"$LOG" || {
        log "ERROR: pull completely failed"
        exit 1
    }
fi

# Stage and commit any local changes
if [[ -n "$(git status --porcelain)" ]]; then
    git add -A
    git commit -m "sync: openclaw $(date '+%Y-%m-%d %H:%M')" --no-gpg-sign
    log "Committed local changes"
fi

# Push
if git push 2>>"$LOG"; then
    log "Sync complete"
else
    log "ERROR: push failed"
    exit 1
fi
SYNCEOF

chmod +x "$SYNC_SCRIPT"

# ── 4. Set up cron job ──────────────────────────────────────────────────────
info "Setting up cron sync (every 5 minutes)..."

CRON_LINE="*/5 * * * * $SYNC_SCRIPT"

# Add cron job if not already present
(crontab -l 2>/dev/null || true) | grep -v "vault-sync.sh" | { cat; echo "$CRON_LINE"; } | crontab -

info "Cron job installed."

# ── 5. Point OpenClaw workspace to vault ─────────────────────────────────────
OPENCLAW_CONFIG="$HOME/.openclaw/openclaw.json"

if [[ -f "$OPENCLAW_CONFIG" ]]; then
    info "OpenClaw config found. You may want to set workspace path."
    echo "  If not already configured, add to $OPENCLAW_CONFIG:"
    echo '  "workspace": { "path": "'"$VAULT_DIR"'" }'
else
    warn "OpenClaw config not found at $OPENCLAW_CONFIG."
    echo "  Run 'openclaw onboard' first, then update workspace path."
fi

# ── 6. Initial sync ─────────────────────────────────────────────────────────
info "Running initial sync..."
bash "$SYNC_SCRIPT" && info "Initial sync successful." || warn "Initial sync had issues. Check $SYNC_LOG"

# ── Summary ──────────────────────────────────────────────────────────────────
echo ""
echo "════════════════════════════════════════════════════════════"
info "Vault sync configured!"
echo ""
echo "  Vault:      $VAULT_DIR"
echo "  Sync:       Every 5 minutes via cron"
echo "  Log:        $SYNC_LOG"
echo "  Script:     $SYNC_SCRIPT"
echo ""
echo "  Manual sync:  bash $SYNC_SCRIPT"
echo "  View log:     tail -20 $SYNC_LOG"
echo "  Edit cron:    crontab -e"
echo ""
echo "  On your Mac, set up Obsidian Git plugin to pull"
echo "  from the same repo for bidirectional sync."
echo "════════════════════════════════════════════════════════════"
