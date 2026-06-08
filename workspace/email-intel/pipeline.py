"""Run the 4-stage email intelligence pipeline with async concurrency.

Stages:
  1. Triage  (Haiku)  — skip noise, keep actionable emails
  2. Extract (Sonnet) — pull entities, people, amounts, actions
  3. Cluster (Sonnet) — group into situations + standalone buckets
  4. Card    (Sonnet) — generate briefing cards

Outputs card_summary.json for Telegram notification alongside full pipeline results.
"""

import argparse
import asyncio
import json
import time
from pathlib import Path

import anthropic
from dotenv import load_dotenv

BASE_DIR = Path(__file__).parent

# Load .env from the email-intel directory (not cwd)
load_dotenv(BASE_DIR / ".env", override=True)
PROMPTS_DIR = BASE_DIR / "prompts"

# Model mapping per stage
STAGE_MODELS = {
    "triage": "claude-haiku-4-5-20251001",
    "extract": "claude-sonnet-4-5-20250929",
    "cluster": "claude-sonnet-4-5-20250929",
    "card": "claude-sonnet-4-5-20250929",
}

# Max concurrent API calls per stage
CONCURRENCY = 10


def load_prompt(filename):
    """Load and parse a prompt file, returning system and user prompt sections."""
    text = (PROMPTS_DIR / filename).read_text()
    system = ""
    user = ""
    sections = text.split("## ")
    for section in sections:
        if section.startswith("System Prompt"):
            system = section.split("\n", 1)[1].strip()
        elif section.startswith("User Prompt"):
            user = section.split("\n", 1)[1].strip()
    return system, user


def log(msg, flush=True):
    """Print with flush for real-time output."""
    print(msg, flush=flush)


async def call_claude_async(client, model, system_prompt, user_prompt, max_tokens=2048):
    """Call Anthropic async API and return parsed JSON + token usage."""
    start = time.time()
    try:
        response = await client.messages.create(
            model=model,
            max_tokens=max_tokens,
            system=system_prompt,
            messages=[{"role": "user", "content": user_prompt}],
        )
    except Exception as e:
        elapsed = time.time() - start
        return {"_error": str(e)}, {
            "input_tokens": 0,
            "output_tokens": 0,
            "model": model,
            "latency_seconds": round(elapsed, 3),
            "error": str(e),
        }
    elapsed = time.time() - start

    text = response.content[0].text.strip()
    # Strip markdown code fences if present
    if text.startswith("```"):
        text = text.split("\n", 1)[1]
        if text.endswith("```"):
            text = text[: text.rfind("```")]
        text = text.strip()

    try:
        parsed = json.loads(text)
    except json.JSONDecodeError:
        parsed = {"_raw": text, "_parse_error": True}

    usage = {
        "input_tokens": response.usage.input_tokens,
        "output_tokens": response.usage.output_tokens,
        "model": model,
        "latency_seconds": round(elapsed, 3),
    }
    return parsed, usage


def extract_email_address(header_value):
    """Extract bare email address from a header like 'Name <email@example.com>'."""
    import re
    if not header_value:
        return None
    match = re.search(r'<([^>]+)>', header_value)
    if match:
        return match.group(1).lower()
    if "@" in header_value:
        return header_value.strip().lower()
    return None


def fill_template(template, variables):
    """Replace {{var}} placeholders in a template string."""
    result = template
    for key, value in variables.items():
        result = result.replace("{{" + key + "}}", str(value) if value else "")
    return result


def normalize_cluster_result(raw):
    """Normalize cluster output to handle schema variations from the model."""
    situations = raw.get("situations", [])
    normalized_situations = []
    for sit in situations:
        email_ids = sit.get("email_ids", sit.get("emails", []))
        normalized_situations.append({
            **sit,
            "email_ids": email_ids,
            "title": sit.get("title") or sit.get("situation_name") or sit.get("name") or "?",
            "estimated_urgency": sit.get("estimated_urgency") or sit.get("priority") or sit.get("urgency") or "?",
            "situation_id": sit.get("situation_id") or sit.get("id") or f"situation-{len(normalized_situations)}",
        })

    standalone_groups = raw.get("standalone_groups", [])
    normalized_groups = []
    for grp in standalone_groups:
        email_ids = grp.get("email_ids", grp.get("emails", []))
        normalized_groups.append({
            **grp,
            "email_ids": email_ids,
            "group_id": grp.get("group_id") or grp.get("id") or f"group-{len(normalized_groups)}",
            "title": grp.get("title") or grp.get("name") or "?",
            "group_type": grp.get("group_type") or grp.get("type") or "other",
        })

    unclustered = raw.get("unclustered_email_ids", raw.get("singletons", []))
    return {
        "situations": normalized_situations,
        "standalone_groups": normalized_groups,
        "unclustered_email_ids": unclustered,
    }


