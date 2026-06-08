"""Format pipeline results as Telegram message and send via Bot API.

Reads card_summary.json and filing_log.json to compose a digest message.
Sends via Telegram Bot API (requires TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID env vars).
"""

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path

from dotenv import load_dotenv

load_dotenv(override=True)

BASE_DIR = Path(__file__).parent
DATA_DIR = BASE_DIR / "data"
PROCESSED_DIR = DATA_DIR / "processed"


def load_card_summary():
    """Load the card summary from pipeline output."""
    path = PROCESSED_DIR / "card_summary.json"
    if not path.exists():
        return []
    return json.loads(path.read_text())


def load_filing_stats():
    """Load the most recent filing log entry."""
    path = DATA_DIR / "filing_log.json"
    if not path.exists():
        return None
    log = json.loads(path.read_text())
    return log[-1] if log else None


def load_triage_stats():
    """Load triage stats for the summary line."""
    path = PROCESSED_DIR / "01_triage.json"
    if not path.exists():
        return 0, 0
    triage = json.loads(path.read_text())
    total = len(triage)
    skipped = sum(1 for t in triage.values() if t.get("skip"))
    return total, skipped


def format_telegram_message(cards, filing, total_emails, skipped, dashboard_url=None):
    """Format cards into a Telegram-friendly digest message."""
    kept = total_emails - skipped

    # Group cards by priority
    action_needed = [c for c in cards if c.get("priority") in ("urgent", "action_needed")]
    monitor = [c for c in cards if c.get("priority") == "monitor"]
    fyi = [c for c in cards if c.get("priority") in ("fyi", "low", None)]

    lines = []
    lines.append(f"📬 Email Briefing ({len(cards)} cards from {total_emails} emails)")
    lines.append("")

    if action_needed:
        lines.append(f"🔴 ACTION NEEDED ({len(action_needed)})")
        for c in action_needed:
            one_liner = c.get("one_liner", "")
            lines.append(f"• {c['title']}" + (f" — {one_liner}" if one_liner else ""))
        lines.append("")

    if monitor:
        lines.append(f"📋 MONITOR ({len(monitor)})")
        for c in monitor:
            one_liner = c.get("one_liner", "")
            lines.append(f"• {c['title']}" + (f" — {one_liner}" if one_liner else ""))
        lines.append("")

    if fyi:
        lines.append(f"ℹ️ FYI ({len(fyi)})")
        for c in fyi:
            one_liner = c.get("one_liner", "")
            lines.append(f"• {c['title']}" + (f" — {one_liner}" if one_liner else ""))
        lines.append("")

    # Filing stats
    if filing:
        if filing.get("dry_run"):
            lines.append(f"🔍 Filing dry-run: would archive {filing.get('archived', 0)}, label {filing.get('labeled', 0)}")
        else:
            lines.append(f"📁 Filed: {filing.get('archived', 0)} archived, {filing.get('labeled', 0)} labeled")
        lines.append(f"📬 {filing.get('left', 0)} left in inbox")

    if dashboard_url:
        lines.append("")
        lines.append(f"🔗 Dashboard: {dashboard_url}")

    return "\n".join(lines)


def send_telegram(message, bot_token, chat_id):
    """Send a message via Telegram Bot API."""
    import urllib.request
    import urllib.parse

    url = f"https://api.telegram.org/bot{bot_token}/sendMessage"
    data = urllib.parse.urlencode({
        "chat_id": chat_id,
        "text": message,
        "parse_mode": "HTML",
        "disable_web_page_preview": "true",
    }).encode()

    try:
        req = urllib.request.Request(url, data=data)
        with urllib.request.urlopen(req) as resp:
            result = json.loads(resp.read())
            if result.get("ok"):
                print(f"  ✓ Telegram message sent ({len(message)} chars)")
            else:
                print(f"  ⚠️  Telegram API error: {result}")
    except Exception as e:
        print(f"  ⚠️  Failed to send Telegram message: {e}")


def main():
    parser = argparse.ArgumentParser(description="Send pipeline results to Telegram")
    parser.add_argument("--dashboard-url", type=str, default=None,
                        help="URL to the dashboard (included in message)")
    parser.add_argument("--print-only", action="store_true",
                        help="Print the message without sending")
    args = parser.parse_args()

    # Load data
    cards = load_card_summary()
    filing = load_filing_stats()
    total_emails, skipped = load_triage_stats()

    if not cards and total_emails == 0:
        print("No pipeline results found. Nothing to send.")
        return

    # Format message
    message = format_telegram_message(
        cards, filing, total_emails, skipped,
        dashboard_url=args.dashboard_url
    )

    print(f"\n{'='*60}")
    print("Telegram Digest:")
    print(f"{'='*60}")
    print(message)
    print(f"{'='*60}\n")

    if args.print_only:
        print("(--print-only mode, not sending)")
        return

    # Get Telegram credentials
    bot_token = os.getenv("TELEGRAM_BOT_TOKEN")
    chat_id = os.getenv("TELEGRAM_CHAT_ID")

    if not bot_token or not chat_id:
        # Try reading from OpenClaw config
        openclaw_config = Path.home() / ".openclaw" / "openclaw.json"
        if openclaw_config.exists():
            config = json.loads(openclaw_config.read_text())
            channels = config.get("channels", {})
            for ch_name, ch_config in channels.items():
                if ch_config.get("type") == "telegram":
                    bot_token = bot_token or ch_config.get("token")
                    chat_id = chat_id or ch_config.get("chatId")
                    break

    if not bot_token or not chat_id:
        print("⚠️  No Telegram credentials found.")
        print("  Set TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID env vars,")
        print("  or configure Telegram in OpenClaw.")
        print("\n  Message saved but not sent.")
        # Save message to file as fallback
        (DATA_DIR / "last_digest.txt").write_text(message)
        return

    send_telegram(message, bot_token, chat_id)


if __name__ == "__main__":
    main()
