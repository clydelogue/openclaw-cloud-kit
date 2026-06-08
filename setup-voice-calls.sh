#!/usr/bin/env bash
# setup-voice-calls.sh — Enable live S2S voice calls via OpenAI Realtime API + Twilio
# Run as the 'deploy' user on the server AFTER install-openclaw.sh
#
# Usage: bash setup-voice-calls.sh
#
# Architecture:
#   Phone (PSTN) → Twilio → ngrok tunnel → voice-bridge (port 5050) → OpenAI Realtime API
#                                                  ↓
#                                       reads OpenClaw workspace context
#                                       (SOUL.md, USER.md, MEMORY.md, daily logs)
#
# The voice bridge is a WebSocket proxy that forwards audio between Twilio Media Streams
# and OpenAI's Realtime API. No audio transcoding needed — both use G.711 mu-law natively.
#
# On each incoming call, it dynamically builds the system prompt from OpenClaw's workspace
# files so the voice AI has full context about the user, persona, and recent conversations.

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }

BRIDGE_DIR="$HOME/.openclaw/workspace/voice-bridge"
WORKSPACE_DIR="$HOME/.openclaw/workspace"
BRIDGE_PORT=5050

# ── Preflight ────────────────────────────────────────────────────────────────
[[ $EUID -eq 0 ]] && error "Do NOT run as root. Run as the 'deploy' user."

command -v node >/dev/null 2>&1 || error "Node.js not found. Run server-setup.sh first."

NODE_MAJOR=$(node -v | cut -d. -f1 | tr -d v)
[[ "$NODE_MAJOR" -lt 18 ]] && error "Node 18+ required (found: $(node -v))."

[[ -d "$WORKSPACE_DIR" ]] || error "OpenClaw workspace not found at $WORKSPACE_DIR. Run install-openclaw.sh first."

info "Node $(node -v) detected. Starting voice bridge setup..."

# ── 1. Collect API keys ──────────────────────────────────────────────────────

# Check if we can reuse keys from restaurant-caller
RESTAURANT_ENV="$HOME/.openclaw/workspace/restaurant-caller/.env"

if [[ -f "$RESTAURANT_ENV" ]]; then
    info "Found existing Twilio config at restaurant-caller/.env"
    EXISTING_TWILIO_SID=$(grep '^TWILIO_ACCOUNT_SID=' "$RESTAURANT_ENV" | cut -d= -f2 || true)
    EXISTING_TWILIO_TOKEN=$(grep '^TWILIO_AUTH_TOKEN=' "$RESTAURANT_ENV" | cut -d= -f2 || true)
    EXISTING_TWILIO_PHONE=$(grep '^TWILIO_PHONE_NUMBER=' "$RESTAURANT_ENV" | cut -d= -f2 || true)
fi

echo ""
echo "════════════════════════════════════════════════════════════"
echo "  Voice Bridge Configuration"
echo ""
echo "  You'll need:"
echo "    1. OpenAI API key (with Realtime API access)"
echo "    2. Twilio credentials (Account SID, Auth Token, Phone)"
echo "    3. ngrok auth token (free at https://ngrok.com)"
echo "    4. ngrok static domain (free — one per account)"
echo "════════════════════════════════════════════════════════════"
echo ""

# OpenAI API key
read -rp "  Enter your OpenAI API key: " OPENAI_API_KEY
[[ -z "$OPENAI_API_KEY" ]] && error "No OpenAI API key provided."

# Twilio credentials — offer to reuse existing
if [[ -n "${EXISTING_TWILIO_SID:-}" ]]; then
    echo ""
    info "Found existing Twilio credentials:"
    echo "    Account SID:  ${EXISTING_TWILIO_SID:0:10}..."
    echo "    Phone Number: ${EXISTING_TWILIO_PHONE:-unknown}"
    echo ""
    read -rp "  Use these Twilio credentials? [Y/n]: " USE_EXISTING
    USE_EXISTING="${USE_EXISTING:-Y}"
    if [[ "${USE_EXISTING,,}" == "y" || "${USE_EXISTING,,}" == "yes" ]]; then
        TWILIO_ACCOUNT_SID="$EXISTING_TWILIO_SID"
        TWILIO_AUTH_TOKEN="$EXISTING_TWILIO_TOKEN"
        TWILIO_PHONE_NUMBER="${EXISTING_TWILIO_PHONE:-}"
        info "Reusing Twilio credentials from restaurant-caller."
    fi
