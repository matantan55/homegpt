# HomeGPT

Private chat site: browser -> Vercel (FastAPI) -> Cloudflare Tunnel -> Ollama on your
Raspberry Pi 4. Every question is answered with live web search results injected into
the prompt (no tool calling - small models can't be trusted to decide when to call one),
and replies stream token-by-token.

```
homegpt/
├── api/index.py        # FastAPI backend (Vercel serverless function)
├── public/index.html   # frontend (vanilla JS, no build step)
├── pi/setup.sh         # one-command Raspberry Pi installer
├── vercel.json         # rewrite /api/* -> function, maxDuration 60
├── requirements.txt
├── .env.example        # env var reference
└── README.md
```

## 1. Raspberry Pi setup

### The easy way (one command, run on the Pi over SSH)
```bash
curl -fsSL https://raw.githubusercontent.com/matantan55/homegpt/master/pi/setup.sh | bash
```
The script (`pi/setup.sh`) installs Ollama, pulls your model, sets
`OLLAMA_KEEP_ALIVE=10m`, installs cloudflared from the official apt repo,
creates the tunnel, writes `/etc/cloudflared/config.yml`, installs the
systemd service, and verifies it is running. It only pauses for: sudo
passwords, the Cloudflare login URL (open it on your laptop, pick your
domain), and your hostname (e.g. `llm.example.com`). At the end it prints
the exact remaining steps - the Cloudflare Access service token (dashboard
only, ~2 minutes) and the `vercel env add` commands with your values filled
in. Safe to re-run: everything it finds already installed is skipped.

### The manual way (or when the script stops at a step)

### Ollama + model
```bash
curl -fsSL https://ollama.com/install.sh | sh
ollama pull qwen3:1.7b            # or: ollama pull qwen2.5-coder:1.5b
ollama run qwen3:1.7b "hello"     # sanity check, then Ctrl-D
```
Ollama listens on 127.0.0.1:11434 by default - keep it that way; the tunnel is the
only door in. On a 4 GB Pi, qwen3:1.7b needs ~2 GB; close everything else.
Optional: `sudo systemctl edit ollama` and add `Environment="OLLAMA_KEEP_ALIVE=10m"`
so the model stays warm between requests.

### cloudflared
```bash
curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg \
  | sudo tee /usr/share/keyrings/cloudflare-main.gpg >/dev/null
echo "deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main" \
  | sudo tee /etc/apt/sources.list.d/cloudflared.list
sudo apt update && sudo apt install -y cloudflared

cloudflared tunnel login                       # browser auth, domain must be on CF
cloudflared tunnel create homegpt-llm          # writes ~/.cloudflared/<TUNNEL-ID>.json
sudo mkdir -p /etc/cloudflared
sudo cp ~/.cloudflared/<TUNNEL-ID>.json /etc/cloudflared/homegpt.json
sudo cp ~/.cloudflared/cert.pem /etc/cloudflared/ 2>/dev/null || true
cloudflared tunnel route dns homegpt-llm llm.<your-domain>   # creates the A/CNAME
```

`/etc/cloudflared/config.yml`:
```yaml
tunnel: homegpt-llm
credentials-file: /etc/cloudflared/homegpt.json
ingress:
  - hostname: llm.<your-domain>
    service: http://localhost:11434
    originRequest:
      noTLSVerify: true
  - service: http_status:404
```

System service (the apt package ships the unit; this writes it from config.yml):
```bash
sudo cloudflared service install
sudo systemctl enable --now cloudflared
sudo journalctl -u cloudflared -f        # should say "Registered tunnel connection"
```

### Cloudflare Access service token (gate the tunnel)
1. Zero Trust dashboard -> Networks -> Routes: point the `llm.<your-domain>` tunnel
   hostname to the `homegpt-llm` tunnel (if not automatic).
2. Access -> Applications -> Add: self-hosted, name `homegpt-ollama`,
   domain `llm.<your-domain>`, session duration as you like.
3. Policy: Allow, with ONLY the "Service Auth" method enabled.
4. Access -> Service Auth -> Create a service token. Copy the Token ID
   (`<id>.access`) and the secret (shown once).
5. Test from anywhere:
   ```bash
   curl -s -H "CF-Access-Client-Id: $CF_ID" -H "CF-Access-Client-Secret: $CF_SECRET" \
     https://llm.<your-domain>/api/tags
   ```
   Without the headers you must get a 403 from Access.

## 2. Deploy to Vercel
```bash
npm i -g vercel
cd homegpt
vercel link                       # create/link the project (framework: Other)
vercel env add PI_URL            production   # https://llm.<your-domain>
vercel env add CF_ID             production   # <id>.access
vercel env add CF_SECRET         production   # token secret
vercel env add OLLAMA_MODEL      production   # qwen3:1.7b
vercel env add APP_PASSWORD      production   # your long password
vercel --prod
```
`vercel.json` already sets `maxDuration: 60` and the `/api/(.*) -> /api/index`
rewrite. Optional envs (see .env.example): SEARCH_PROVIDER, TAVILY_API_KEY,
BRAVE_API_KEY, RATE_LIMIT, NUM_CTX, NUM_PREDICT, OLLAMA_THINK.

## 3. Testing checklist
```bash
# 1. Ollama alive on the Pi itself
ssh pi 'curl -s localhost:11434/api/tags | head -c 200'

# 2. tunnel + Access work (from your laptop)
curl -s -H "CF-Access-Client-Id: $CF_ID" -H "CF-Access-Client-Secret: $CF_SECRET" \
  https://llm.<your-domain>/api/tags

# 3. chat through the tunnel (checks the model + streaming)
curl -sN -H "CF-Access-Client-Id: $CF_ID" -H "CF-Access-Client-Secret: $CF_SECRET" \
  https://llm.<your-domain>/api/chat -d '{"model":"qwen3:1.7b","stream":true,
  "messages":[{"role":"user","content":"one-line python hello world"}]}' | head -3

# 4. Vercel function: health, then auth rejection, then a real stream
curl -s https://<app>.vercel.app/api/health
curl -so /dev/null -w "%{http_code}\n" -X POST https://<app>.vercel.app/api/chat \
  -H 'Content-Type: application/json' -d '{"messages":[]}'          # expect 401
curl -sN -X POST https://<app>.vercel.app/api/chat \
  -H 'Content-Type: application/json' -H "X-Auth: $APP_PASSWORD" \
  -d '{"messages":[{"role":"user","content":"what changed in python 3.13?"}]}'
#   -> first line "#SOURCES [...]", then text arriving token by token

# 5. browser: open https://<app>.vercel.app, enter the password, ask something,
#    watch status -> streamed text -> code block with copy button -> sources list.
#    Hit Stop mid-generation; click New chat; reload and confirm history resets.

# 6. failure modes: stop cloudflared on the Pi -> the site should print the
#    "Could not reach the Pi" line instead of hanging forever.
```

## 4. Local development (no Pi needed)
```bash
uv venv --python 3.12 .venv && uv pip install -r requirements.txt
# run any Ollama (or a mock) on localhost:11434, then:
PI_URL=http://127.0.0.1:11434 APP_PASSWORD=devpw .venv/bin/python -m uvicorn api.index:app --port 8000
# open http://127.0.0.1:8000  (the app serves public/ itself when not on Vercel)
```

## 5. Known limitations
- 60 s maxDuration on the free tier: at 3-6 tok/s on a Pi 4 that's ~250-350 tokens
  per reply. NUM_PREDICT=512 is tuned for this; longer answers get cut at the edge.
- Vercel Python streaming: ASGI streaming works on the current runtime, but if you
  ever see the reply arrive all at once, the function is buffering - check region
  and runtime version; worst case the UI still renders, just without the effect.
- Rate limiting and the single-user queue are in-memory per function instance.
  Two concurrent users may land on two instances and hit the Pi simultaneously -
  Ollama will serialize internally but both requests get slow.
- DDG search is keyless and rate-limited; from datacenter IPs it can intermittently
  return nothing (the chat then answers without sources and says so). Tavily/Brave
  env swap fixes this permanently.
- No chat persistence: reload = new chat. History is the last 10 messages, and old
  turns are clipped to 1200 chars to protect the 2048-token context.
- qwen3:1.7b is small: it misquotes, sometimes ignores citations, and its code is
  plausible-not-always-correct. Treat output as drafts.
- The APP_PASSWORD is stored in localStorage and sent in a header - fine for a
  personal site, not a threat model with real adversaries. Rotate it if shared.
- Pi is single-point-of-failure: power cut or SD corruption = chat down (Vercel
  shows a clear error; nothing else breaks).

## 6. Next improvements
1. Tavily or Brave search key (one env var) - reliable, richer snippets.
2. Bigger model when the Pi can handle it: qwen3:4b or qwen2.5-coder:3b
   (4 GB RAM is the ceiling with quantization; consider a Pi 5 / 8 GB).
3. Persist chats in Cloudflare KV / Upstash Redis and add a sidebar of sessions.
4. Real queue + rate limit shared across instances (Upstash) if more than one user.
5. A tiny RAG layer over your own notes/docs alongside web search.
6. PWA manifest + push the model's "sources" into clickable chips with favicons.
7. Move the whole thing behind Cloudflare Access too (your own login page) and
   drop APP_PASSWORD - then even Vercel is unguessable.