class ProgressCounter:
    """Thread-safe progress counter for async tasks."""
    def __init__(self, total, stage_name):
        self.total = total
        self.done = 0
        self.stage_name = stage_name
        self.start = time.time()
        self.errors = 0

    def tick(self, label="", error=False):
        self.done += 1
        if error:
            self.errors += 1
        elapsed = time.time() - self.start
        avg = elapsed / self.done
        eta = avg * (self.total - self.done)
        err_str = f" ({self.errors} errors)" if self.errors else ""
        log(f"  [{self.done}/{self.total}] {label} | {avg:.1f}s avg (ETA: {eta:.0f}s){err_str}")


async def run_stage_parallel(client, items, process_fn, concurrency, progress):
    """Run a processing function over items with bounded concurrency."""
    semaphore = asyncio.Semaphore(concurrency)
    results = []

    async def process_one(item):
        async with semaphore:
            item_id, result, usage, label, is_err = await process_fn(client, item)
            results.append((item_id, result, usage))
            progress.tick(label, error=is_err)

    await asyncio.gather(*[process_one(item) for item in items])
    return results


async def main():
    parser = argparse.ArgumentParser(description="Run email intelligence pipeline")
    parser.add_argument("--input", type=str, required=True, help="Path to raw emails JSON")
    parser.add_argument("--output", type=str, required=True, help="Output directory")
    parser.add_argument("--limit", type=int, default=None, help="Limit number of emails to process")
    parser.add_argument("--concurrency", type=int, default=CONCURRENCY,
                        help=f"Max parallel API calls (default: {CONCURRENCY})")
    args = parser.parse_args()

    output_dir = Path(args.output)
    output_dir.mkdir(parents=True, exist_ok=True)
    concurrency = args.concurrency

    emails = json.loads(Path(args.input).read_text())
    if args.limit:
        emails = emails[: args.limit]

    # Load known contacts if available
    contacts_path = Path(args.input).parent / "known_contacts.json"
    known_contacts = set()
    if contacts_path.exists():
        known_contacts = set(json.loads(contacts_path.read_text()))
        log(f"Loaded {len(known_contacts)} known contacts from {contacts_path}")
    else:
        log("No known_contacts.json found — run fetch_emails.py to generate it")

    client = anthropic.AsyncAnthropic()
    all_usage = []
    pipeline_start = time.time()

    # ── Stage 1: Triage ──────────────────────────────────────
    log(f"\n{'='*60}")
    log(f"=== Stage 1: Triage ({len(emails)} emails) — {STAGE_MODELS['triage']} — {concurrency}x parallel")
    log(f"{'='*60}")

    triage_system, triage_user_template = load_prompt("01_triage.md")

    async def process_triage(client, email):
        user = fill_template(triage_user_template, {
            "from": email.get("from", ""),
            "to": email.get("to", ""),
            "subject": email.get("subject", ""),
            "date": email.get("date", ""),
            "body": (email.get("body", "") or "")[:3000],
        })
        result, usage = await call_claude_async(client, STAGE_MODELS["triage"], triage_system, user)
        cat = result.get("category", "?")
        urg = result.get("urgency", "?")
        skip = "SKIP" if result.get("skip") else "KEEP"
        subject = (email.get("subject") or "(no subject)")[:50]
        label = f"{subject} → {cat} | {urg} | {skip}"
        is_err = bool(result.get("_error") or result.get("_parse_error"))
        return email["id"], result, usage, label, is_err

    progress = ProgressCounter(len(emails), "triage")
    triage_raw = await run_stage_parallel(client, emails, process_triage, concurrency, progress)

    triage_results = {}
    for eid, result, usage in triage_raw:
        triage_results[eid] = result
        all_usage.append({"stage": "triage", "email_id": eid, **usage})

    skipped = sum(1 for r in triage_results.values() if r.get("skip"))
    errors = sum(1 for r in triage_results.values() if r.get("_error") or r.get("_parse_error"))
    log(f"\n  ✓ Stage 1 done in {time.time()-progress.start:.1f}s. {skipped}/{len(emails)} skipped ({100*skipped/len(emails):.0f}%), {errors} errors")

    # Known-contact override
    if known_contacts:
        overrides = 0
        for email in emails:
            eid = email["id"]
            result = triage_results.get(eid, {})
            if result.get("skip"):
                sender = extract_email_address(email.get("from", ""))
                if sender and sender in known_contacts:
                    result["skip"] = False
                    result["skip_reason"] = None
                    result["_known_contact_override"] = True
                    if result.get("urgency") == "none":
                        result["urgency"] = "low"
                    overrides += 1
        if overrides:
            skipped -= overrides
            log(f"  ↑ Known-contact override: unskipped {overrides} emails ({skipped}/{len(emails)} now skipped, {100*skipped/len(emails):.0f}%)")

    (output_dir / "01_triage.json").write_text(json.dumps(triage_results, indent=2))
    log(f"  Saved → {output_dir / '01_triage.json'}")

    # ── Stage 2: Extract ─────────────────────────────────────
    non_skipped = [e for e in emails if not triage_results.get(e["id"], {}).get("skip")]
    log(f"\n{'='*60}")
    log(f"=== Stage 2: Extract ({len(non_skipped)} emails) — {STAGE_MODELS['extract']} — {concurrency}x parallel")
    log(f"{'='*60}")

    extract_system, extract_user_template = load_prompt("02_extract.md")

    async def process_extract(client, email):
        triage_result = triage_results[email["id"]]
        user = fill_template(extract_user_template, {
            "from": email.get("from", ""),
            "to": email.get("to", ""),
            "subject": email.get("subject", ""),
            "date": email.get("date", ""),
            "body": (email.get("body", "") or "")[:5000],
            "triage_category": triage_result.get("category", ""),
            "triage_urgency": triage_result.get("urgency", ""),
        })
        result, usage = await call_claude_async(client, STAGE_MODELS["extract"], extract_system, user)
        n_people = len(result.get("people", []))
        n_actions = len(result.get("action_items", []))
        subject = (email.get("subject") or "(no subject)")[:50]
        label = f"{subject} → {n_people} people, {n_actions} actions"
        is_err = bool(result.get("_error") or result.get("_parse_error"))
        return email["id"], result, usage, label, is_err

    progress = ProgressCounter(len(non_skipped), "extract")
    extract_raw = await run_stage_parallel(client, non_skipped, process_extract, concurrency, progress)

    extract_results = {}
    for eid, result, usage in extract_raw:
        extract_results[eid] = result
        all_usage.append({"stage": "extract", "email_id": eid, **usage})

    errors = sum(1 for r in extract_results.values() if r.get("_error") or r.get("_parse_error"))
    log(f"\n  ✓ Stage 2 done in {time.time()-progress.start:.1f}s. {len(extract_results)} extracted, {errors} errors")

    (output_dir / "02_extract.json").write_text(json.dumps(extract_results, indent=2))
    log(f"  Saved → {output_dir / '02_extract.json'}")

    # ── Stage 3: Cluster ─────────────────────────────────────
    log(f"\n{'='*60}")
    log(f"=== Stage 3: Cluster ({len(non_skipped)} emails → situations) — {STAGE_MODELS['cluster']}")
    log(f"{'='*60}")

    emails_with_entities = []
    for email in non_skipped:
        emails_with_entities.append({
            "id": email["id"],
            "from": email.get("from"),
            "subject": email.get("subject"),
            "date": email.get("date"),
            "thread_id": email.get("thread_id"),
            "triage": triage_results.get(email["id"], {}),
            "entities": extract_results.get(email["id"], {}),
        })

    cluster_system, cluster_user_template = load_prompt("03_cluster.md")
    cluster_user = fill_template(cluster_user_template, {
        "emails_with_entities": json.dumps(emails_with_entities, indent=2),
    })

    log(f"  Clustering {len(emails_with_entities)} emails (single call, may take 15-30s)...")
    cluster_result_raw, usage = await call_claude_async(
        client, STAGE_MODELS["cluster"], cluster_system, cluster_user, max_tokens=4096
    )
    all_usage.append({"stage": "cluster", **usage})

    cluster_result = normalize_cluster_result(cluster_result_raw)
    situations = cluster_result.get("situations", [])
    standalone_groups = cluster_result.get("standalone_groups", [])
    unclustered = len(cluster_result.get("unclustered_email_ids", []))
    log(f"  ✓ Stage 3 done in {usage.get('latency_seconds', 0):.1f}s. {len(situations)} situations, {len(standalone_groups)} standalone groups, {unclustered} unclustered")
    for sit in situations:
        log(f"    • [situation] {sit.get('title', '?')} ({len(sit.get('email_ids', []))} emails, {sit.get('estimated_urgency', '?')})")
    for grp in standalone_groups:
        log(f"    • [{grp.get('group_type', '?')}] {grp.get('title', '?')} ({len(grp.get('email_ids', []))} emails)")

    (output_dir / "03_cluster.json").write_text(json.dumps(cluster_result, indent=2))
    log(f"  Saved → {output_dir / '03_cluster.json'}")

    # ── Stage 4: Cards ───────────────────────────────────────
    card_items = []
    for sit in situations:
        card_items.append({"type": "situation", "data": sit, "id": sit.get("situation_id", "?")})
    for grp in standalone_groups:
        card_items.append({"type": "standalone", "data": grp, "id": grp.get("group_id", "?")})

    log(f"\n{'='*60}")
    log(f"=== Stage 4: Cards ({len(situations)} situations + {len(standalone_groups)} standalone) — {STAGE_MODELS['card']} — {concurrency}x parallel")
    log(f"{'='*60}")

    card_system, card_user_template = load_prompt("04_card.md")

    async def process_card(client, card_item):
        item_data = card_item["data"]
        item_id = card_item["id"]
        email_ids = item_data.get("email_ids", item_data.get("emails", []))
        item_emails = [e for e in emails_with_entities if e["id"] in email_ids]
        user = fill_template(card_user_template, {
            "situation": json.dumps(item_data, indent=2),
            "emails_with_entities": json.dumps(item_emails, indent=2),
        })
        result, usage = await call_claude_async(client, STAGE_MODELS["card"], card_system, user)
        card_title = result.get("card", {}).get("title", "?")
        priority = result.get("card", {}).get("priority", "?")
        card_type = card_item["type"]
        label = f"[{card_type}] \"{card_title}\" [{priority}]"
        is_err = bool(result.get("_error") or result.get("_parse_error"))
        if isinstance(result, dict):
            result["_card_type"] = card_type
            result["_group_type"] = item_data.get("group_type") if card_type == "standalone" else None
        return item_id, result, usage, label, is_err

    progress = ProgressCounter(len(card_items), "card")
    card_raw = await run_stage_parallel(client, card_items, process_card, concurrency, progress)

    cards = []
    for sid, result, usage in card_raw:
        cards.append(result)
        all_usage.append({"stage": "card", "item_id": sid, **usage})

    n_situation_cards = sum(1 for c in cards if c.get("_card_type") == "situation")
    n_standalone_cards = sum(1 for c in cards if c.get("_card_type") == "standalone")
    log(f"\n  ✓ Stage 4 done in {time.time()-progress.start:.1f}s. {len(cards)} cards ({n_situation_cards} situation, {n_standalone_cards} standalone)")

    (output_dir / "04_cards.json").write_text(json.dumps(cards, indent=2))
    log(f"  Saved → {output_dir / '04_cards.json'}")

    # ── Card Summary (for Telegram notification) ─────────────
    card_summary = []
    for c in cards:
        card_data = c.get("card", {})
        card_summary.append({
            "title": card_data.get("title", "?"),
            "priority": card_data.get("priority", "?"),
            "card_type": c.get("_card_type", "?"),
            "group_type": c.get("_group_type"),
            "one_liner": card_data.get("one_liner", card_data.get("summary", "")[:100]),
        })

    (output_dir / "card_summary.json").write_text(json.dumps(card_summary, indent=2))
    log(f"  Saved → {output_dir / 'card_summary.json'}")

    # ── Save & Summary ───────────────────────────────────────
    (output_dir / "usage_log.json").write_text(json.dumps(all_usage, indent=2))

    total_input = sum(u.get("input_tokens", 0) for u in all_usage)
    total_output = sum(u.get("output_tokens", 0) for u in all_usage)
    wall_time = time.time() - pipeline_start

    log(f"\n{'='*60}")
    log(f"=== DONE ===")
    log(f"{'='*60}")
    log(f"  Emails processed: {len(emails)}")
    log(f"  Skipped (noise):  {skipped}")
    log(f"  Situations found: {len(situations)}")
    log(f"  Standalone groups: {len(standalone_groups)}")
    log(f"  Cards generated:  {len(cards)} ({n_situation_cards} situation, {n_standalone_cards} standalone)")
    log(f"  Total tokens:     {total_input:,} in / {total_output:,} out")
    log(f"  Wall clock time:  {wall_time:.1f}s")


if __name__ == "__main__":
    asyncio.run(main())