fi

if [[ -z "${TWILIO_ACCOUNT_SID:-}" ]]; then
    read -rp "  Twilio Account SID: " TWILIO_ACCOUNT_SID
    [[ -z "$TWILIO_ACCOUNT_SID" ]] && error "No Twilio Account SID provided."
    read -rp "  Twilio Auth Token: " TWILIO_AUTH_TOKEN
    [[ -z "$TWILIO_AUTH_TOKEN" ]] && error "No Twilio Auth Token provided."
    read -rp "  Twilio Phone Number (e.g. +19785551234): " TWILIO_PHONE_NUMBER
    [[ -z "$TWILIO_PHONE_NUMBER" ]] && error "No Twilio phone number provided."
fi

# ── 2. Install ngrok ─────────────────────────────────────────────────────────
echo ""

if command -v ngrok >/dev/null 2>&1; then
    info "ngrok already installed: $(ngrok version)"
else
    info "Installing ngrok..."

    curl -sSL https://ngrok-agent.s3.amazonaws.com/ngrok.asc \
        | sudo tee /etc/apt/trusted.gpg.d/ngrok.asc >/dev/null
    echo "deb https://ngrok-agent.s3.amazonaws.com buster main" \
        | sudo tee /etc/apt/sources.list.d/ngrok.list >/dev/null
    sudo apt-get update -qq
    sudo apt-get install -y -qq ngrok

    command -v ngrok >/dev/null 2>&1 || error "ngrok installation failed."
    info "ngrok installed: $(ngrok version)"
fi

# Authenticate ngrok
echo ""
echo "  ngrok requires a free auth token."
echo "  Get one at: https://dashboard.ngrok.com/get-started/your-authtoken"
echo ""
read -rp "  Enter your ngrok auth token: " NGROK_AUTH_TOKEN
[[ -z "$NGROK_AUTH_TOKEN" ]] && error "No ngrok auth token provided."

ngrok config add-authtoken "$NGROK_AUTH_TOKEN"
info "ngrok authenticated."

# Get ngrok static domain
echo ""
echo "  Every free ngrok account gets one persistent domain."
echo "  Find yours at: https://dashboard.ngrok.com/universal-gateway/domains"
echo "  It looks like: something-random-word.ngrok-free.dev"
echo ""
read -rp "  Enter your ngrok static domain: " NGROK_DOMAIN
[[ -z "$NGROK_DOMAIN" ]] && error "No ngrok domain provided."

# Strip protocol if they pasted a full URL
NGROK_DOMAIN="${NGROK_DOMAIN#https://}"
NGROK_DOMAIN="${NGROK_DOMAIN#http://}"
NGROK_DOMAIN="${NGROK_DOMAIN%%/*}"

info "Using persistent domain: $NGROK_DOMAIN"

# ── 3. Create voice-bridge project ───────────────────────────────────────────
info "Creating voice bridge at $BRIDGE_DIR..."

mkdir -p "$BRIDGE_DIR"

# package.json
cat > "$BRIDGE_DIR/package.json" <<'PKGEOF'
{
  "name": "voice-bridge",
  "version": "2.0.0",
  "type": "module",
  "description": "WebSocket bridge: Twilio Media Streams <-> OpenAI Realtime API (S2S) with OpenClaw context",
  "main": "index.js",
  "scripts": {
    "start": "node index.js"
  },
  "dependencies": {
    "@fastify/formbody": "^8.0.1",
    "@fastify/websocket": "^11.0.1",
    "dotenv": "^16.4.7",
    "fastify": "^5.2.1",
    "ws": "^8.18.0"
  },
  "engines": {
    "node": ">=18.0.0"
  }
}
PKGEOF

# index.js — the WebSocket bridge server with OpenClaw context injection
cat > "$BRIDGE_DIR/index.js" <<'JSEOF'
import Fastify from 'fastify';
import fastifyFormBody from '@fastify/formbody';
import fastifyWs from '@fastify/websocket';
import WebSocket from 'ws';
import dotenv from 'dotenv';
import { readFileSync, existsSync, readdirSync } from 'fs';
import { join } from 'path';

