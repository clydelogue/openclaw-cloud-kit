#!/usr/bin/env bash
# setup-workspace-sync.sh — Pull workspace config files from ccl-bot repo
# Run as the 'deploy' user on the server
#
# Syncs AGENTS.md, SOUL.md, TOOLS.md, etc. from GitHub to the server workspace.
# One-way pull only — server never pushes config changes back.
#
# Prerequisites:
#   - SSH key already configured for GitHub (done by setup-vault-sync.sh)
#   - ccl-bot repo accessible via the deploy key
#
# Usage: bash setup-workspace-sync.sh <github-repo-url>
# Example: bash setup-workspace-sync.sh git@github.com:YOUR_GITHUB_USER/ccl-bot.git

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

REPO_DIR="$HOME/.openclaw/ccl-bot"
WORKSPACE_DIR="$HOME/.openclaw/workspace"
SYNC_SCRIPT="$HOME/.local/bin/workspace-sync.sh"
SYNC_LOG="$HOME/.openclaw/workspace-sync.log"

# Files to sync from repo workspace/ to server workspace/
SYNC_FILES=(
    AGENTS.md
    SOUL.md
    TOOLS.md
    USER.md
    IDENTITY.md
    HEARTBEAT.md
    VOICE-RULES.md
)

# Files that should be read-only after sync
READONLY_FILES=(
    AGENTS.md
)

# ── 1. Verify SSH key exists ─────────────────────────────────────────────────
if [[ ! -f "$HOME/.ssh/id_ed25519" ]]; then
    error "No SSH key found. Run setup-vault-sync.sh first, or generate a key."
fi

# Ensure GitHub is in known_hosts
ssh-keyscan -t ed25519 github.com >> "$HOME/.ssh/known_hosts" 2>/dev/null || true

# ── 2. Clone ccl-bot repo ────────────────────────────────────────────────────
if [[ -d "$REPO_DIR/.git" ]]; then
    info "ccl-bot repo already cloned at $REPO_DIR"
else
    info "Cloning ccl-bot repo..."
    mkdir -p "$(dirname "$REPO_DIR")"
    git clone "$REPO_URL" "$REPO_DIR"
    info "Cloned to $REPO_DIR"
fi

# ── 3. Create sync script ───────────────────────────────────────────────────
info "Creating workspace sync script..."
mkdir -p "$(dirname "$SYNC_SCRIPT")"

# Write the file list into the sync script
SYNC_FILES_STR=$(printf '    "%s"\n' "${SYNC_FILES[@]}")
READONLY_FILES_STR=$(printf '    "%s"\n' "${READONLY_FILES[@]}")

cat > "$SYNC_SCRIPT" <<SYNCEOF
#!/usr/bin/env bash
# workspace-sync.sh — Pull workspace config files from ccl-bot repo
# Called by cron every 5 minutes. One-way: GitHub → server only.

set -euo pipefail

REPO_DIR="$REPO_DIR"
WORKSPACE_DIR="$WORKSPACE_DIR"
LOG="$SYNC_LOG"

SYNC_FILES=(
$SYNC_FILES_STR
)

READONLY_FILES=(
$READONLY_FILES_STR
)

log() { echo "[\$(date '+%Y-%m-%d %H:%M:%S')] \$*" >> "\$LOG"; }

cd "\$REPO_DIR" || { log "ERROR: ccl-bot repo not found"; exit 1; }

# Pull latest from GitHub
if ! git pull --rebase 2>>"\$LOG"; then
    log "ERROR: pull failed, attempting reset"
    git rebase --abort 2>/dev/null || true
    git reset --hard origin/main 2>>"\$LOG" || {
        log "ERROR: pull completely failed"
        exit 1
    }
fi

# Copy config files to workspace
UPDATED=0
for file in "\${SYNC_FILES[@]}"; do
    SRC="\$REPO_DIR/workspace/\$file"
    DST="\$WORKSPACE_DIR/\$file"

    [[ ! -f "\$SRC" ]] && continue

    # Skip if identical
    if [[ -f "\$DST" ]] && cmp -s "\$SRC" "\$DST"; then
        continue
    fi

    # Make writable if read-only, then copy
    [[ -f "\$DST" ]] && chmod 644 "\$DST" 2>/dev/null || true
    cp "\$SRC" "\$DST"
    log "Updated \$file"
    UPDATED=\$((UPDATED + 1))
done

# Restore read-only permissions
for file in "\${READONLY_FILES[@]}"; do
    DST="\$WORKSPACE_DIR/\$file"
    [[ -f "\$DST" ]] && chmod 444 "\$DST"
done

if [[ \$UPDATED -gt 0 ]]; then
    log "Sync complete: \$UPDATED file(s) updated"
else
    log "Sync complete: no changes"
fi
SYNCEOF

chmod +x "$SYNC_SCRIPT"

# ── 4. Set up cron job ──────────────────────────────────────────────────────
info "Setting up cron sync (every 5 minutes)..."

CRON_LINE="*/5 * * * * $SYNC_SCRIPT"

# Add cron job if not already present
(crontab -l 2>/dev/null || true) | grep -v "workspace-sync.sh" | { cat; echo "$CRON_LINE"; } | crontab -

info "Cron job installed."

# ── 5. Initial sync ─────────────────────────────────────────────────────────
info "Running initial sync..."
bash "$SYNC_SCRIPT" && info "Initial sync successful." || warn "Initial sync had issues. Check $SYNC_LOG"

# ── Summary ──────────────────────────────────────────────────────────────────
echo ""
echo "════════════════════════════════════════════════════════════"
info "Workspace sync configured!"
echo ""
echo "  Source:     $REPO_DIR/workspace/"
echo "  Target:     $WORKSPACE_DIR/"
echo "  Sync:       Every 5 minutes via cron (one-way pull)"
echo "  Log:        $SYNC_LOG"
echo "  Script:     $SYNC_SCRIPT"
echo ""
echo "  Files synced:"
for f in "${SYNC_FILES[@]}"; do
    echo "    - $f"
done
echo ""
echo "  Read-only after sync:"
for f in "${READONLY_FILES[@]}"; do
    echo "    - $f"
done
echo ""
echo "  Manual sync:  bash $SYNC_SCRIPT"
echo "  View log:     tail -20 $SYNC_LOG"
echo ""
echo "  Workflow: edit on Mac → git push → server picks up in ≤5 min"
echo "════════════════════════════════════════════════════════════"
