"""Fetch emails from Gmail API and save as raw JSON.

Supports incremental fetching via --state-file (only fetches emails newer than last run).
Uses gmail.modify scope (read + label changes, no send/delete).
"""

import argparse
import base64
import datetime
import json
import os
import re
import sys
import time
from pathlib import Path

from dotenv import load_dotenv
from google.auth.transport.requests import Request
from google.oauth2.credentials import Credentials
from google_auth_oauthlib.flow import InstalledAppFlow
from googleapiclient.discovery import build

load_dotenv(override=True)

# gmail.modify: read + label changes. Cannot send or delete.
SCOPES = ["https://www.googleapis.com/auth/gmail.modify"]

BASE_DIR = Path(__file__).parent
TOKEN_PATH = BASE_DIR / "token.json"
DATA_DIR = BASE_DIR / "data"


def get_gmail_service():
    """Authenticate and return Gmail API service."""
    creds = None
    creds_path = os.getenv("GMAIL_CREDENTIALS_PATH", str(BASE_DIR / "credentials.json"))

    if TOKEN_PATH.exists():
        creds = Credentials.from_authorized_user_file(str(TOKEN_PATH), SCOPES)

    if not creds or not creds.valid:
        if creds and creds.expired and creds.refresh_token:
            creds.refresh(Request())
        else:
            if not Path(creds_path).exists():
                print(f"Error: {creds_path} not found.")
                print("Download OAuth credentials from Google Cloud Console.")
                sys.exit(1)
            flow = InstalledAppFlow.from_client_secrets_file(creds_path, SCOPES)
            creds = flow.run_local_server(port=8080, open_browser=False)
        TOKEN_PATH.write_text(creds.to_json())

    return build("gmail", "v1", credentials=creds)


def decode_body(payload):
    """Recursively extract plain text body from email payload."""
    if payload.get("mimeType") == "text/plain" and payload.get("body", {}).get("data"):
        return base64.urlsafe_b64decode(payload["body"]["data"]).decode("utf-8", errors="replace")

    parts = payload.get("parts", [])
    for part in parts:
        text = decode_body(part)
        if text:
            return text
    return ""


def extract_header(headers, name):
    """Get a header value by name."""
    for h in headers:
        if h["name"].lower() == name.lower():
            return h["value"]
    return None


def extract_email_address(header_value):
    """Extract bare email address from a header like 'Name <email@example.com>'."""
    if not header_value:
        return None
    match = re.search(r'<([^>]+)>', header_value)
    if match:
        return match.group(1).lower()
    if "@" in header_value:
        return header_value.strip().lower()
    return None


def fetch_emails(service, count=200, query=None):
    """Fetch emails and return structured list."""
    emails = []
    page_token = None
    fetched = 0

    while fetched < count:
        batch_size = min(100, count - fetched)
        params = {"userId": "me", "maxResults": batch_size}
        if query:
            params["q"] = query
        if page_token:
            params["pageToken"] = page_token

        results = service.users().messages().list(**params).execute()
        messages = results.get("messages", [])
        if not messages:
            break

        for msg_ref in messages:
            if fetched >= count:
                break
            msg = service.users().messages().get(userId="me", id=msg_ref["id"], format="full").execute()
            headers = msg.get("payload", {}).get("headers", [])

            email_data = {
                "id": msg["id"],
                "thread_id": msg.get("threadId"),
                "from": extract_header(headers, "From"),
                "to": extract_header(headers, "To"),
                "subject": extract_header(headers, "Subject"),
                "date": extract_header(headers, "Date"),
                "message_id": extract_header(headers, "Message-ID"),
                "in_reply_to": extract_header(headers, "In-Reply-To"),
                "references": extract_header(headers, "References"),
                "body": decode_body(msg.get("payload", {})),
                "snippet": msg.get("snippet", ""),
                "label_ids": msg.get("labelIds", []),
            }
            emails.append(email_data)
            fetched += 1
            if fetched % 25 == 0:
                print(f"  Fetched {fetched}/{count} emails...")

        page_token = results.get("nextPageToken")
        if not page_token:
            break

    return emails