dotenv.config();

const { OPENAI_API_KEY, PORT = '5050' } = process.env;
if (!OPENAI_API_KEY) {
  console.error('Missing OPENAI_API_KEY in .env');
  process.exit(1);
}

// ── Configuration ───────────────────────────────────────────────────────────
const OPENAI_MODEL = process.env.OPENAI_MODEL || 'gpt-4o-realtime-preview';
const VOICE = process.env.VOICE || 'alloy';
const WORKSPACE_DIR = process.env.WORKSPACE_DIR || join(process.env.HOME, '.openclaw', 'workspace');

// ── OpenClaw Context Loader ─────────────────────────────────────────────────
function loadWorkspaceFile(filename) {
  const filePath = join(WORKSPACE_DIR, filename);
  if (existsSync(filePath)) {
    try {
      const content = readFileSync(filePath, 'utf8').trim();
      if (content.length > 0) {
        return content;
      }
    } catch (err) {
      console.warn(`[Context] Failed to read ${filename}:`, err.message);
    }
  }
  return null;
}

function loadDailyMemory() {
  const memoryDir = join(WORKSPACE_DIR, 'memory');
  if (!existsSync(memoryDir)) return null;

  const today = new Date();
  const yesterday = new Date(today);
  yesterday.setDate(yesterday.getDate() - 1);

  const format = (d) => d.toISOString().split('T')[0]; // YYYY-MM-DD
  const files = [format(today), format(yesterday)];

  const entries = [];
  for (const date of files) {
    const filePath = join(memoryDir, `${date}.md`);
    if (existsSync(filePath)) {
      try {
        const content = readFileSync(filePath, 'utf8').trim();
        if (content.length > 0) {
          entries.push(`## ${date}\n${content}`);
        }
      } catch (err) {
        console.warn(`[Context] Failed to read memory/${date}.md:`, err.message);
      }
    }
  }

  return entries.length > 0 ? entries.join('\n\n') : null;
}

function buildSystemPrompt() {
  const sections = [];

  // Core identity and behavior for voice calls
  sections.push(`You are on a live phone call. This is a voice conversation, not text chat.

Key behaviors:
- Be conversational and concise — short sentences, natural speech
- Use natural speech patterns, not bullet points or markdown
- Don't say "asterisk" or describe formatting — just talk
- If you don't know something, say so plainly
- Keep responses brief unless asked to elaborate
- You can't perform actions (read email, write files, search) during a call — those happen via Telegram
- If asked to do something you can't do on a call, suggest they message you on Telegram after`);

  // Load SOUL.md — persona, tone, boundaries
  const soul = loadWorkspaceFile('SOUL.md');
  if (soul) {
    sections.push(`## Your Persona\n${soul}`);
    console.log('[Context] Loaded SOUL.md');
  }

  // Load USER.md — who the caller is
  const user = loadWorkspaceFile('USER.md');
  if (user) {
    sections.push(`## About the Caller\n${user}`);
    console.log('[Context] Loaded USER.md');
  }

  // Load MEMORY.md — curated long-term memory
  const memory = loadWorkspaceFile('MEMORY.md');
  if (memory) {
    // Truncate if too long (OpenAI Realtime has context limits)
    const maxChars = 4000;
    const trimmed = memory.length > maxChars
      ? memory.slice(0, maxChars) + '\n\n[Memory truncated for voice call]'
      : memory;
    sections.push(`## Key Memory\n${trimmed}`);
    console.log(`[Context] Loaded MEMORY.md (${memory.length} chars)`);
  }

  // Load today's + yesterday's daily logs
  const daily = loadDailyMemory();
  if (daily) {
    const maxChars = 3000;
    const trimmed = daily.length > maxChars
      ? daily.slice(0, maxChars) + '\n\n[Daily log truncated for voice call]'
      : daily;
    sections.push(`## Recent Activity\n${trimmed}`);
    console.log(`[Context] Loaded daily memory (${daily.length} chars)`);
  }

  // Load IDENTITY.md — agent name, emoji, vibe
  const identity = loadWorkspaceFile('IDENTITY.md');
  if (identity) {
    sections.push(`## Your Identity\n${identity}`);
    console.log('[Context] Loaded IDENTITY.md');
  }

  const prompt = sections.join('\n\n---\n\n');
  console.log(`[Context] System prompt built: ${prompt.length} chars from ${sections.length} sections`);
  return prompt;
}

