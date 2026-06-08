# Fix: Anthropic API Billing / Auth Errors

## Symptom

Bot returns error in Telegram:

```
HTTP 401: authentication_error: invalid x-api-key
```

Or `openclaw doctor` shows:

```
anthropic:manual: disabled:billing (Xh) — Top up credits (provider billing) or switch provider.
```

## Root Cause

When Anthropic API credits run out, the API returns a 401 error. OpenClaw then places the auth profile on a **4-hour cooldown**, blocking all requests even after credits are added.

## Fix (3 Steps)

### 1. Top Up Credits

Go to [console.anthropic.com/settings/billing](https://console.anthropic.com/settings/billing) and add credits.

> **Tip**: Enable **auto-reload** so this doesn't happen again.

### 2. Clear the Cooldown

The cooldown is stored in the auth profiles state file, **not** in `openclaw.json`.

```bash
nano ~/.openclaw/agents/main/agent/auth-profiles.json
```

Find the `"usageStats"` section and replace it with:

```json
"usageStats": {}
```

Save and exit (`Ctrl+O`, Enter, `Ctrl+X`).

### 3. Restart the Gateway

```bash
openclaw gateway restart
```

Test by sending a message to the bot on Telegram.

## Verify

```bash
openclaw doctor
```

Confirm the "Auth profile cooldowns" section no longer appears.

## Cost Prevention: Model Configuration

To avoid burning through credits quickly, set appropriate models in `~/.openclaw/openclaw.json`:

```json
"agents": {
  "defaults": {
    "model": {
      "primary": "anthropic/claude-3-5-haiku-20241022",
      "fallbacks": []
    },
    "heartbeat": {
      "model": "anthropic/claude-3-5-haiku-20241022"
    },
    "models": {
      "anthropic/claude-3-5-haiku-20241022": { "alias": "Haiku" },
      "anthropic/claude-sonnet-4-20250514": { "alias": "Sonnet" },
      "anthropic/claude-opus-4-6": { "alias": "Opus" }
    }
  }
}
```

**Strategy**: Haiku is the default for everything (chat, cron jobs, email digests, heartbeat). Switch up to Sonnet or Opus on demand via Telegram when you need deeper reasoning.

| Model | Best For | Cost (input/1M tokens) |
|-------|----------|----------------------|
| Haiku 3.5 | Default for everything | $0.80 |
| Sonnet 4 | On-demand when you need more depth | $3.00 |
| Opus 4.5 | On-demand for complex reasoning | $15.00 |

### Switching Models in Telegram

- `/model sonnet` — switch to Sonnet when you need more depth
- `/model opus` — switch to Opus for complex reasoning
- `/model haiku` — switch back to Haiku (default)
- `/model list` — see available models

## Key File Locations

| File | Purpose |
|------|---------|
| `~/.openclaw/openclaw.json` | Main config (model, channels, gateway) |
| `~/.openclaw/agents/main/agent/auth-profiles.json` | Auth state + cooldowns |

## Security Reminder

If API keys are ever exposed (logs, chat, screenshots), **rotate immediately**:

1. **Anthropic key**: [console.anthropic.com/settings/keys](https://console.anthropic.com/settings/keys) → revoke → create new → update `auth-profiles.json`
2. **Telegram bot token**: Talk to [@BotFather](https://t.me/BotFather) → `/revoke` → update `openclaw.json`
3. **Gateway token**: Update `gateway.auth.token` in `openclaw.json`
