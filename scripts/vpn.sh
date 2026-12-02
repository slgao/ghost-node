#!/usr/bin/env bash
# vpn.sh — Connect to the Ghost Node VPN servers (Linux & macOS).
#
# Pulls credentials from every node, generates one VLESS+REALITY client config
# that load-balances across them, runs the Xray client, and configures the
# system proxy.
#
# Usage:
#   bash scripts/vpn.sh [start|stop|status]
#
# Nodes (SSH aliases from ~/.ssh/config):
#   VPN_SSH_HOSTS="ghost-node-jp1 ghost-node-jp2"   # default: balance across both
#   VPN_SSH_HOST=ghost-node-jp1                     # pin to a single node
#
# Load balancing: each new connection goes to one of the healthy nodes, so a
# browser's many parallel connections spread across them. Every Oracle Always
# Free node is capped at ~50 Mbit/s, so two nodes roughly double the total.
# One single download still rides one node. Xray probes each node every 30s
# and stops sending connections to one that fails — that is the failover.

set -euo pipefail

if [[ -n "${VPN_SSH_HOST:-}" ]]; then
  SSH_HOSTS=("$VPN_SSH_HOST")
else
  read -r -a SSH_HOSTS <<< "${VPN_SSH_HOSTS:-ghost-node-jp1 ghost-node-jp2}"
fi
SOCKS_PORT="10808"
HTTP_PORT="10809"
CONFIG_FILE="$HOME/.vpn/xray-client.json"
XRAY_BIN="$HOME/.vpn/xray"
XRAY_PID_FILE="$HOME/.vpn/xray.pid"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; RED='\033[0;31m'; NC='\033[0m'; BOLD='\033[1m'
info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
die()     { echo -e "${RED}[FAIL]${NC}  $*" >&2; exit 1; }

CMD="${1:-start}"

# ── Helpers ───────────────────────────────────────────────────────────────────

set_proxy() {
  if command -v gsettings &>/dev/null; then
    gsettings set org.gnome.system.proxy mode 'manual'
    gsettings set org.gnome.system.proxy.socks host '127.0.0.1'
    gsettings set org.gnome.system.proxy.socks port "$SOCKS_PORT"
    gsettings set org.gnome.system.proxy ignore-hosts "['localhost', '127.0.0.1', '192.168.*', '10.*']"
    success "System proxy set → 127.0.0.1:$SOCKS_PORT (Firefox will update live)"
  elif command -v networksetup &>/dev/null; then
    local service
    service=$(networksetup -listallnetworkservices 2>/dev/null | grep -iE "wi-fi|wifi|airport" | head -1)
    [[ -z "$service" ]] && { warn "No Wi-Fi service found — set proxy manually"; return; }
    networksetup -setsocksfirewallproxy      "$service" 127.0.0.1 "$SOCKS_PORT"
    networksetup -setsocksfirewallproxystate "$service" on
    networksetup -setproxybypassdomains      "$service" "localhost" "127.0.0.1" "192.168.*" "10.*"
    success "System SOCKS5 proxy set → 127.0.0.1:$SOCKS_PORT (service: $service)"
  else
    warn "No proxy manager found — set SOCKS5 127.0.0.1:$SOCKS_PORT manually"
  fi
}

clear_proxy() {
  if command -v gsettings &>/dev/null; then
    gsettings set org.gnome.system.proxy mode 'none'
    success "System proxy cleared (Firefox updated live)"
  elif command -v networksetup &>/dev/null; then
    local service
    service=$(networksetup -listallnetworkservices 2>/dev/null | grep -iE "wi-fi|wifi|airport" | head -1)
    [[ -z "$service" ]] && return
    networksetup -setsocksfirewallproxystate "$service" off
    success "System proxy cleared"
  fi
}

# Distinct exit IPs over a few fresh connections — with load balancing on,
# more than one means traffic is spreading across nodes.
exit_ips() {
  local i
  for i in 1 2 3 4 5 6; do
    curl -s --max-time 10 --proxy socks5h://127.0.0.1:$SOCKS_PORT https://ifconfig.me 2>/dev/null
    echo
  done | grep -E '^[0-9a-f.:]+$' | sort -u | tr '\n' ' ' | sed 's/ $//'
}

