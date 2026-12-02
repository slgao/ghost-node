#!/usr/bin/env bash
# gen-v2rayng-profile.sh — Build a v2rayNG (Android) custom config that
# load-balances across every Ghost Node server.
#
# Usage:
#   bash scripts/gen-v2rayng-profile.sh                       # jp1 + jp2
#   VPN_SSH_HOSTS="ghost-node-jp1 ghost-node-jp2" bash scripts/gen-v2rayng-profile.sh
#   bash scripts/gen-v2rayng-profile.sh --out ~/Desktop/ghost.json
#
# Import in v2rayNG: "+" → "Import custom config from locally" (or "from
# clipboard"), then select the new entry and connect. v2rayNG's own routing
# settings do not apply to a custom config. The routing lives inside the file:
#   - Chinese sites and LAN go DIRECT (never through the tunnel)
#   - everything else is spread across all healthy nodes (leastLoad balancer,
#     each node health-checked every 30 s, a failed node is skipped; the 10 s
#     probe timeout rides out the multi-second latency spikes seen on the
#     China Telecom 163 route, so one slow probe does not drop a healthy node)
#   - DNS for foreign names is DNS-over-HTTPS through the tunnel, so the local
#     ISP never sees or poisons them; Chinese names use AliDNS directly
#
# The output holds every node's UUID and REALITY key: it is written outside the
# repo with mode 600. Re-run after an IP rotation or adding a node.

set -euo pipefail

OUT="$HOME/.vpn/v2rayng-ghost-node.json"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done
read -r -a SSH_HOSTS <<< "${VPN_SSH_HOSTS:-ghost-node-jp1 ghost-node-jp2}"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; RED='\033[0;31m'; NC='\033[0m'
info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
die()     { echo -e "${RED}[FAIL]${NC}  $*" >&2; exit 1; }

OUTBOUNDS=""
COUNT=0
for host in "${SSH_HOSTS[@]}"; do
  info "Fetching credentials from $host..."
  if ! CREDS=$(ssh -o ConnectTimeout=10 "$host" "sudo cat /root/vpn-server-credentials.env" 2>/dev/null); then
    warn "Cannot reach $host — leaving it out of the profile"
    continue
  fi
  cred() { echo "$CREDS" | grep "^$1=" | cut -d= -f2 | tr -d '"'; }
  SERVER_IP=$(cred SERVER_IP)
  VLESS_PORT=$(cred VLESS_PORT);  VLESS_PORT="${VLESS_PORT:-443}"
  VLESS_UUID=$(cred VLESS_UUID)
  PUBLIC_KEY=$(cred REALITY_PUBLIC_KEY)
  SHORT_ID=$(cred REALITY_SHORT_ID)
  CAMOUFLAGE=$(cred CAMOUFLAGE_DOMAIN); CAMOUFLAGE="${CAMOUFLAGE:-www.apple.com}"
  if [[ -z "$SERVER_IP" || -z "$VLESS_UUID" || -z "$PUBLIC_KEY" || -z "$SHORT_ID" ]]; then
    warn "Incomplete credentials on $host — leaving it out"
    continue
  fi

  OUTBOUNDS+="
    {
      \"tag\": \"node-$host\",
      \"protocol\": \"vless\",
      \"settings\": {
        \"vnext\": [{
          \"address\": \"$SERVER_IP\",
          \"port\": $VLESS_PORT,
          \"users\": [{ \"id\": \"$VLESS_UUID\", \"encryption\": \"none\", \"flow\": \"xtls-rprx-vision\" }]
        }]
      },
      \"streamSettings\": {
        \"network\": \"tcp\",
        \"security\": \"reality\",
        \"realitySettings\": {
          \"serverName\": \"$CAMOUFLAGE\",
          \"fingerprint\": \"chrome\",
          \"publicKey\": \"$PUBLIC_KEY\",
          \"shortId\": \"$SHORT_ID\"
        }
      }
    },"
  COUNT=$((COUNT+1))
  success "$host → $SERVER_IP"
done
[[ $COUNT -gt 0 ]] || die "No node reachable — tried: ${SSH_HOSTS[*]}"

mkdir -p "$(dirname "$OUT")"
umask 077
cat > "$OUT" <<JSON
{
  "remarks": "Ghost Node (load balanced, $COUNT nodes)",
  "log": { "loglevel": "warning" },
  "dns": {
    "servers": [
      { "address": "223.5.5.5", "domains": ["geosite:cn"], "expectIPs": ["geoip:cn"] },
      "https://1.1.1.1/dns-query",
      "https://8.8.8.8/dns-query"
    ],
    "queryStrategy": "UseIPv4"
  },
  "inbounds": [
    {
      "tag": "socks",
      "listen": "127.0.0.1",
      "port": 10808,
      "protocol": "socks",
      "settings": { "auth": "noauth", "udp": true },
      "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"], "routeOnly": true }
    },
    {
      "tag": "http",
      "listen": "127.0.0.1",
      "port": 10809,
      "protocol": "http"
    }
  ],
  "outbounds": [$OUTBOUNDS
    { "tag": "direct", "protocol": "freedom" },
    { "tag": "block",  "protocol": "blackhole" },
    { "tag": "dns-out", "protocol": "dns" }
  ],
  "burstObservatory": {
    "subjectSelector": ["node-"],
    "pingConfig": {
      "destination": "https://www.google.com/generate_204",
      "interval": "30s",
      "timeout": "10s",
      "sampling": 3
    }
  },
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "balancers": [
      {
        "tag": "nodes",
        "selector": ["node-"],
        "strategy": { "type": "leastLoad", "settings": { "expected": $COUNT } }
      }
    ],
    "rules": [
      { "type": "field", "inboundTag": ["socks"], "port": "53", "network": "udp", "outboundTag": "dns-out" },
      { "type": "field", "ip": ["223.5.5.5"], "outboundTag": "direct" },
      { "type": "field", "ip": ["1.1.1.1", "8.8.8.8"], "balancerTag": "nodes" },
      { "type": "field", "protocol": ["bittorrent"], "outboundTag": "direct" },
      { "type": "field", "domain": ["geosite:private", "geosite:cn"], "outboundTag": "direct" },
      { "type": "field", "ip": ["geoip:private", "geoip:cn"], "outboundTag": "direct" },
      { "type": "field", "network": "tcp,udp", "balancerTag": "nodes" }
    ]
  }
}
JSON
chmod 600 "$OUT"

if command -v jq &>/dev/null; then jq -e . "$OUT" >/dev/null || die "Generated JSON is invalid"; fi
if [[ -x "$HOME/.vpn/xray" ]] && [[ -f "$HOME/.vpn/geosite.dat" ]]; then
  XRAY_LOCATION_ASSET="$HOME/.vpn" "$HOME/.vpn/xray" run -test -c "$OUT" >/dev/null \
    || die "Xray rejected the generated config"
  success "Validated with $("$HOME/.vpn/xray" version | head -1 | awk '{print $1, $2}')"
fi

echo ""
success "v2rayNG profile written: $OUT  ($COUNT nodes, mode 600)"
echo ""
echo "  Import on the phone (do this BEFORE entering China):"
echo "    1. Send the file to the phone over a private channel (USB cable, or"
echo "       AirDrop/LocalSend on your own network). Do not paste it into chat"
echo "       apps or email — it holds your node keys."
echo "    2. v2rayNG → + → Import custom config from locally → pick the file"
echo "    3. Tap the new 'Ghost Node (load balanced)' entry → connect"
echo "    4. Settings: leave 'Local DNS' and 'Fake DNS' off; the file handles DNS."
echo ""
