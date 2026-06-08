"""File processed emails in Gmail — archive noise, label carded emails.

Uses gmail.modify scope: can add/remove labels. Cannot send or delete.

Filing rules:
  - skip=true  → remove INBOX label (archive)
  - skip=false, in a card → remove INBOX, add Email-Intel/Carded
  - skip=false, not in a card → leave in INBOX (needs human eyes)

Safety:
  - --dry-run is DEFAULT for the first 3 runs (auto-tracked in state.json)
  - Every filing action is logged to data/filing_log.json
  - gmail.modify scope physically cannot delete or send emails
"""

import argparse
import json
import os
import sys
import time
from datetime import datetime
from pathlib import Path

from dotenv import load_dotenv
from google.auth.transport.requests import Request
from google.oauth2.credentials import Credentials
from googleapiclient.discovery import build

load_dotenv(override=True)

BASE_DIR = Path(__file__).parent
TOKEN_PATH = BASE_DIR / "token.json"
STATE_PATH = BASE_DIR / "data" / "state.json"
FILING_LOG_PATH = BASE_DIR / "data" / "filing_log.json"

SCOPES = ["https://www.googleapis.com/auth/gmail.modify"]

# Label names
PARENT_LABEL = "Email-Intel"
CARDED_LABEL = "Email-Intel/Carded"

# Auto dry-run for first N runs
AUTO_DRY_RUN_COUNT = 3


def get_gmail_service():
    """Authenticate and return Gmail API service."""
    creds = None
    if TOKEN_PATH.exists():
        creds = Credentials.from_authorized_user_file(str(TOKEN_PATH), SCOPES)

    if not creds or not creds.valid:
        if creds and creds.expired and creds.refresh_token:
            creds.refresh(Request())
        else:
            print("Error: No valid token. Run fetch_emails.py --auth-only first.")
            sys.exit(1)

    return build("gmail", "v1", credentials=creds)


def ensure_labels(service):
    """Create Email-Intel labels if they don't exist. Returns label ID map."""
    existing = service.users().labels().list(userId="me").execute()
    label_map = {l["name"]: l["id"] for l in existing.get("labels", [])}

    for label_name in [PARENT_LABEL, CARDED_LABEL]:
        if label_name not in label_map:
            # Determine parent label ID for nested labels
            body = {
                "name": label_name,
                "labelListVisibility": "labelShow",
                "messageListVisibility": "show",
            }
            result = service.users().labels().create(userId="me", body=body).execute()
            label_map[label_name] = result["id"]
            print(f"  Created label: {label_name} ({result['id']})")
        else:
            print(f"  Label exists: {label_name} ({label_map[label_name]})")

    return label_map


def load_filing_state():
    """Load filing run count from state file."""
    if STATE_PATH.exists():
        state = json.loads(STATE_PATH.read_text())
        return state.get("filing_run_count", 0)
    return 0


def save_filing_state(run_count):
    """Update filing run count in state file."""
    state = {}
    if STATE_PATH.exists():
        state = json.loads(STATE_PATH.read_text())
    state["filing_run_count"] = run_count
    STATE_PATH.write_text(json.dumps(state, indent=2))


