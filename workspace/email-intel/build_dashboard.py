"""Build the dashboard HTML by injecting pipeline data into the template."""

import json
from pathlib import Path

BASE_DIR = Path(__file__).parent
DATA_DIR = BASE_DIR / "data"
TEMPLATE = BASE_DIR / "templates" / "viewer.html"
OUTPUT_DIR = BASE_DIR / "output"


def main():
    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)

    # Load all data files
    processed = DATA_DIR / "processed"
    cards = json.loads((processed / "04_cards.json").read_text())
    clusters = json.loads((processed / "03_cluster.json").read_text())
    triage = json.loads((processed / "01_triage.json").read_text())
    emails = json.loads((DATA_DIR / "emails.json").read_text())

    # Slim down emails — only keep fields the viewer needs
    slim_emails = [
        {"id": e["id"], "from": e.get("from"), "subject": e.get("subject"), "date": e.get("date")}
        for e in emails
    ]

    # Load cost estimate if available
    cost_path = DATA_DIR / "processed" / "cost_estimate.json"
    cost = json.loads(cost_path.read_text()) if cost_path.exists() else None

    # Load filing log if available
    filing_path = DATA_DIR / "filing_log.json"
    filing = json.loads(filing_path.read_text()) if filing_path.exists() else None

    # Read template
    html = TEMPLATE.read_text()

    # Replace data injection points
    html = html.replace("CARDS_JSON", json.dumps(cards))
    html = html.replace("CLUSTERS_JSON", json.dumps(clusters))
    html = html.replace("TRIAGE_JSON", json.dumps(triage))
    html = html.replace("EMAILS_JSON", json.dumps(slim_emails))
    html = html.replace("COST_JSON", json.dumps(cost))

    # Write output
    output = OUTPUT_DIR / "dashboard.html"
    output.write_text(html)
    print(f"Built → {output} ({len(html):,} bytes)")
    print(f"  Cards: {len(cards)}")
    print(f"  Clusters: {len(clusters.get('situations', []))} situations, {len(clusters.get('standalone_groups', []))} standalone")
    print(f"  Triage: {len(triage)} emails")


if __name__ == "__main__":
    main()
