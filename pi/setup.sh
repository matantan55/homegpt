#!/usr/bin/env bash
# ============================================================================
# HomeGPT - Raspberry Pi installer (run ON the Pi; plain SSH is fine)
#
#   curl -fsSL https://raw.githubusercontent.com/matantan55/homegpt/master/pi/setup.sh | bash
#   -- or, after cloning this repo:  bash pi/setup.sh
#
# Does everything non-secret on the Pi:
#   1. installs Ollama (skips if present) + keeps the model warm
#   2. pulls your model
#   3. installs cloudflared from Cloudflare's apt repo
#   4. creates the tunnel, routes DNS, writes /etc/cloudflared/config.yml
#   5. installs the systemd service and verifies it
#
# Interactive pauses are only: Cloudflare login (URL you open in any
# browser), the hostname, and sudo prompts. The Cloudflare Access service
# token still happens in the dashboard - the script prints exact steps.
# ============================================================================
set -euo pipefail

MODEL_DEFAULT="qwen3:1.7b"
TUNNEL_NAME="homegpt-llm"

log() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
die() { printf '\n\033[1;31m!! %s\033[0m\n' "$*" >&2; exit 1; }

[ "$(id -u)" != 0 ] || die "Run as your normal user (the script uses sudo itself)."
command -v curl >/dev/null || die "curl missing: sudo apt install curl"

# ---------------------------------------------------------------- 1. Ollama
if command -v ollama >/dev/null; then
  log "Ollama already installed: $(ollama --version 2>/dev/null || echo '?')"
else
  log "Installing Ollama..."
  curl -fsSL https://ollama.com/install.sh | sh
fi

# keep the model loaded 10 min between requests (big win on a Pi 4)
log "Setting OLLAMA_KEEP_ALIVE=10m for the ollama service..."
sudo mkdir -p /etc/systemd/system/ollama.service.d
printf '[Service]\nEnvironment="OLLAMA_KEEP_ALIVE=10m"\n' \
  | sudo tee /etc/systemd/system/ollama.service.d/keepalive.conf >/dev/null
sudo systemctl daemon-reload && sudo systemctl restart ollama || true

# ---------------------------------------------------------------- 2. model
read -rp "Model to pull [Enter = $MODEL_DEFAULT]: " MODEL
MODEL=${MODEL:-$MODEL_DEFAULT}
log "Pulling $MODEL (this downloads ~1-2 GB and takes a few minutes)..."
ollama pull "$MODEL"

# ------------------------------------------------------------- 3. cloudflared
if command -v cloudflared >/dev/null; then
  log "cloudflared already installed: $(cloudflared --version)"
else
  log "Installing cloudflared from Cloudflare's apt repo..."
  curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg \
    | sudo tee /usr/share/keyrings/cloudflare-main.gpg >/dev/null
  echo "deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main" \
    | sudo tee /etc/apt/sources.list.d/cloudflared.list >/dev/null
  sudo apt-get update -qq
  sudo apt-get install -y cloudflared
fi

# ------------------------------------------------------------------ 4. tunnel
log "Your domain must already be on Cloudflare (free plan is fine)."
if [ -f "$HOME/.cloudflared/cert.pem" ]; then
  log "Already logged in to Cloudflare (cert.pem found) - skipping login."
else
  log "Opening Cloudflare login: a URL will print below. Open it in ANY
    browser (your laptop is fine), log in, and pick your domain."
  cloudflared tunnel login
  [ -f "$HOME/.cloudflared/cert.pem" ] || die "Login did not complete (no cert.pem)."
fi

read -rp "Public hostname for the tunnel (e.g. llm.example.com): " HOST
[ -n "${HOST:-}" ] || die "Hostname required."

if cloudflared tunnel list | grep -qw "$TUNNEL_NAME"; then
  log "Tunnel '$TUNNEL_NAME' already exists - reusing it."
else
  log "Creating tunnel '$TUNNEL_NAME'..."
  cloudflared tunnel create "$TUNNEL_NAME"
fi
TUNNEL_ID=$(cloudflared tunnel list -O | awk -v n="$TUNNEL_NAME" '$2==n {print $1}' | head -1)
[ -n "$TUNNEL_ID" ] || die "Could not resolve the tunnel id for $TUNNEL_NAME."

log "Routing DNS: $HOST -> tunnel..."
if ! cloudflared tunnel route dns "$TUNNEL_NAME" "$HOST"; then
  log "DNS route failed - add this CNAME manually in the Cloudflare dashboard:
      $HOST  ->  $TUNNEL_ID.cfargotunnel.com  (proxied)"
fi

log "Writing /etc/cloudflared/config.yml..."
sudo mkdir -p /etc/cloudflared
sudo cp "$HOME/.cloudflared/$TUNNEL_ID.json" /etc/cloudflared/homegpt.json
sudo chmod 600 /etc/cloudflared/homegpt.json
sudo cp "$HOME/.cloudflared/cert.pem" /etc/cloudflared/ 2>/dev/null || true
sudo tee /etc/cloudflared/config.yml >/dev/null <<EOF
tunnel: $TUNNEL_ID
credentials-file: /etc/cloudflared/homegpt.json

ingress:
  - hostname: $HOST
    service: http://localhost:11434
  - service: http_status:404
EOF

# ----------------------------------------------------------------- 5. service
log "Installing and starting the systemd service..."
sudo cloudflared service install
sudo systemctl enable --now cloudflared
sleep 3
systemctl is-active --quiet cloudflared \
  || die "cloudflared failed to start - check: sudo journalctl -u cloudflared -n 50"
log "cloudflared is running."

log "Quick check (a 403 from Cloudflare Access is EXPECTED and means OK):"
sleep 2
curl -sI "https://$HOST/api/tags" 2>/dev/null | head -1 || true

cat <<EOF

==================== NEXT: Cloudflare Access (browser, ~2 min) ====================
 1. https://one.dash.cloudflare.com -> Zero Trust -> Access -> Applications
      -> Add application -> Self-hosted
      Session name: homegpt-ollama   |   Domain: ${HOST}   (path: leave as default)
 2. Policy: Action = Allow, and ONLY the "Service Auth" method enabled.
 3. Access -> Service Auth -> Create a service token.
      Copy the Token ID (ends in .access) and the Secret (shown ONCE).

 Then from your computer (Vercel):
      vercel env add PI_URL         production   # https://${HOST}
      vercel env add OLLAMA_MODEL   production   # ${MODEL}
      vercel env add CF_ID          production   # <Token ID>
      vercel env add CF_SECRET      production   # <Secret>
      vercel env add APP_PASSWORD   production   # <your login password>

 Test the tunnel + token from anywhere:
      curl -s -H "CF-Access-Client-Id: <ID>" -H "CF-Access-Client-Secret: <SECRET>" \\
        https://${HOST}/api/tags
====================================================================================
EOF