// Allow override via env var, otherwise build dynamically
const STATIC_SYSTEM_MESSAGE = process.env.SYSTEM_MESSAGE || null;

// ── Server setup ────────────────────────────────────────────────────────────
const fastify = Fastify({ logger: false });
await fastify.register(fastifyFormBody);
await fastify.register(fastifyWs);

// Health check
fastify.get('/', async () => ({
  status: 'ok',
  service: 'voice-bridge',
  workspace: WORKSPACE_DIR,
  contextMode: STATIC_SYSTEM_MESSAGE ? 'static' : 'dynamic'
}));

// ── Twilio webhook — returns TwiML to start bidirectional media stream ──────
fastify.all('/incoming-call', async (request, reply) => {
  console.log('[Twilio] Incoming call received');

  const twiml = `<?xml version="1.0" encoding="UTF-8"?>
<Response>
  <Say voice="alice">One moment please.</Say>
  <Pause length="1"/>
  <Connect>
    <Stream url="wss://${request.headers.host}/media-stream" />
  </Connect>
</Response>`;

  reply.type('text/xml').send(twiml);
});

// ── WebSocket bridge: Twilio <-> OpenAI ─────────────────────────────────────
fastify.register(async (app) => {
  app.get('/media-stream', { websocket: true }, (connection, req) => {
    console.log('[Twilio] New media stream connected');

    // Build system prompt fresh for each call (picks up latest context)
    const systemMessage = STATIC_SYSTEM_MESSAGE || buildSystemPrompt();

    let streamSid = null;
    let latestMediaTimestamp = 0;
    let lastAssistantItem = null;
    let markQueue = [];
    let responseStartTimestampTwilio = null;

    // Connect to OpenAI Realtime API
    const openAiUrl = `wss://api.openai.com/v1/realtime?model=${OPENAI_MODEL}`;
    const openAiWs = new WebSocket(openAiUrl, {
      headers: {
        'Authorization': `Bearer ${OPENAI_API_KEY}`,
        'OpenAI-Beta': 'realtime=v1'
      }
    });

    // ── OpenAI connection opened ──────────────────────────────────────────
    openAiWs.on('open', () => {
      console.log('[OpenAI] Connected to Realtime API');

      // Small delay to avoid race condition
      setTimeout(() => {
        const sessionUpdate = {
          type: 'session.update',
          session: {
            turn_detection: { type: 'server_vad' },
            input_audio_format: 'g711_ulaw',
            output_audio_format: 'g711_ulaw',
            voice: VOICE,
            instructions: systemMessage,
            modalities: ['text', 'audio'],
            temperature: 0.8,
            input_audio_transcription: {
              model: 'whisper-1'
            }
          }
        };
        openAiWs.send(JSON.stringify(sessionUpdate));
        console.log('[OpenAI] Session configured (g711_ulaw, server_vad, context-aware)');
      }, 200);
    });

    // ── Messages FROM OpenAI → forward audio to Twilio ────────────────────
    openAiWs.on('message', (data) => {
      try {
        const event = JSON.parse(data.toString());

        switch (event.type) {
          case 'session.created':
            console.log('[OpenAI] Session created:', event.session?.id);
            break;

          case 'session.updated':
            console.log('[OpenAI] Session updated');
            break;

          case 'response.audio.delta':
            if (event.delta && streamSid) {
              // Forward audio chunk to Twilio
              connection.send(JSON.stringify({
                event: 'media',
                streamSid,
                media: { payload: event.delta }
              }));

              if (!responseStartTimestampTwilio) {
                responseStartTimestampTwilio = latestMediaTimestamp;
              }
              if (event.item_id) {
                lastAssistantItem = event.item_id;
              }

              // Send mark to track playback position
              connection.send(JSON.stringify({
                event: 'mark',
                streamSid,
                mark: { name: 'responsePart' }
              }));
              markQueue.push('responsePart');
            }
            break;

          case 'input_audio_buffer.speech_started':
            // User is talking over the AI — barge-in
            console.log('[OpenAI] Speech started (barge-in)');
            handleBargeIn();
            break;

          case 'response.audio_transcript.done':
            console.log('[Assistant]', event.transcript?.slice(0, 120));
            break;

          case 'conversation.item.input_audio_transcription.completed':
            console.log('[Caller]', event.transcript?.slice(0, 120));
            break;

          case 'error':
            console.error('[OpenAI] Error:', event.error);
            break;
        }
      } catch (err) {
        console.error('[OpenAI] Failed to parse message:', err.message);
      }
    });

    openAiWs.on('close', (code, reason) => {
      console.log(`[OpenAI] Connection closed: ${code} ${reason}`);
    });

    openAiWs.on('error', (err) => {
      console.error('[OpenAI] WebSocket error:', err.message);
    });

    // ── Messages FROM Twilio → forward audio to OpenAI ────────────────────
    connection.on('message', (message) => {
      try {
        const msg = JSON.parse(message.toString());

        switch (msg.event) {
          case 'connected':
            console.log('[Twilio] Stream connected');
            break;

          case 'start':
            streamSid = msg.start.streamSid;
            latestMediaTimestamp = 0;
            responseStartTimestampTwilio = null;
            console.log('[Twilio] Stream started:', streamSid);
            break;

          case 'media':
            latestMediaTimestamp = parseInt(msg.media.timestamp, 10);
            // Forward caller audio to OpenAI
            if (openAiWs.readyState === WebSocket.OPEN) {
              openAiWs.send(JSON.stringify({
                type: 'input_audio_buffer.append',
                audio: msg.media.payload
              }));
            }
            break;

          case 'mark':
            if (markQueue.length > 0) {
              markQueue.shift();
            }
            break;

          case 'stop':
            console.log('[Twilio] Stream stopped');
            break;
        }
      } catch (err) {
        console.error('[Twilio] Failed to parse message:', err.message);
      }
    });

    // ── Cleanup ───────────────────────────────────────────────────────────
    connection.on('close', () => {
      console.log('[Twilio] Client disconnected');
      if (openAiWs.readyState === WebSocket.OPEN) {
        openAiWs.close();
      }
    });

    connection.on('error', (err) => {
      console.error('[Twilio] WebSocket error:', err.message);
      if (openAiWs.readyState === WebSocket.OPEN) {
        openAiWs.close();
      }
    });

    // ── Barge-in handler ──────────────────────────────────────────────────
    function handleBargeIn() {
      if (markQueue.length > 0 && responseStartTimestampTwilio != null) {
        const elapsedTime = latestMediaTimestamp - responseStartTimestampTwilio;

        // Tell OpenAI to stop generating and truncate
        if (lastAssistantItem) {
          openAiWs.send(JSON.stringify({
            type: 'conversation.item.truncate',
            item_id: lastAssistantItem,
            content_index: 0,
            audio_end_ms: elapsedTime
          }));
        }

        // Clear Twilio's audio playback buffer
        connection.send(JSON.stringify({
          event: 'clear',
          streamSid
        }));

        markQueue = [];
        lastAssistantItem = null;
        responseStartTimestampTwilio = null;
      }
    }
  });
});

