# openclaw-cloud-kit

Deployment scripts for running [OpenClaw](https://github.com/openclaw/openclaw) — your own
personal AI assistant on a cheap cloud server (Telegram, notes sync, email intelligence,
voice calls). New here? Start with **[SETUP-WITH-CLAUDE.md](SETUP-WITH-CLAUDE.md)** to set it
up by handing this repo to Claude Code.

Originally built for a Hetzner CX22 (~$5/mo); any small Ubuntu 24.04 VPS works.

## Architecture

- **Server**: Hetzner CX22 (2 vCPU, 4GB RAM, Ubuntu 24.04) — Ashburn, VA
- **OpenClaw**: npm global install with systemd daemon
- **Telegram**: Primary chat interface
- **Vault sync**: Git-based bidirectional sync (server ↔ GitHub ↔ Mac/Obsidian)
- **Email intelligence**: Gmail API → 4-stage Claude pipeline (Triage/Extract/Cluster/Card) → filing + Telegram + web dashboard
- **Voice calls**: Live S2S phone calls via Twilio + OpenAI Realtime API (WebSocket bridge)

## Prerequisites

Gather these before starting:

| Service | What you need | Where |
|---------|--------------|-------|
| Hetzner | Account + payment method | [cloud.hetzner.com](https://cloud.hetzner.com) |
| Anthropic | API key | [console.anthropic.com](https://console.anthropic.com/settings/keys) |
| Brave Search | API key | [brave.com/search/api](https://brave.com/search/api/) |
| Telegram | Bot token from @BotFather | Telegram app |
| GitHub | Private repo for vault | [github.com](https://github.com/new) |
| Groq | API key (free — voice transcription) | [console.groq.com/keys](https://console.groq.com/keys) |
| Gmail | OAuth credentials.json (Gmail API) | [console.cloud.google.com](https://console.cloud.google.com/apis/credentials) |
| OpenAI | API key (Realtime API access) | [platform.openai.com/api-keys](https://platform.openai.com/api-keys) |
| Twilio | Account SID + Auth Token + Phone number | [console.twilio.com](https://console.twilio.com) |
| ngrok | Auth token (free) | [dashboard.ngrok.com](https://dashboard.ngrok.com/get-started/your-authtoken) |

## Setup Phases

Each phase has a clear validation step. Don't move on until the current phase works.

### Phase 1: Server + Hardening

**Goal**: Hardened Ubuntu server with Node 24, accessible via SSH as `deploy`.

#### 1. Provision the server

1. Log in to [Hetzner Cloud](https://cloud.hetzner.com)
2. Create a new project
3. Add your SSH public key (Settings → SSH Keys)
4. Create server:
   - **Location**: Ashburn, VA
   - **Image**: Ubuntu 24.04
   - **Type**: CX22 (shared vCPU, 2 cores, 4GB RAM)
   - **SSH key**: Select your key
   - **Name**: `openclaw` (or whatever you prefer)
5. Note the server IP

#### 2. Harden the server

```bash
# From your Mac — pipes the script to root on the server
ssh root@<SERVER_IP> 'bash -s' < server-setup.sh
```

This script:
- Updates packages
- Creates a `deploy` user with your SSH key
- Disables root login and password auth
- Configures UFW (SSH only)
- Installs fail2ban
- Installs Node.js 22
- Enables automatic security updates

**Validate**: Open a NEW terminal and confirm:
```bash
ssh deploy@<SERVER_IP>
node --version  # should show v22.x
```

⚠️ Do NOT close the root session until you've confirmed `deploy` works.

---

### Phase 2: OpenClaw + Telegram

**Goal**: Bot responds to a Telegram message.

#### 3. Install OpenClaw

```bash
ssh deploy@<SERVER_IP> 'bash -s' < install-openclaw.sh
```

The onboarding wizard will prompt for:
- Anthropic API key
- Brave Search API key
- Telegram bot token
- Workspace path

The script also sets up a systemd service so OpenClaw starts on boot.

**Validate**: Send a message to your bot in Telegram. With DM pairing enabled (the default),
your first message returns a one-time code and is **not** processed until you approve it:
```bash
# On the server:
systemctl --user status openclaw
openclaw pairing list telegram             # shows the pending code
openclaw pairing approve telegram <CODE>   # approve yourself (first approval also sets owner)
journalctl --user -u openclaw -f           # watch logs
```
After approving, message the bot again — it should respond.

---

### Phase 3: Vault Sync

**Goal**: Files written by OpenClaw appear in GitHub and your Mac's Obsidian.

#### 4. Set up vault sync

```bash
# SSH in as deploy
ssh deploy@<SERVER_IP>

# Run the sync setup
bash setup-vault-sync.sh git@github.com:YOUR_GITHUB_USER/YOUR_VAULT_REPO.git
```

This:
- Generates an SSH key (add it to GitHub)
- Clones your vault to `~/.openclaw/workspace/vault`
- Creates a sync script that runs every 5 minutes via cron
- Handles pull (rebase), commit, and push

**Validate**: Ask the bot in Telegram to create a test note, then check:
```bash
# On the server:
ls ~/.openclaw/workspace/vault/
cat ~/.openclaw/vault-sync.log
```
Then check your vault repo on GitHub — the file should appear within 5 minutes.

#### 5. Configure Mac-side sync

1. Open your vault in Obsidian
2. Install the **Obsidian Git** community plugin
3. Configure it to auto-pull every 5 minutes
4. Commits from OpenClaw will appear in your vault

**Validate**: The test note from step 4 should appear in Obsidian.

#### 5b. Set up workspace config sync

Syncs workspace config files (AGENTS.md, SOUL.md, TOOLS.md, etc.) from this repo to the server. One-way pull — edit on your Mac, push to GitHub, server picks it up within 5 minutes.

```bash
ssh deploy@<SERVER_IP>
bash setup-workspace-sync.sh git@github.com:YOUR_GITHUB_USER/ccl-bot.git
```

> **Note**: The deploy key from step 4 only has access to your vault repo. You'll need to add the same public key as a deploy key on your `ccl-bot` repo too (read-only is fine):
> `cat ~/.ssh/id_ed25519.pub`
> Then add at: github.com/YOUR_GITHUB_USER/ccl-bot/settings/keys

**Validate**:
```bash
tail -5 ~/.openclaw/workspace-sync.log
diff ~/.openclaw/workspace/AGENTS.md ~/.openclaw/ccl-bot/workspace/AGENTS.md  # should match
```

---

### Phase 4: Voice + Image

**Goal**: Voice memos get transcribed, photos get analyzed.

#### 6. Enable voice memos and image understanding

```bash
ssh deploy@<SERVER_IP>
bash configure-media.sh
```

This configures:
- **Voice memos**: Groq Whisper transcription (free tier) — send voice notes in Telegram, bot receives them as text
- **Images**: Claude vision via your existing Anthropic key — send photos, bot can see and describe them
- **Telegram media limit**: Bumped to 20 MB

You'll need a Groq API key (free at [console.groq.com/keys](https://console.groq.com/keys)).

**Validate**:
- Send a voice memo to the bot → it should respond to what you said
- Send a photo to the bot → it should describe or respond to the image

---

### Phase 5: Email Intelligence Pipeline

**Goal**: Bot processes Gmail into situation cards, auto-files inbox, sends digest to Telegram + web dashboard.

#### 7. Set up email intelligence

```bash
ssh deploy@<SERVER_IP>
bash setup-email-intel.sh
```

This:
- Copies the email-intel pipeline to `~/.openclaw/workspace/email-intel/`
- Creates a Python venv and installs dependencies
- Sets up a dashboard web server (port 8080) via systemd
- Creates a cron job (5x daily: 6am/10am/2pm/6pm/10pm ET)

You'll also need to:
1. Copy `credentials.json` from Google Cloud Console to the server
2. Run the OAuth flow via SSH port forwarding (see setup script output)
3. Copy `.env` with your `ANTHROPIC_API_KEY` to the server

**Validate**:
```bash
# Test with dry-run (no filing, no Telegram):
cd ~/.openclaw/workspace/email-intel
bash run.sh --dry-run --print-only

# Force-run the digest now (get the id from 'openclaw cron list'; runs immediately):
openclaw cron run <job-id>
```
You should receive a card digest in Telegram with a dashboard link.

---

### Phase 6: Voice Calls (S2S)

**Goal**: Call the Twilio phone number and have a live conversation with OpenClaw via OpenAI's Realtime API.

#### 8. Set up voice bridge

```bash
ssh deploy@<SERVER_IP>
bash setup-voice-calls.sh
```

This:
- Prompts for OpenAI API key, Twilio credentials (reuses existing if found), ngrok auth token
- Installs ngrok
- Creates a WebSocket bridge server at `~/.openclaw/workspace/voice-bridge/`
- Creates two systemd services: `voice-bridge` (port 5050) and `ngrok-voice` (tunnel)
- Optionally auto-configures the Twilio phone number webhook via REST API

The bridge uses OpenAI's native G.711 mu-law support — no audio transcoding needed. Audio flows directly between Twilio and OpenAI as base64-encoded mulaw chunks.

**Validate**:
```bash
# Check both services are running:
systemctl --user status voice-bridge
systemctl --user status ngrok-voice

# Get the ngrok public URL:
curl -s localhost:4040/api/tunnels | node -pe 'JSON.parse(require("fs").readFileSync(0,"utf8")).tunnels[0].public_url'

# Call your Twilio number from your phone
# Watch logs in real time:
journalctl --user -u voice-bridge -f
```

You should hear "One moment please" then be connected to the AI assistant.

## Management

```bash
# SSH into server
ssh deploy@<SERVER_IP>

# Voice bridge
systemctl --user status voice-bridge      # check status
systemctl --user restart voice-bridge     # restart after config changes
systemctl --user status ngrok-voice       # check tunnel
journalctl --user -u voice-bridge -f      # voice bridge logs
journalctl --user -u ngrok-voice -f       # ngrok logs

# After ngrok restart, update Twilio webhook:
# 1. Get new URL: curl -s localhost:4040/api/tunnels | node -pe '...'
# 2. Set in Twilio Console or re-run the webhook update from the script
```

## Management

```bash
# SSH into server
ssh deploy@<SERVER_IP>

# Service management
systemctl --user status openclaw
systemctl --user restart openclaw
systemctl --user stop openclaw

# Logs
journalctl --user -u openclaw -f

# Vault sync
tail -20 ~/.openclaw/vault-sync.log    # sync log
bash ~/.local/bin/vault-sync.sh        # manual sync
crontab -l                             # view cron schedule

# Workspace config sync
tail -20 ~/.openclaw/workspace-sync.log    # sync log
bash ~/.local/bin/workspace-sync.sh        # manual sync (pull from GitHub)

# Email intelligence pipeline
openclaw cron list                             # list all cron jobs (note the job id)
openclaw cron run <job-id>                     # trigger digest now (force-runs by default)
openclaw cron runs --id <job-id>               # view run history
systemctl --user status email-intel-dashboard  # dashboard server
tail -50 ~/.openclaw/workspace/email-intel/data/run.log  # pipeline log

# OpenClaw CLI
openclaw channel list
openclaw pairing list telegram                 # pending DM pairing requests
openclaw pairing approve telegram <CODE>       # approve a sender (first approval also sets owner)
openclaw skills list --eligible
```

## Files

| File | Purpose |
|------|---------|
| `server-setup.sh` | Phase 1: Server hardening + Node 24 install (run as root) |
| `install-openclaw.sh` | Phase 2: OpenClaw npm install + systemd setup (run as deploy) |
| `setup-vault-sync.sh` | Phase 3: Vault Git clone + cron sync (run as deploy) |
| `setup-workspace-sync.sh` | Phase 3b: Workspace config sync from ccl-bot repo (run as deploy) |
| `configure-media.sh` | Phase 4: Voice memo + image pipeline setup (run as deploy) |
| `setup-email-intel.sh` | Phase 5: Email intelligence pipeline + dashboard (run as deploy) |
| `setup-voice-calls.sh` | Phase 6: Voice bridge + ngrok tunnel (run as deploy) |
| `.env.example` | Template for API keys and config |

## Security

### Server hardening
- SSH: key-only auth, root disabled, fail2ban (3 attempts → 1hr ban)
- Firewall: UFW denying all incoming except SSH
- Auto-updates: unattended security upgrades enabled
- OpenClaw: runs as unprivileged `deploy` user via systemd (not root)

### Access control
- Telegram: DM pairing (allowlist) — only you can talk to the bot
- GitHub: use a **deploy key** (repo-scoped) for your vault repo (read/write) and the `ccl-bot` repo (read-only), not a user-level SSH key

### Email safety (defense in depth)
1. **Gmail API scope** — `gmail.modify` can only read and change labels. Cannot send, delete, or forward. (structural)
2. **Agent rules** — AGENTS.md forbids sending, forwarding, and sharing codes. (behavioral)
3. **Code redaction** — 2FA codes/OTPs/reset links are never echoed to Telegram. (data)
4. **Prompt injection detection** — suspicious instructions in email bodies are flagged, not followed.
5. **Filing safety** — Auto dry-run for first 3 runs. Filing can only add/remove labels, never delete.

### Self-modification protection
- `AGENTS.md` is set to read-only (`chmod 444`) — the agent cannot edit its own security rules
- To update: `chmod 644 AGENTS.md`, edit, then `chmod 444 AGENTS.md`

### Voice call safety
- Voice bridge is a stateless audio proxy — no filesystem, vault, or email access
- OpenAI API key stored in `~/.openclaw/workspace/voice-bridge/.env` (mode 600)
- ngrok exposes only port 5050 (voice bridge), not OpenClaw gateway (18789)
- No new UFW ports opened — ngrok tunnels via outbound connections

### Secrets
- API keys stay in OpenClaw config (`~/.openclaw/`), never in this repo
- Gmail OAuth credentials stored in email-intel dir (mode 600)
- Voice bridge `.env` stored with mode 600
- Hetzner's 20TB bandwidth cap acts as cost circuit breaker (shuts off, no overage billing)

## Cost & Spend Limits

| Item | Monthly cost | Hard cap | How |
|------|-------------|----------|-----|
| Hetzner CX22 | ~$5 | $5 flat | Fixed price, 20TB bandwidth cap |
| Claude API | ~$5-20 | **$100** (Tier 1) | Anthropic stops API at tier limit |
| Brave Search | Free | 2,000 queries/mo | Rate-limited |
| Groq (transcription) | Free | 8 hrs audio/day | Rate-limited |
| Gmail API | Free | — | gmail.modify scope |
| OpenAI Realtime | ~$0.30/min | Pay-per-use | ~$0.06/min in + $0.24/min out |
| Twilio number | ~$1.15/mo | — | US local number |
| Twilio voice | ~$0.014/min | Pay-per-use | Inbound minutes |
| ngrok | Free | — | Paid ($10/mo) for static domain |
| **Total** | **~$12-30** | **~$105 + voice usage** | |

### Controlling Anthropic spend

**Start on Tier 1** ($5 deposit). Your absolute maximum monthly spend is $100. The API stops responding when you hit the cap — no surprise bills.

| Tier | Deposit | Monthly cap | When to upgrade |
|------|---------|-------------|-----------------|
| 1 | $5 | $100 | Start here |
| 2 | $40 | $500 | Only if you hit Tier 1 ceiling |
| 3 | $200 | $1,000 | Unlikely needed for personal use |

You can also set **workspace-level limits** in the [Anthropic Console](https://console.anthropic.com/settings/limits) for finer control.

**You cannot wake up to a $10K bill.** Anthropic's tier system is a hard cap, not a soft limit.
