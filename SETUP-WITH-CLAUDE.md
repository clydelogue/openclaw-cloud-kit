# Setting up your own ccl-bot with Claude Code

This repo deploys a personal AI assistant (OpenClaw) on a cheap cloud server, reachable
over Telegram, with optional notes sync, an email-intelligence pipeline, and live phone
calls. The full feature list and architecture live in [README.md](README.md).

This document is the **"hand it to Claude Code and let it do the work"** path. You don't
need to understand the scripts — you gather a handful of keys, then Claude Code drives the
install over SSH and stops to ask you whenever a step genuinely needs a human.

---

## How this works: the two halves

Setting this up splits into two kinds of work:

| | **You (the human)** | **Claude Code** |
|---|---|---|
| **What** | Log into services, get API keys, click "approve" on consent screens | Run scripts, SSH to the server, configure systemd, validate, debug |
| **Why only you** | Accounts, payment, OAuth consent, and 2FA can't be delegated | Everything else is mechanical and scriptable |

The bottleneck is **not** the install — it's getting the credentials. So this guide is built
in **three independent phases**, and each phase lists only the keys *it* needs. You don't
gather everything up front. Stand up a working bot in Phase 1 with three keys; come back for
email (Phase 2) and phone calls (Phase 3) whenever you want them — or never.

```
Phase 1  Core bot          → Telegram assistant + notes + voice-memo/photo input
Phase 2  Email             → Gmail intelligence pipeline + digest
Phase 3  Voice calls       → live phone calls (the pay-per-minute stuff)
```

---

## Before any phase: clone the repo

On your Mac:

```bash
git clone <this-repo-url> ccl-bot
cd ccl-bot
cp .env.example .env
```