def fetch_sent_contacts(service, days=28):
    """Fetch unique email addresses from sent mail in the last N days."""
    after_date = (datetime.datetime.now() - datetime.timedelta(days=days)).strftime("%Y/%m/%d")
    query = f"in:sent after:{after_date}"

    contacts = set()
    page_token = None
    fetched = 0

    print(f"  Scanning sent mail (last {days} days)...")
    while True:
        params = {"userId": "me", "maxResults": 100, "q": query}
        if page_token:
            params["pageToken"] = page_token

        results = service.users().messages().list(**params).execute()
        messages = results.get("messages", [])
        if not messages:
            break

        for msg_ref in messages:
            msg = service.users().messages().get(
                userId="me", id=msg_ref["id"], format="metadata",
                metadataHeaders=["To", "Cc"]
            ).execute()
            headers = msg.get("payload", {}).get("headers", [])
            for h in headers:
                if h["name"].lower() in ("to", "cc"):
                    for addr in h["value"].split(","):
                        email = extract_email_address(addr.strip())
                        if email:
                            contacts.add(email)
            fetched += 1

        page_token = results.get("nextPageToken")
        if not page_token:
            break

    print(f"  Found {len(contacts)} unique contacts from {fetched} sent emails")
    return sorted(contacts)


def load_state(state_file):
    """Load the last-fetched timestamp from state file."""
    if state_file and Path(state_file).exists():
        state = json.loads(Path(state_file).read_text())
        return state.get("last_fetch_ts")
    return None


def save_state(state_file, fetch_ts):
    """Save the fetch timestamp to state file."""
    if not state_file:
        return
    state_path = Path(state_file)
    # Load existing state and merge
    state = {}
    if state_path.exists():
        state = json.loads(state_path.read_text())
    state["last_fetch_ts"] = fetch_ts
    state["last_fetch_iso"] = datetime.datetime.fromtimestamp(fetch_ts).isoformat()
    state_path.write_text(json.dumps(state, indent=2))
    print(f"  State saved → {state_path}")


def main():
    parser = argparse.ArgumentParser(description="Fetch emails from Gmail")
    parser.add_argument("--count", type=int, default=200, help="Max emails to fetch (default: 200)")
    parser.add_argument("--query", type=str, default=None, help="Gmail search query")
    parser.add_argument("--output", type=str, default=None, help="Output file path")
    parser.add_argument("--since", type=str, default=None,
                        help="Only fetch emails after this timestamp (epoch seconds or ISO date)")
    parser.add_argument("--state-file", type=str, default=None,
                        help="State file for incremental fetching (reads/writes last_fetch_ts)")
    parser.add_argument("--sent-days", type=int, default=28,
                        help="Days to look back for sent contacts (default: 28)")
    parser.add_argument("--auth-only", action="store_true",
                        help="Only authenticate (create/refresh token), don't fetch emails")
    args = parser.parse_args()

    DATA_DIR.mkdir(parents=True, exist_ok=True)
    output_path = Path(args.output) if args.output else DATA_DIR / "emails.json"

    print("Authenticating with Gmail...")
    service = get_gmail_service()

    if args.auth_only:
        print("Authentication successful. Token saved.")
        return

    # Determine --since: explicit flag > state file > None
    since_ts = None
    if args.since:
        try:
            since_ts = int(args.since)
        except ValueError:
            # Try parsing as ISO date
            since_ts = int(datetime.datetime.fromisoformat(args.since).timestamp())
    elif args.state_file:
        last_ts = load_state(args.state_file)
        if last_ts:
            since_ts = int(last_ts)
            print(f"  Resuming from state: after {datetime.datetime.fromtimestamp(since_ts).isoformat()}")

    # Build Gmail query
    query_parts = []
    if since_ts:
        query_parts.append(f"after:{since_ts}")
    if args.query:
        query_parts.append(args.query)
    query = " ".join(query_parts) if query_parts else None

    # Record fetch start time (before fetching so we don't miss emails arriving during fetch)
    fetch_start_ts = int(time.time())

    # Build known contacts list from sent mail
    print("Building known contacts list...")
    contacts = fetch_sent_contacts(service, days=args.sent_days)
    contacts_path = DATA_DIR / "known_contacts.json"
    contacts_path.write_text(json.dumps(contacts, indent=2))
    print(f"  Saved → {contacts_path}")

    print(f"\nFetching up to {args.count} emails{f' (after {datetime.datetime.fromtimestamp(since_ts).isoformat()})' if since_ts else ''}...")
    emails = fetch_emails(service, count=args.count, query=query)

    if not emails:
        print("No new emails found.")
        # Still save state so we don't re-fetch next time
        if args.state_file:
            save_state(args.state_file, fetch_start_ts)
        return

    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(json.dumps(emails, indent=2, default=str))
    print(f"Done. Saved {len(emails)} emails to {output_path}")

    # Update state file
    if args.state_file:
        save_state(args.state_file, fetch_start_ts)


if __name__ == "__main__":
    main()