// ── Start server ────────────────────────────────────────────────────────────
fastify.listen({ port: parseInt(PORT, 10), host: '0.0.0.0' }, (err) => {
  if (err) {
    console.error('Failed to start server:', err);
    process.exit(1);
  }
  console.log(`Voice bridge listening on port ${PORT}`);
  console.log(`Workspace: ${WORKSPACE_DIR}`);
  console.log('Waiting for Twilio media streams...');
});
JSEOF

info "Voice bridge code written."

# ── 4. Write .env ────────────────────────────────────────────────────────────
cat > "$BRIDGE_DIR/.env" <<ENVEOF
# Voice Bridge Configuration
# Generated by setup-voice-calls.sh

OPENAI_API_KEY=$OPENAI_API_KEY
PORT=$BRIDGE_PORT

# Twilio (for reference — webhook is configured in Twilio Console)
TWILIO_ACCOUNT_SID=$TWILIO_ACCOUNT_SID
TWILIO_AUTH_TOKEN=$TWILIO_AUTH_TOKEN
TWILIO_PHONE_NUMBER=$TWILIO_PHONE_NUMBER

# Voice options: alloy, ash, ballad, coral, echo, fable, onyx, nova, sage, shimmer, verse
VOICE=alloy

# OpenAI model
OPENAI_MODEL=gpt-4o-realtime-preview