`.env` is the single source of truth Claude reads — fill in each phase's keys there as you
go. **Never commit it** (it's already in `.gitignore`).

Then open the repo in Claude Code and tell it which phase you're doing, e.g.:

> Set up ccl-bot Phase 1 following SETUP-WITH-CLAUDE.md. My filled-in `.env` is in the
> project root. Walk me through it and pause whenever you need me to do something by hand.

---

## Phase 1 — Core bot

**You get:** a Telegram bot powered by Claude, with web search, your notes synced to an
Obsidian vault, and the ability to send it voice memos and photos.

### Keys to gather (≈15–20 min)

| Need | What | Where | Required? |
|---|---|---|---|
| Server | An Ubuntu 24.04 VPS, put its IP in `SERVER_IP` | [cloud.hetzner.com](https://cloud.hetzner.com) — CX22, ~$5/mo (see below) | **Required** |
| `ANTHROPIC_API_KEY` | Claude API key | [console.anthropic.com](https://console.anthropic.com/settings/keys) | **Required** |
| `BRAVE_API_KEY` | Web search (free tier) | [brave.com/search/api](https://brave.com/search/api/) | **Required** |
| `TELEGRAM_BOT_TOKEN` | Bot token | Telegram **@BotFather** → `/newbot` | **Required** |
| `VAULT_REPO` | An **empty private** GitHub repo for your notes | Create one, put its `git@github.com:...` URL here | Optional |
| `GROQ_API_KEY` | Voice-memo transcription (free) | [console.groq.com/keys](https://console.groq.com/keys) | Optional |

**Provisioning the server:** in the Hetzner console, create a project, add your Mac's SSH
public key (`cat ~/.ssh/id_ed25519.pub`; make one with `ssh-keygen -t ed25519` if needed),
then create an **Ubuntu 24.04 / CX22** server with that key attached. Confirm `ssh
root@<SERVER_IP>` works (the only time you use `root` — Phase 1 disables it). Any small
Ubuntu 24.04 VPS works; Hetzner CX22 is just the ~$5/mo reference.

### What Claude does

1. **Harden the server** — pipes `server-setup.sh` to `root`: creates the `deploy` user with
   your SSH key, locks down SSH, installs Node 24 + fail2ban + UFW.
   → *Validate: `ssh deploy@<ip>` works and `node --version` shows v22.* ⚠️ Claude keeps the
   `root` session open until `deploy` is confirmed.
2. **Install OpenClaw + Telegram** — runs `install-openclaw.sh` and enables the systemd
   daemon. ⚠️ **Interactive:** the `openclaw onboard` wizard asks for the Anthropic/Brave/
   Telegram keys — Claude pre-seeds them from `.env` or hands you a one-liner to paste in an
   SSH session.
   → *Validate: message your bot in Telegram — it replies.*
   🚪 **Human gate:** your first DM returns a one-time code and is **not** processed until you
   approve it. Claude runs `openclaw pairing list telegram`, then
   `openclaw pairing approve telegram <CODE>` (the first approval also makes you the owner).
   Message the bot again and it replies.
3. **Notes sync** *(if `VAULT_REPO` set)* — runs `setup-vault-sync.sh <VAULT_REPO>`. It
   generates an SSH key on the server and prints the public key.
   🚪 **Human gate:** add that key as a **deploy key with write access** on your vault repo
   (Claude gives you the exact `github.com/.../settings/keys` link), then tell it to continue.
   Sets up 5-min cron sync. *(Mac side: install the Obsidian Git plugin to pull the same repo.)*
   → *Validate: ask the bot to make a test note; it shows up in the GitHub repo within 5 min.*
4. **Voice memos + photos** *(if `GROQ_API_KEY` set)* — runs `configure-media.sh`. Photos use
   your existing Anthropic key (vision); voice memos use Groq for transcription.
   → *Validate: send the bot a voice memo and a photo; it responds to both.*

✅ **Stop here and you have a complete, useful assistant.** Phases 2 and 3 are independent
add-ons.

---

## Phase 2 — Email intelligence

**You get:** the bot reads your Gmail and turns it into "situation cards" — a digest pushed
to Telegram 5×/day plus a web dashboard, with safe auto-filing of your inbox.

### Keys to gather (≈10–15 min)

| Need | What | Where |
|---|---|---|
| `credentials.json` | Gmail **OAuth client (Desktop app)**, `gmail.modify` scope | [Google Cloud Console](https://console.cloud.google.com/apis/credentials) |
| *(reuses `ANTHROPIC_API_KEY` from Phase 1)* | Powers the Claude triage/extract/cluster stages | — |

In Google Cloud Console: create a project, enable the **Gmail API**, configure the OAuth
consent screen, create an **OAuth client ID → Desktop app**, download the JSON, and save it
as `credentials.json` in the repo root next to `.env`. The `gmail.modify` scope can read mail
and change labels only — it **cannot send, delete, or forward**.

### What Claude does

- Copies `credentials.json` to the server, runs `setup-email-intel.sh` (Python venv,
  dashboard on port 8080, cron 5×/day).
- 🚪 **Human gate:** Claude sets up SSH port-forwarding and gives you a URL — you click
  "allow" once on Google's OAuth consent screen to mint `token.json`.
- → *Validate: Claude runs a `--dry-run --print-only` pass, then forces a digest; a card
  digest arrives in Telegram with a dashboard link.*

---

## Phase 3 — Voice calls (live phone)

**You get:** call a real phone number and have a live, spoken conversation with the assistant
(OpenAI Realtime API bridged to Twilio over an ngrok tunnel).

> 💰 **This is the only phase with real per-use cost.** OpenAI Realtime runs ~$0.30/min and
> Twilio adds a ~$1.15/mo number + ~$0.014/min. The free ngrok tunnel's URL changes on
> restart (a paid static domain is ~$10/mo). Everything in Phases 1–2 is ~$5/mo flat plus
> metered Claude usage. Skip this phase entirely if you don't want phone calls.

### Keys to gather (≈15–20 min)

| Need | What | Where |
|---|---|---|
| `OPENAI_API_KEY` | Realtime API access | [platform.openai.com/api-keys](https://platform.openai.com/api-keys) |
| `TWILIO_ACCOUNT_SID` / `TWILIO_AUTH_TOKEN` / `TWILIO_PHONE_NUMBER` | Account + a **Voice-capable** number | [console.twilio.com](https://console.twilio.com) |
| `NGROK_AUTH_TOKEN` | Tunnel auth token (free tier works) | [ngrok dashboard](https://dashboard.ngrok.com/get-started/your-authtoken) |

### What Claude does

- Runs `setup-voice-calls.sh`: installs ngrok, builds the WebSocket bridge, and creates two
  systemd services (`voice-bridge` on port 5050, `ngrok-voice` tunnel). It can auto-configure
  the Twilio number's webhook via the API.
- ⚠️ **Interactive:** this script prompts for the OpenAI/Twilio/ngrok values — Claude feeds
  them from `.env` or has you run it in an SSH session.
- → *Validate: call your Twilio number; you hear "one moment please" then reach the live AI.*

---

## Human gates, all in one place

If a phase stalls waiting on you, it's one of these — nothing else needs a human:

| Gate | Phase | What you do |
|---|---|---|
| Telegram DM pairing | 1 | First DM returns a code; Claude approves it via `openclaw pairing approve telegram <CODE>` |
| GitHub deploy key | 1 | Paste the server's printed public key into your vault repo (write access) |
| Google OAuth consent | 2 | Click "allow" on the browser screen Claude links you to |

The two **interactive scripts** (`install-openclaw.sh`, `setup-voice-calls.sh`) also need a
moment of attention — Claude either pre-seeds them from `.env` or hands you a one-liner.

---

## Notes for Claude Code (read before starting)

- **Read `.env` first**, and do **only the phase the user named**. Within a phase, skip any
  optional step whose keys are absent (e.g. no `VAULT_REPO` → skip notes sync) and say so.
- **Stop at each 🚪 human gate and ⚠️ interactive script** — surface exactly what the user
  must do, then wait. Don't fake progress past a gate.
- **Validate each step before moving to the next** using the check noted above.
- **Never close the `root` session in Phase 1** until `ssh deploy@<ip>` is confirmed.
- **Don't commit `.env`, `credentials.json`, or `token.json`** anywhere.
- Repo URLs are never hardcoded — they come from `.env` (`VAULT_REPO`) and script args.
  Placeholders like `YOUR_GITHUB_USER` in the docs are meant to be replaced with the user's.
- **These OpenClaw commands reflect the docs as of June 2026 and have NOT been run end-to-end
  against a live install.** Before relying on any `openclaw` subcommand (especially `pairing`,
  `cron`, and Telegram channel config), check it against the installed version
  (`openclaw --version`, `openclaw <cmd> --help`) and adapt if the syntax has drifted. Treat a
  command that errors as "the docs changed," not "the user did something wrong" — and tell the
  user what you adjusted.