def main():
    parser = argparse.ArgumentParser(description="File processed emails in Gmail")
    parser.add_argument("--triage", type=str, required=True, help="Path to 01_triage.json")
    parser.add_argument("--cards", type=str, required=True, help="Path to 04_cards.json")
    parser.add_argument("--emails", type=str, required=True, help="Path to emails.json")
    parser.add_argument("--dry-run", action="store_true", default=None,
                        help="Show what would be filed without doing it (default for first 3 runs)")
    parser.add_argument("--no-dry-run", action="store_true",
                        help="Force filing even within auto-dry-run period")
    args = parser.parse_args()

    # Load data
    triage = json.loads(Path(args.triage).read_text())
    cards = json.loads(Path(args.cards).read_text())
    emails = json.loads(Path(args.emails).read_text())

    # Build set of email IDs that appear in cards
    carded_email_ids = set()
    for card in cards:
        card_data = card.get("card", {})
        # Cards reference email IDs via the source situation/group
        for email_id in card.get("_source_email_ids", []):
            carded_email_ids.add(email_id)

    # Also check cluster data for email IDs in situations/groups
    cluster_path = Path(args.cards).parent / "03_cluster.json"
    if cluster_path.exists():
        clusters = json.loads(cluster_path.read_text())
        for sit in clusters.get("situations", []):
            for eid in sit.get("email_ids", []):
                carded_email_ids.add(eid)
        for grp in clusters.get("standalone_groups", []):
            for eid in grp.get("email_ids", []):
                carded_email_ids.add(eid)

    # Determine dry-run mode
    run_count = load_filing_state()
    is_dry_run = args.dry_run
    if is_dry_run is None and not args.no_dry_run:
        # Auto dry-run for first N runs
        if run_count < AUTO_DRY_RUN_COUNT:
            is_dry_run = True
            print(f"⚠️  Auto dry-run mode (run {run_count + 1}/{AUTO_DRY_RUN_COUNT}). Use --no-dry-run to force filing.")
        else:
            is_dry_run = False
    elif args.no_dry_run:
        is_dry_run = False

    # Classify emails
    to_archive = []    # skip=true → remove INBOX
    to_label = []      # skip=false, in a card → remove INBOX, add Carded label
    to_leave = []      # skip=false, not in a card → leave in INBOX

    for email in emails:
        eid = email["id"]
        t = triage.get(eid, {})

        if t.get("skip"):
            to_archive.append(eid)
        elif eid in carded_email_ids:
            to_label.append(eid)
        else:
            to_leave.append(eid)

    print(f"\nFiling plan:")
    print(f"  📁 Archive (noise):     {len(to_archive)} emails → remove from inbox")
    print(f"  🏷️  Label (carded):      {len(to_label)} emails → Email-Intel/Carded")
    print(f"  📬 Leave in inbox:      {len(to_leave)} emails → needs human eyes")

    if is_dry_run:
        print(f"\n🔍 DRY RUN — no changes made.")
        if to_archive:
            print(f"\n  Would archive ({len(to_archive)}):")
            for eid in to_archive[:10]:
                email = next((e for e in emails if e["id"] == eid), {})
                print(f"    • {(email.get('subject') or '(no subject)')[:60]}")
            if len(to_archive) > 10:
                print(f"    ... and {len(to_archive) - 10} more")

        if to_label:
            print(f"\n  Would label as Email-Intel/Carded ({len(to_label)}):")
            for eid in to_label[:10]:
                email = next((e for e in emails if e["id"] == eid), {})
                print(f"    • {(email.get('subject') or '(no subject)')[:60]}")

        if to_leave:
            print(f"\n  Would leave in inbox ({len(to_leave)}):")
            for eid in to_leave[:10]:
                email = next((e for e in emails if e["id"] == eid), {})
                print(f"    • {(email.get('subject') or '(no subject)')[:60]}")

        # Save filing log even in dry-run
        log_entry = {
            "timestamp": datetime.now().isoformat(),
            "dry_run": True,
            "archived": len(to_archive),
            "labeled": len(to_label),
            "left": len(to_leave),
        }
        _append_filing_log(log_entry)
        save_filing_state(run_count + 1)
        return

    # Actually file emails
    print(f"\n📁 Filing emails...")
    service = get_gmail_service()
    label_map = ensure_labels(service)
    carded_label_id = label_map[CARDED_LABEL]

    filed = 0
    errors = 0

    # Archive noise (batch modify — remove INBOX label)
    if to_archive:
        print(f"  Archiving {len(to_archive)} noise emails...")
        for batch_start in range(0, len(to_archive), 100):
            batch = to_archive[batch_start:batch_start + 100]
            try:
                service.users().messages().batchModify(
                    userId="me",
                    body={
                        "ids": batch,
                        "removeLabelIds": ["INBOX"],
                    }
                ).execute()
                filed += len(batch)
            except Exception as e:
                print(f"  ⚠️  Batch archive error: {e}")
                errors += len(batch)

    # Label carded emails (batch modify — remove INBOX, add Carded)
    if to_label:
        print(f"  Labeling {len(to_label)} carded emails...")
        for batch_start in range(0, len(to_label), 100):
            batch = to_label[batch_start:batch_start + 100]
            try:
                service.users().messages().batchModify(
                    userId="me",
                    body={
                        "ids": batch,
                        "removeLabelIds": ["INBOX"],
                        "addLabelIds": [carded_label_id],
                    }
                ).execute()
                filed += len(batch)
            except Exception as e:
                print(f"  ⚠️  Batch label error: {e}")
                errors += len(batch)

    print(f"\n  ✓ Filed {filed} emails ({len(to_archive)} archived, {len(to_label)} labeled), {errors} errors")
    print(f"  📬 {len(to_leave)} emails left in inbox")

    # Log filing action
    log_entry = {
        "timestamp": datetime.now().isoformat(),
        "dry_run": False,
        "archived": len(to_archive),
        "labeled": len(to_label),
        "left": len(to_leave),
        "filed": filed,
        "errors": errors,
    }
    _append_filing_log(log_entry)
    save_filing_state(run_count + 1)


def _append_filing_log(entry):
    """Append a filing log entry to the log file."""
    log = []
    if FILING_LOG_PATH.exists():
        log = json.loads(FILING_LOG_PATH.read_text())
    log.append(entry)
    FILING_LOG_PATH.parent.mkdir(parents=True, exist_ok=True)
    FILING_LOG_PATH.write_text(json.dumps(log, indent=2))


if __name__ == "__main__":
    main()