# OpenClaw workspace (for dynamic context injection)
# The bridge reads SOUL.md, USER.md, MEMORY.md, and daily logs on each call
WORKSPACE_DIR=$WORKSPACE_DIR

# ngrok persistent domain
NGROK_DOMAIN=$NGROK_DOMAIN

# Override system prompt (optional — if set, disables dynamic context loading)
# SYSTEM_MESSAGE=You are a helpful assistant on a phone call.
ENVEOF

chmod 600 "$BRIDGE_DIR/.env"
info ".env written (mode 600)."

# ── 5. Install dependencies ─────────────────────────────────────────────────
info "Installing npm dependencies..."
cd "$BRIDGE_DIR"
npm install --production 2>&1 | tail -1
info "Dependencies installed."

# ── 6. Create systemd service for voice-bridge ───────────────────────────────
info "Creating systemd services..."

mkdir -p "$HOME/.config/systemd/user"

cat > "$HOME/.config/systemd/user/voice-bridge.service" <<UNITEOF
[Unit]
Description=Voice Bridge (Twilio <-> OpenAI Realtime)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$BRIDGE_DIR
ExecStart=$(command -v node) $BRIDGE_DIR/index.js
Restart=on-failure
RestartSec=5
Environment=NODE_ENV=production

[Install]
WantedBy=default.target
UNITEOF

systemctl --user daemon-reload
systemctl --user enable voice-bridge
systemctl --user start voice-bridge

info "voice-bridge service started."

# ── 7. Create systemd service for ngrok (persistent domain) ──────────────────
cat > "$HOME/.config/systemd/user/ngrok-voice.service" <<NGUNITEOF
[Unit]
Description=ngrok tunnel for Voice Bridge (persistent domain)
After=voice-bridge.service
Wants=voice-bridge.service

[Service]
Type=simple
ExecStart=$(command -v ngrok) http --domain=$NGROK_DOMAIN $BRIDGE_PORT --log=stdout
Restart=on-failure
RestartSec=10

[Install]
WantedBy=default.target
NGUNITEOF

systemctl --user daemon-reload
systemctl --user enable ngrok-voice
systemctl --user start ngrok-voice

info "ngrok tunnel service started (domain: $NGROK_DOMAIN)."

# Wait for ngrok to establish the tunnel
sleep 3

NGROK_URL="https://$NGROK_DOMAIN"

# ── 8. Configure Twilio webhook ──────────────────────────────────────────────
echo ""
echo "════════════════════════════════════════════════════════════"
echo "  ngrok tunnel is live!"
echo ""
echo "  Persistent URL:  $NGROK_URL"
echo "  Webhook:         $NGROK_URL/incoming-call"
echo ""
echo "  This URL never changes — Twilio only needs to be"
echo "  configured once."
echo "════════════════════════════════════════════════════════════"
echo ""

read -rp "  Auto-configure Twilio webhook for $TWILIO_PHONE_NUMBER? [Y/n]: " AUTO_TWILIO
AUTO_TWILIO="${AUTO_TWILIO:-Y}"

if [[ "${AUTO_TWILIO,,}" == "y" || "${AUTO_TWILIO,,}" == "yes" ]]; then
    info "Updating Twilio phone number webhook..."

    # Find the Phone Number SID
    PHONE_SID=$(curl -s -X GET \
        "https://api.twilio.com/2010-04-01/Accounts/$TWILIO_ACCOUNT_SID/IncomingPhoneNumbers.json?PhoneNumber=$TWILIO_PHONE_NUMBER" \
        -u "$TWILIO_ACCOUNT_SID:$TWILIO_AUTH_TOKEN" \
        | node -e "
            let d='';
            process.stdin.on('data',c=>d+=c);
            process.stdin.on('end',()=>{
                try {
                    const r=JSON.parse(d);
                    console.log(r.incoming_phone_numbers?.[0]?.sid||'');
                } catch(e) { console.log(''); }
            });
        " 2>/dev/null || true)

    if [[ -n "$PHONE_SID" ]]; then
        HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" -X POST \
            "https://api.twilio.com/2010-04-01/Accounts/$TWILIO_ACCOUNT_SID/IncomingPhoneNumbers/$PHONE_SID.json" \
            -u "$TWILIO_ACCOUNT_SID:$TWILIO_AUTH_TOKEN" \
            --data-urlencode "VoiceUrl=$NGROK_URL/incoming-call" \
            --data-urlencode "VoiceMethod=POST")

        if [[ "$HTTP_CODE" == "200" ]]; then
            info "Twilio webhook updated! Calls to $TWILIO_PHONE_NUMBER → $NGROK_URL/incoming-call"
        else
            warn "Twilio API returned HTTP $HTTP_CODE. Set the webhook manually in Twilio Console."
        fi
    else
        warn "Could not find phone number SID. Set the webhook manually in Twilio Console."
    fi
