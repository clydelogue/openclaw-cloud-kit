#!/usr/bin/env bash
# run.sh — Orchestrate the email intelligence pipeline
#
# Stages:
#   1. Fetch new emails from Gmail (incremental)
#   2. Run 4-stage pipeline (Triage → Extract → Cluster → Card)
#   3. File emails in Gmail (archive noise, label carded)
#   4. Build dashboard HTML
#   5. Send Telegram notification
#
# Usage:
#   bash run.sh                    # normal run (incremental)
#   bash run.sh --dry-run          # filing dry-run
#   bash run.sh --count 500        # fetch up to 500 emails
#   bash run.sh --print-only       # don't send Telegram, just print

set -euo pipefail
cd "$(dirname "$0")"

# Use venv python if available, else system python3
if [ -f .venv/bin/python3 ]; then
    PYTHON=".venv/bin/python3"
else
    PYTHON="python3"
fi

LOG_FILE="data/run.log"
mkdir -p data/processed output

# Parse args — pass through to sub-scripts
COUNT="${EMAIL_INTEL_COUNT:-200}"
DRY_RUN_FLAG=""
PRINT_ONLY_FLAG=""
DASHBOARD_URL="${DASHBOARD_URL:-}"

for arg in "$@"; do
    case "$arg" in
        --dry-run)     DRY_RUN_FLAG="--dry-run" ;;
        --no-dry-run)  DRY_RUN_FLAG="--no-dry-run" ;;
        --print-only)  PRINT_ONLY_FLAG="--print-only" ;;
        --count=*)     COUNT="${arg#*=}" ;;
        *)             ;;
    esac
done

echo "═══════════════════════════════════════════════════════════"
echo "  Email Intelligence Pipeline — $(date '+%Y-%m-%d %H:%M:%S')"
echo "═══════════════════════════════════════════════════════════"
echo ""

# ── 1. Fetch new emails ──────────────────────────────────────
echo "▶ Stage: Fetch emails"
if ! $PYTHON fetch_emails.py \
    --state-file data/state.json \
    --count "$COUNT" \
    2>&1 | tee -a "$LOG_FILE"; then
    echo "⚠️  Fetch failed. Aborting pipeline."
    exit 1
fi

# Check if there are emails to process
if [ ! -f data/emails.json ] || [ "$($PYTHON -c "import json; print(len(json.load(open('data/emails.json'))))")" = "0" ]; then
    echo ""
    echo "📬 No new emails. Done."
    exit 0
fi

echo ""

# ── 2. Run pipeline ──────────────────────────────────────────
echo "▶ Stage: Pipeline"
if ! $PYTHON pipeline.py \
    --input data/emails.json \
    --output data/processed/ \
    2>&1 | tee -a "$LOG_FILE"; then
    echo "⚠️  Pipeline failed."
    # Still try to notify about the error
    echo "Pipeline error at $(date '+%H:%M')" > data/last_digest.txt
fi

echo ""

# ── 3. File emails ───────────────────────────────────────────
echo "▶ Stage: File emails"
if [ -f data/processed/01_triage.json ] && [ -f data/processed/04_cards.json ]; then
    $PYTHON file_emails.py \
        --triage data/processed/01_triage.json \
        --cards data/processed/04_cards.json \
        --emails data/emails.json \
        $DRY_RUN_FLAG \
        2>&1 | tee -a "$LOG_FILE" || echo "⚠️  Filing had errors (non-fatal)"
else
    echo "  Skipping filing — pipeline output not found"
fi

echo ""

# ── 4. Build dashboard ───────────────────────────────────────
echo "▶ Stage: Build dashboard"
$PYTHON build_dashboard.py 2>&1 | tee -a "$LOG_FILE" || echo "⚠️  Dashboard build failed (non-fatal)"

echo ""

# ── 5. Send Telegram notification ────────────────────────────
echo "▶ Stage: Notify"
NOTIFY_ARGS=""
[ -n "$DASHBOARD_URL" ] && NOTIFY_ARGS="--dashboard-url $DASHBOARD_URL"
[ -n "$PRINT_ONLY_FLAG" ] && NOTIFY_ARGS="$NOTIFY_ARGS --print-only"

$PYTHON notify.py $NOTIFY_ARGS 2>&1 | tee -a "$LOG_FILE" || echo "⚠️  Notification failed (non-fatal)"

echo ""
echo "═══════════════════════════════════════════════════════════"
echo "  Done — $(date '+%Y-%m-%d %H:%M:%S')"
echo "═══════════════════════════════════════════════════════════"
