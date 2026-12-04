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
#
# Offline (e.g. inside China, where SSH to the nodes may fail): every
# successful fetch saves that node's client credentials to ~/.vpn/nodes/.
# When a node is unreachable over SSH its saved credentials are used instead,
# so both balanced and single-node mode work with no SSH at all.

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
NODE_CACHE="$HOME/.vpn/nodes"   # per-node client credentials, for offline starts

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; RED='\033[0;31m'; NC='\033[0m'; BOLD='\033[1m'
info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
die()     { echo -e "${RED}[FAIL]${NC}  $*" >&2; exit 1; }

CMD="${1:-start}"

# ── Helpers ───────────────────────────────────────────────────────────────────

set_proxy() {
  # Linux only: Homebrew installs gsettings on macOS too, where it changes nothing.
  if [[ "$(uname -s)" == Linux ]] && command -v gsettings &>/dev/null; then
    gsettings set org.gnome.system.proxy mode 'manual'
    gsettings set org.gnome.system.proxy.socks host '127.0.0.1'
    gsettings set org.gnome.system.proxy.socks port "$SOCKS_PORT"
    gsettings set org.gnome.system.proxy ignore-hosts "['localhost', '127.0.0.1', '192.168.*', '10.*']"
    success "System proxy set → 127.0.0.1:$SOCKS_PORT (Firefox will update live)"
  elif command -v networksetup &>/dev/null; then
    # Every enabled service, not just Wi-Fi: macOS applies the proxy of the
    # service that carries the traffic, so a Mac on Ethernet or a USB adapter
    # would otherwise bypass the tunnel without any error.
    local service done_list=()
    while IFS= read -r service; do
      networksetup -setsocksfirewallproxy      "$service" 127.0.0.1 "$SOCKS_PORT" || continue
      networksetup -setsocksfirewallproxystate "$service" on                      || continue
      networksetup -setproxybypassdomains      "$service" "localhost" "127.0.0.1" "192.168.*" "10.*" || true
      done_list+=("$service")
    done < <(mac_services)
    [[ ${#done_list[@]} -gt 0 ]] || { warn "Could not set the proxy on any network service — set SOCKS5 127.0.0.1:$SOCKS_PORT manually"; return; }
    # Check what macOS will actually use, rather than trusting the calls above.
    if scutil --proxy | grep -q "SOCKSEnable : 1"; then
      success "System SOCKS5 proxy set → 127.0.0.1:$SOCKS_PORT (services: ${done_list[*]})"
    else
      warn "Proxy written to ${done_list[*]}, but macOS does not report it active — check System Settings → Network → Proxies"
    fi
  else
    warn "No proxy manager found — set SOCKS5 127.0.0.1:$SOCKS_PORT manually"
  fi
}

clear_proxy() {
  # Linux only: Homebrew installs gsettings on macOS too, where it changes nothing.
  if [[ "$(uname -s)" == Linux ]] && command -v gsettings &>/dev/null; then
    gsettings set org.gnome.system.proxy mode 'none'
    success "System proxy cleared (Firefox updated live)"
  elif command -v networksetup &>/dev/null; then
    # Only turn off the proxy this script set (127.0.0.1:$SOCKS_PORT), so a
    # proxy configured for some other purpose on another service is left alone.
    local service
    while IFS= read -r service; do
      networksetup -getsocksfirewallproxy "$service" 2>/dev/null \
        | grep -q "^Server: 127.0.0.1$" || continue
      networksetup -setsocksfirewallproxystate "$service" off || true
    done < <(mac_services)
    success "System proxy cleared"
  fi
}

# Enabled macOS network services (the first line is a header; disabled ones
# are prefixed with "*").
mac_services() {
  networksetup -listallnetworkservices 2>/dev/null | tail -n +2 | grep -v '^\*'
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

# Make sure ~/.vpn holds an Xray that runs on THIS machine, at the nodes'
# version, plus geoip.dat/geosite.dat for the China-direct routing.
#   Linux x86_64 — copied from the node over SSH (same binary, no GitHub).
#   macOS / ARM  — the node's Linux binary cannot run here, so the official
#                  release for the node's version is downloaded from GitHub and
#                  its SHA-256 checked. Run once BEFORE travelling: GitHub is
#                  often unreachable from China. Later starts reuse it offline.
install_xray() {
  local host="$1" want="" have="" asset="" tmp
  [[ -n "$host" ]] && want=$(ssh -o ConnectTimeout=10 "$host" \
    "/usr/local/xray/xray version 2>/dev/null | head -1 | awk '{print \$2}'" 2>/dev/null || true)
  have=$("$XRAY_BIN" version 2>/dev/null | head -1 | awk '{print $2}' || true)

  if [[ -n "$have" && ( -z "$want" || "$want" == "$have" ) ]] \
     && [[ -f "$HOME/.vpn/geoip.dat" && -f "$HOME/.vpn/geosite.dat" ]]; then
    return 0
  fi
  [[ -n "$want" ]] || die "No working xray in $HOME/.vpn and no node reachable to learn its version"

  case "$(uname -s)-$(uname -m)" in
    Linux-x86_64)
      info "Copying xray $want from $host (local: ${have:-none})..."
      scp -q "$host:/usr/local/xray/xray" "$XRAY_BIN" || die "Could not copy xray from $host"
      chmod +x "$XRAY_BIN"
      local dat
      for dat in geoip.dat geosite.dat; do
        scp -q "$host:/usr/local/xray/$dat" "$HOME/.vpn/$dat" || die "Could not copy $dat from $host"
      done
      success "xray $want ready at $XRAY_BIN"
      return 0 ;;
    Darwin-arm64)               asset="macos-arm64-v8a" ;;
    Darwin-x86_64)              asset="macos-64" ;;
    Linux-aarch64|Linux-arm64)  asset="linux-arm64-v8a" ;;
    *) die "No Xray build mapped for $(uname -s) $(uname -m)" ;;
  esac

  local url="https://github.com/XTLS/Xray-core/releases/download/v$want/Xray-$asset.zip"
  info "Downloading xray $want for $(uname -s) $(uname -m) (local: ${have:-none})..."
  tmp=$(mktemp -d)
  curl -fsSL --max-time 180 -o "$tmp/xray.zip" "$url" \
    && curl -fsSL --max-time 30 -o "$tmp/xray.zip.dgst" "$url.dgst" \
    || { rm -rf "$tmp"; die "Download failed: $url (GitHub is often blocked in China — run this before travelling)"; }

  local expect got
  expect=$(grep '^SHA2-256=' "$tmp/xray.zip.dgst" | awk '{print $2}')
  if command -v sha256sum &>/dev/null; then got=$(sha256sum "$tmp/xray.zip" | awk '{print $1}')
  else got=$(shasum -a 256 "$tmp/xray.zip" | awk '{print $1}'); fi
  [[ -n "$expect" && "$expect" == "$got" ]] \
    || { rm -rf "$tmp"; die "Checksum mismatch for $url — refusing to install"; }

  unzip -oq "$tmp/xray.zip" xray geoip.dat geosite.dat -d "$HOME/.vpn" \
    || { rm -rf "$tmp"; die "Could not unpack $url"; }
  rm -rf "$tmp"
  chmod +x "$XRAY_BIN"
  success "xray $want ready at $XRAY_BIN (checksum verified)"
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

  # Fetch credentials from every node over SSH. Each fetch is saved (client
  # fields only — the node's file also holds its REALITY *private* key, which
  # never leaves the node). An unreachable node falls back to its saved copy;
  # with no saved copy it is skipped, not fatal.
  OUTBOUNDS=""
  NODE_IPS=()
  BIN_HOST=""
  mkdir -p "$NODE_CACHE"; chmod 700 "$NODE_CACHE"
  for host in "${SSH_HOSTS[@]}"; do
    info "Fetching credentials from $host..."
    cache="$NODE_CACHE/$host.env"
    if CREDS=$(ssh -o ConnectTimeout=10 "$host" "sudo cat /root/vpn-server-credentials.env" 2>/dev/null); then
      CREDS=$(echo "$CREDS" | grep -E '^(SERVER_IP|VLESS_PORT|VLESS_UUID|REALITY_PUBLIC_KEY|REALITY_SHORT_ID|CAMOUFLAGE_DOMAIN)=' || true)
      : > "$cache"; chmod 600 "$cache"
      echo "$CREDS" > "$cache"
      BIN_HOST="${BIN_HOST:-$host}"
    elif [[ -s "$cache" ]]; then
      CREDS=$(cat "$cache")
      warn "Cannot reach $host over SSH — using its saved credentials"
    else
      warn "Cannot reach $host and nothing saved for it — skipping it (check ~/.ssh/config)"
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
    success "Credentials loaded ($host: $SERVER_IP)"
  done

  [[ ${#NODE_IPS[@]} -gt 0 ]] \
    || die "No node usable — none reachable over SSH and none saved in $NODE_CACHE (tried: ${SSH_HOSTS[*]}). Run start once where SSH works."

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

  install_xray "$BIN_HOST"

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