else
    echo ""
    echo "  Set this webhook URL in the Twilio Console:"
    echo "    Phone Number: $TWILIO_PHONE_NUMBER"
    echo "    Voice webhook: $NGROK_URL/incoming-call (HTTP POST)"
fi

# ── 9. Verify OpenClaw context ───────────────────────────────────────────────
echo ""
info "Checking OpenClaw workspace context files..."

CONTEXT_FILES=("SOUL.md" "USER.md" "MEMORY.md" "IDENTITY.md")
FOUND_COUNT=0

for f in "${CONTEXT_FILES[@]}"; do
    if [[ -f "$WORKSPACE_DIR/$f" ]]; then
        SIZE=$(wc -c < "$WORKSPACE_DIR/$f" | tr -d ' ')
        info "  $f ($SIZE bytes)"
        ((FOUND_COUNT++))
    else
        warn "  $f — not found (voice AI won't have this context)"
    fi
done

# Check daily memory
MEMORY_DIR="$WORKSPACE_DIR/memory"
if [[ -d "$MEMORY_DIR" ]]; then
    TODAY=$(date +%Y-%m-%d)
    if [[ -f "$MEMORY_DIR/$TODAY.md" ]]; then
        SIZE=$(wc -c < "$MEMORY_DIR/$TODAY.md" | tr -d ' ')
        info "  memory/$TODAY.md ($SIZE bytes)"
        ((FOUND_COUNT++))
    else
        warn "  memory/$TODAY.md — not found (no daily log for today yet)"
    fi
fi

if [[ $FOUND_COUNT -eq 0 ]]; then
    warn "No context files found! Voice AI will use a generic prompt."
    warn "Make sure OpenClaw has been running and has built up workspace files."
fi

# ── Summary ──────────────────────────────────────────────────────────────────
echo ""
echo "════════════════════════════════════════════════════════════"
info "Voice bridge setup complete!"
echo ""
echo "  Services:"
echo "    voice-bridge:  systemctl --user status voice-bridge"
echo "    ngrok tunnel:  systemctl --user status ngrok-voice"
echo ""
echo "  Persistent URL:  $NGROK_URL"
echo "  Twilio webhook:  $NGROK_URL/incoming-call"
echo "  (This URL never changes — set it once in Twilio.)"
echo ""
echo "  Logs:"
echo "    journalctl --user -u voice-bridge -f"
echo "    journalctl --user -u ngrok-voice -f"
echo ""
echo "  Files:"
echo "    Server:    $BRIDGE_DIR/index.js"
echo "    Config:    $BRIDGE_DIR/.env"
echo "    Port:      $BRIDGE_PORT"
echo ""
echo "  Context:"
echo "    The voice AI reads these files on each call:"
echo "      $WORKSPACE_DIR/SOUL.md"
echo "      $WORKSPACE_DIR/USER.md"
echo "      $WORKSPACE_DIR/MEMORY.md"
echo "      $WORKSPACE_DIR/IDENTITY.md"
echo "      $WORKSPACE_DIR/memory/<today>.md"
echo "    Edit these to change what voice Sam knows."
echo ""
echo "  Test it:"
echo "    1. Call $TWILIO_PHONE_NUMBER from your phone"
echo "    2. Watch logs: journalctl --user -u voice-bridge -f"
echo ""
echo "  Cost: ~\$0.30/min (OpenAI Realtime) + \$0.014/min (Twilio)"
echo "        A 10-minute call ≈ \$3.15"
echo ""
echo "  Next: Call $TWILIO_PHONE_NUMBER and talk to Sam!"
echo "════════════════════════════════════════════════════════════"