# ── Start ─────────────────────────────────────────────────────────────────────
cmd_start() {
  echo ""
  echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
  echo -e "${BOLD}   Ghost Node VPN — Connecting${NC}"
  echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
  echo ""

  # Stop any existing xray client instance
  if [[ -f "$XRAY_PID_FILE" ]]; then
    kill "$(cat "$XRAY_PID_FILE")" 2>/dev/null || true
    rm -f "$XRAY_PID_FILE"
  fi
  # Also kill any stray Docker-based vpn-client from previous runs
  docker rm -f vpn-client 2>/dev/null || true

  # Kill any other process holding port 10808 or 10809
  for port in $SOCKS_PORT $HTTP_PORT; do
    pid=$(lsof -ti tcp:"$port" 2>/dev/null || true)
    if [[ -n "$pid" ]]; then
      warn "Port $port in use by PID $pid — stopping it..."
      kill "$pid" 2>/dev/null || true
      sleep 1
    fi
  done

  # Fetch credentials from every node; an unreachable node is skipped, not fatal
  OUTBOUNDS=""
  NODE_IPS=()
  BIN_HOST=""
  for host in "${SSH_HOSTS[@]}"; do
    info "Fetching credentials from $host..."
    if ! CREDS=$(ssh -o ConnectTimeout=10 "$host" "sudo cat /root/vpn-server-credentials.env" 2>/dev/null); then
      warn "Cannot reach $host — skipping it (check ~/.ssh/config)"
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
      warn "Incomplete credentials on $host — skipping it"
      continue
    fi

    OUTBOUNDS+="
    {
      \"tag\": \"node-$host\",
      \"protocol\": \"vless\",
      \"settings\": {
        \"vnext\": [
          {
            \"address\": \"$SERVER_IP\",
            \"port\": $VLESS_PORT,
            \"users\": [
              { \"id\": \"$VLESS_UUID\", \"encryption\": \"none\", \"flow\": \"xtls-rprx-vision\" }
            ]
          }
        ]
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
    NODE_IPS+=("$host=$SERVER_IP")
    BIN_HOST="${BIN_HOST:-$host}"
    success "Credentials loaded ($host: $SERVER_IP)"
  done

  [[ ${#NODE_IPS[@]} -gt 0 ]] || die "No node reachable — tried: ${SSH_HOSTS[*]}"

  # Write client config. leastLoad with expected = node count spreads new
  # connections across every node that passes its health probe; roundRobin
  # would keep sending to a dead node, so it is deliberately not used.
  # Chinese sites and the LAN go direct: the nodes refuse to relay traffic back
  # into China (see setup-server.sh). Foreign names resolve over DoH through
  # the tunnel, so the local ISP's resolver never sees them.
  # Listen on 127.0.0.1 only — 0.0.0.0 would be an open proxy to the LAN.
  mkdir -p "$HOME/.vpn"
  : > "$CONFIG_FILE"; chmod 600 "$CONFIG_FILE"   # holds node keys: owner-only
  cat > "$CONFIG_FILE" <<JSON
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "socks5-in",
      "listen": "127.0.0.1",
      "port": $SOCKS_PORT,
      "protocol": "socks",
      "settings": { "auth": "noauth", "udp": true }
    },
    {
      "tag": "http-in",
      "listen": "127.0.0.1",
      "port": $HTTP_PORT,
      "protocol": "http"
    }
  ],
  "dns": {
    "servers": [
      { "address": "223.5.5.5", "domains": ["geosite:cn"], "expectIPs": ["geoip:cn"] },
      "https://1.1.1.1/dns-query",
      "https://8.8.8.8/dns-query"
    ],
    "queryStrategy": "UseIPv4"
  },
  "outbounds": [$OUTBOUNDS
    { "tag": "direct", "protocol": "freedom" }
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
        "strategy": { "type": "leastLoad", "settings": { "expected": ${#NODE_IPS[@]} } }
      }
    ],
    "rules": [
      { "type": "field", "ip": ["223.5.5.5"], "outboundTag": "direct" },
      { "type": "field", "ip": ["1.1.1.1", "8.8.8.8"], "balancerTag": "nodes" },
      { "type": "field", "domain": ["geosite:private", "geosite:cn"], "outboundTag": "direct" },
      { "type": "field", "ip": ["geoip:private", "geoip:cn"], "outboundTag": "direct" },
      { "type": "field", "inboundTag": ["socks5-in", "http-in"], "balancerTag": "nodes" }
    ]
  }
}
JSON

  success "Client config written to $CONFIG_FILE"

  # Download xray binary from server; re-download if version differs from server
  mkdir -p "$HOME/.vpn"
  SSH_HOST="$BIN_HOST"
  SERVER_VER=$(ssh "$SSH_HOST" "/usr/local/xray/xray version 2>/dev/null | head -1 | awk '{print \$2}'" 2>/dev/null || echo "")
  CLIENT_VER=$("$XRAY_BIN" version 2>/dev/null | head -1 | awk '{print $2}' 2>/dev/null || echo "")
  if [[ ! -x "$XRAY_BIN" ]] || [[ -n "$SERVER_VER" && "$SERVER_VER" != "$CLIENT_VER" ]]; then
    info "Downloading xray binary from $SSH_HOST (server: $SERVER_VER, local: ${CLIENT_VER:-none})..."
    scp "$SSH_HOST:/usr/local/xray/xray" "$XRAY_BIN" \
      || die "Could not copy xray from server — check SSH access to $SSH_HOST"
    chmod +x "$XRAY_BIN"
    rm -f "$HOME/.vpn/geoip.dat" "$HOME/.vpn/geosite.dat"   # refresh alongside the binary
    success "xray binary ready at $XRAY_BIN (v${SERVER_VER})"
  fi
  # geoip.dat / geosite.dat drive the China-direct routing; Xray looks for them
  # next to its binary.
  for dat in geoip.dat geosite.dat; do
    if [[ ! -f "$HOME/.vpn/$dat" ]]; then
      scp -q "$SSH_HOST:/usr/local/xray/$dat" "$HOME/.vpn/$dat" \
        || die "Could not copy $dat from $SSH_HOST"
    fi
  done

  # Start xray client in background
  info "Starting xray client..."
  "$XRAY_BIN" run -c "$CONFIG_FILE" > "$HOME/.vpn/xray-client.log" 2>&1 &
  echo $! > "$XRAY_PID_FILE"
  sleep 3

  # Test the tunnel
  info "Testing tunnel..."
  TUNNEL_IP=$(exit_ips)
  if [[ -n "$TUNNEL_IP" ]]; then
    success "Tunnel working — exit IPs: $TUNNEL_IP"
  else
    warn "Tunnel test failed — check logs: $HOME/.vpn/xray-client.log"
  fi

  # Set system proxy
  info "Configuring system proxy..."
  set_proxy

  echo ""
  echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
  echo -e "${GREEN}${BOLD}  VPN connected!${NC}"
  echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
  echo ""
  echo -e "  ${BOLD}Nodes:${NC}         ${NODE_IPS[*]}"
  echo -e "  ${BOLD}Exit IPs seen:${NC} $TUNNEL_IP"
  echo -e "  ${BOLD}SOCKS5:${NC}        127.0.0.1:$SOCKS_PORT"
  echo -e "  ${BOLD}HTTP proxy:${NC}    127.0.0.1:$HTTP_PORT"
  echo ""
  echo -e "  Verify: open ${CYAN}https://ip.sb${NC} in your browser"
  echo -e "  Stop:   ${CYAN}bash scripts/vpn.sh stop${NC}"
  echo ""
}

# ── Stop ──────────────────────────────────────────────────────────────────────
cmd_stop() {
  info "Stopping VPN client..."
  if [[ -f "$XRAY_PID_FILE" ]]; then
    kill "$(cat "$XRAY_PID_FILE")" 2>/dev/null && success "xray stopped" || warn "xray was not running"
    rm -f "$XRAY_PID_FILE"
  else
    warn "No xray PID file found"
  fi
  docker rm -f vpn-client 2>/dev/null || true
  clear_proxy
  echo ""
  echo -e "${BOLD}VPN disconnected.${NC}"
  echo ""
}

# ── Status ────────────────────────────────────────────────────────────────────
cmd_status() {
  echo ""
  if [[ -f "$XRAY_PID_FILE" ]] && kill -0 "$(cat "$XRAY_PID_FILE")" 2>/dev/null; then
    success "VPN client is running (PID $(cat "$XRAY_PID_FILE"))"
    TUNNEL_IP=$(exit_ips)
    echo -e "  Exit IPs: ${CYAN}${TUNNEL_IP:-unreachable}${NC}"
    echo -e "  SOCKS5:  127.0.0.1:$SOCKS_PORT"
  else
    warn "VPN client is NOT running"
    echo -e "  Start:  ${CYAN}bash scripts/vpn.sh start${NC}"
  fi

  echo -e "  Verify in browser: ${CYAN}https://ip.sb${NC} should show one of the exit IPs above"
  echo ""
}

# ── Dispatch ──────────────────────────────────────────────────────────────────
case "$CMD" in
  start)  cmd_start  ;;
  stop)   cmd_stop   ;;
  status) cmd_status ;;
  *)
    echo "Usage: bash scripts/vpn.sh [start|stop|status]"
    exit 1
    ;;
esac
