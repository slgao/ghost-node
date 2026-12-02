#!/usr/bin/env bash
# setup-server.sh — Deploy Xray + VPN node-agent on a fresh Ubuntu/Debian VPS.
#
# Usage (run AS ROOT on the remote server):
#   curl -sSL https://raw.githubusercontent.com/your-org/vpn/main/scripts/setup-server.sh | \
#     CONTROL_PLANE=https://api.yourdomain.com \
#     ADMIN_TOKEN=<your-admin-jwt> \
#     bash
#
# Or interactively:
#   scp scripts/setup-server.sh root@YOUR_SERVER_IP:/tmp/
#   ssh root@YOUR_SERVER_IP "CONTROL_PLANE=... ADMIN_TOKEN=... bash /tmp/setup-server.sh"

set -euo pipefail

# ── Config (override via env) ──────────────────────────────────────────────
CONTROL_PLANE="${CONTROL_PLANE:-http://localhost:8080}"
ADMIN_TOKEN="${ADMIN_TOKEN:-}"
# v26.10.21 is an upstream emergency security release: it drops three root CAs
# whose intermediates had crackable private keys, and is built with Go 1.27.3 so
# the bad certs are filtered even when the OS CA store lags. Note that v26.10.10
# and v26.10.17 were withdrawn upstream — pin, do not track "latest".
XRAY_VERSION="${XRAY_VERSION:-26.10.21}"
AGENT_VERSION="${AGENT_VERSION:-latest}"
VLESS_PORT="${VLESS_PORT:-443}"
CAMOUFLAGE_DOMAIN="${CAMOUFLAGE_DOMAIN:-www.apple.com}"  # impersonated domain for REALITY (apple.com is more permissive than microsoft.com with xray's uTLS chrome fingerprint)

# ── Colours ────────────────────────────────────────────────────────────────
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; RED='\033[0;31m'; NC='\033[0m'; BOLD='\033[1m'
info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
die()     { echo -e "${RED}[FAIL]${NC}  $*" >&2; exit 1; }

echo ""
echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${BOLD}   VPN Platform — Server Setup${NC}"
echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""

# ── Prereqs ────────────────────────────────────────────────────────────────
[[ $(id -u) -eq 0 ]] || die "Run as root"
command -v curl  >/dev/null || die "curl required"
command -v unzip >/dev/null 2>&1 || apt-get install -y unzip -qq

# Detect public IP
SERVER_IP=$(curl -4 -s --max-time 5 ifconfig.me || curl -4 -s --max-time 5 api.ipify.org || hostname -I | awk '{print $1}')
info "Server public IP: $SERVER_IP"

# ── 1. System hardening ────────────────────────────────────────────────────
info "Updating system packages..."
apt-get update -qq && apt-get upgrade -y -qq

info "Applying network tuning..."
# Written to sysctl.d rather than appended to sysctl.conf so re-running this
# script is idempotent and the settings are easy to inspect or remove.
#
# Note what is deliberately absent: enlarged tcp_rmem/tcp_wmem. An Oracle
# Always Free instance is capped around 50 Mbit/s, where even a 200ms path
# needs only ~1.2 MB in flight and the 4 MB default is already ample. Bigger
# buffers would cost RAM on a 1 GB box and buy nothing.
cat > /etc/sysctl.d/99-ghost-node.conf <<'SYSCTL'
# Ghost Node VPN tuning — installed by setup-server.sh

# BBR paired with fq. Pinned here so a kernel upgrade cannot quietly revert it.
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# Do not reset the congestion window after an idle gap. VPN browsing traffic is
# bursty; without this every pause re-ramps from scratch, which is the most
# noticeable latency penalty on a long-RTT path.
net.ipv4.tcp_slow_start_after_idle = 0

# Oracle sets a 9000-byte MTU on the VNIC. If any hop toward the client drops
# oversized packets without returning ICMP "fragmentation needed" — common on
# censored paths — large transfers stall forever. Probing detects that and
# lowers the MSS instead of hanging.
net.ipv4.tcp_mtu_probing = 1

# Cap the un-sent queue per socket so a bulk upload cannot build a deep local
# queue ahead of latency-sensitive traffic.
net.ipv4.tcp_notsent_lowat = 131072

# Prefer RAM over swap; swap here is an OOM backstop, not working memory.
vm.swappiness = 10
SYSCTL
sysctl -p /etc/sysctl.d/99-ghost-node.conf >/dev/null 2>&1 || \
  warn "some sysctl keys were not accepted by this kernel"
success "Network tuning applied (BBR + fq, no slow-start-after-idle, MTU probing)"

info "Capping systemd journal size..."
# Journals grow to 10% of the disk by default — on a long-lived node that
# reaches a gigabyte and journald becomes the largest resident process.
mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/99-ghost-node.conf <<'JOURNALD'
[Journal]
SystemMaxUse=100M
SystemMaxFileSize=20M
RuntimeMaxUse=32M
MaxRetentionSec=2week
JOURNALD
systemctl restart systemd-journald 2>/dev/null || true
success "Journal capped at 100M"

info "Freeing memory from unused services..."
# Left running on purpose:
#   iscsid, multipathd  - Oracle attaches the boot volume over iSCSI
#   oracle-cloud-agent  - reports the CPU metrics Oracle uses to decide whether
#                         an Always Free instance is idle; idle ones can be
#                         reclaimed, so this one stays
MASKED=""
for svc in fwupd.service fwupd-refresh.service fwupd-refresh.timer \
           packagekit.service udisks2.service ModemManager.service; do
  if systemctl cat "$svc" >/dev/null 2>&1; then
    systemctl disable --now "$svc" >/dev/null 2>&1 || true
    if systemctl mask "$svc" >/dev/null 2>&1; then
      MASKED="$MASKED ${svc%.service}"
    fi
  fi
done
for svc in rpcbind.service rpcbind.socket rpcbind.target; do
  if systemctl cat "$svc" >/dev/null 2>&1; then
    systemctl disable --now "$svc" >/dev/null 2>&1 || true
  fi
done
success "Disabled:${MASKED:- (none present)} rpcbind"

info "Ensuring swap exists..."
# 1 GB of RAM with no swap means any spike is an OOM kill.
if [[ $(swapon --show --noheadings 2>/dev/null | wc -l) -eq 0 ]]; then
  if fallocate -l 1G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none; then
    chmod 600 /swapfile
    if mkswap /swapfile >/dev/null 2>&1 && swapon /swapfile 2>/dev/null; then
      grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
      success "Created 1G swapfile"
    else
      rm -f /swapfile
      warn "Could not enable swap — continuing without it"
    fi
  else
    warn "Could not create swapfile — continuing without swap"
  fi
else
  success "Swap already present"
fi

info "Configuring UFW firewall..."
apt-get install -y -qq ufw
ufw --force reset
ufw default deny incoming
ufw default allow outgoing
ufw allow ssh
ufw allow "$VLESS_PORT"/tcp   # VLESS+REALITY
# Open nothing else: every extra open port is one more thing a scan can
# fingerprint. Add 8443/tcp (WS+TLS) or 443/udp (Hysteria2) only when one of
# those inbounds is actually configured.
ufw --force enable
success "Firewall configured (ports: 22, $VLESS_PORT/tcp)"

# Oracle Cloud Ubuntu images ship with a hard REJECT rule in iptables that sits
# above UFW's chains and blocks all new inbound connections except port 22.
# Remove it and persist the change so reboots don't bring it back.
if iptables -L INPUT -n | grep -q "reject-with icmp-host-prohibited"; then
  while iptables -D INPUT -j REJECT --reject-with icmp-host-prohibited 2>/dev/null; do :; done
  success "Removed Oracle default REJECT rule from iptables INPUT chain"
fi
# Persist iptables so the REJECT rule can't come back after reboot.
apt-get install -y -qq iptables-persistent
netfilter-persistent save
success "iptables rules persisted (Oracle REJECT rule will not return after reboot)"

# ── 2. Install Xray ────────────────────────────────────────────────────────
XRAY_DIR="/usr/local/xray"
info "Installing Xray $XRAY_VERSION..."
mkdir -p "$XRAY_DIR"
ARCH=$(uname -m)
case "$ARCH" in
  x86_64) XA="64" ;;
  aarch64) XA="arm64-v8a" ;;
  *) die "Unsupported arch: $ARCH" ;;
esac
XRAY_URL="https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VERSION}/Xray-linux-${XA}.zip"
curl -sL "$XRAY_URL" -o /tmp/xray.zip
unzip -q -o /tmp/xray.zip -d "$XRAY_DIR"
chmod +x "$XRAY_DIR/xray"
ln -sf "$XRAY_DIR/xray" /usr/local/bin/xray
success "Xray installed: $(xray version | head -1)"

# ── 3. Generate REALITY keys ───────────────────────────────────────────────
info "Generating REALITY key pair..."
KEY_OUTPUT=$(xray x25519)
REALITY_PRIVATE_KEY=$(echo "$KEY_OUTPUT" | grep "Private key:" | awk '{print $3}')
REALITY_PUBLIC_KEY=$(echo  "$KEY_OUTPUT" | grep "Public key:"  | awk '{print $3}')
REALITY_SHORT_ID=$(openssl rand -hex 8)
VLESS_UUID=$(xray uuid)

success "REALITY private key: ${REALITY_PRIVATE_KEY:0:10}..."
success "REALITY public key:  ${REALITY_PUBLIC_KEY:0:10}..."
success "VLESS UUID:          $VLESS_UUID"
success "Short ID:            $REALITY_SHORT_ID"

# ── 4. Write Xray config: VLESS+REALITY (primary) ─────────────────────────
XRAY_CONFIG_DIR="/etc/xray"
mkdir -p "$XRAY_CONFIG_DIR"

# Routing blocks traffic back into China: clients route Chinese sites
# directly, so a China-bound connection arriving here means a misconfigured
# client. A foreign VPS that relays users back into China is also a known
# detection signal. BitTorrent is blocked because copyright complaints are the
# usual way a cloud provider ends up suspending the account.
info "Writing Xray REALITY config..."
cat > "$XRAY_CONFIG_DIR/config.json" <<EOF
{
  "log": {
    "loglevel": "warning",
    "access": "/var/log/xray/access.log",
    "error":  "/var/log/xray/error.log"
  },
  "inbounds": [
    {
      "listen": "0.0.0.0",
      "port": $VLESS_PORT,
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "$VLESS_UUID",
            "flow": "xtls-rprx-vision"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "$CAMOUFLAGE_DOMAIN:443",
          "serverNames": ["$CAMOUFLAGE_DOMAIN"],
          "privateKey": "$REALITY_PRIVATE_KEY",
          "shortIds": ["$REALITY_SHORT_ID"]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"]
      }
    },
    {
      "listen": "127.0.0.1",
      "port": 10085,
      "protocol": "dokodemo-door",
      "settings": { "address": "127.0.0.1" },
      "tag": "api"
    }
  ],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "block" }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      { "type": "field", "ip": ["geoip:private"],     "outboundTag": "block" },
      { "type": "field", "protocol": ["bittorrent"],   "outboundTag": "block" },
      { "type": "field", "domain": ["geosite:cn"],     "outboundTag": "block" },
      { "type": "field", "ip": ["geoip:cn"],           "outboundTag": "block" }
    ]
  },
  "api": {
    "tag": "api",
    "services": ["HandlerService", "StatsService", "LoggerService"]
  },
  "stats": {},
  "policy": {
    "levels": { "0": { "statsUserUplink": true, "statsUserDownlink": true } },
    "system": { "statsInboundUplink": true, "statsInboundDownlink": true }
  }
}
EOF
chmod 600 "$XRAY_CONFIG_DIR/config.json"   # holds the REALITY private key
mkdir -p /var/log/xray
success "Xray config written to $XRAY_CONFIG_DIR/config.json"

# Rotate the access log. Without this it grows without bound — the traffic
# report reads rotated and gzipped files, so no history is lost.
# copytruncate because Xray holds the file open and has no reopen signal:
# renaming the file would leave it writing to a deleted inode.
cat > /etc/logrotate.d/xray <<'LOGROTATE'
/var/log/xray/*.log {
    daily
    rotate 7
    maxsize 20M
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
    create 0640 root root
}
LOGROTATE
success "Log rotation configured (daily, 7 days, 20M cap)"

# ── 5. Create Xray systemd service ────────────────────────────────────────
cat > /etc/systemd/system/xray.service <<EOF
[Unit]
Description=Xray Service
After=network.target

[Service]
User=root
ExecStart=/usr/local/bin/xray run -c /etc/xray/config.json
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now xray
sleep 2
if systemctl is-active --quiet xray; then
  success "Xray service running"
else
  die "Xray failed to start. Check: journalctl -u xray -n 50"
fi

# ── 6. Save credentials to a local file ───────────────────────────────────
CREDS_FILE="/root/vpn-server-credentials.env"
cat > "$CREDS_FILE" <<EOF
# VPN Server Credentials — generated $(date -u)
SERVER_IP=$SERVER_IP
VLESS_PORT=$VLESS_PORT
VLESS_UUID=$VLESS_UUID
REALITY_PUBLIC_KEY=$REALITY_PUBLIC_KEY
REALITY_PRIVATE_KEY=$REALITY_PRIVATE_KEY
REALITY_SHORT_ID=$REALITY_SHORT_ID
CAMOUFLAGE_DOMAIN=$CAMOUFLAGE_DOMAIN
EOF
chmod 600 "$CREDS_FILE"
success "Credentials saved to $CREDS_FILE"

# ── 7. Register node with control plane ───────────────────────────────────
if [[ -n "$ADMIN_TOKEN" && -n "$CONTROL_PLANE" ]]; then
  info "Registering node with control plane at $CONTROL_PLANE..."
  REGION=$(curl -s --max-time 5 "https://ipapi.co/$SERVER_IP/region/" 2>/dev/null || echo "unknown")
  COUNTRY=$(curl -s --max-time 5 "https://ipapi.co/$SERVER_IP/country/" 2>/dev/null || echo "unknown")
  HOSTNAME=$(hostname)

  NODE_RESP=$(curl -s -w "\n%{http_code}" -X POST "$CONTROL_PLANE/api/v1/admin/nodes" \
    -H "Authorization: Bearer $ADMIN_TOKEN" \
    -H "Content-Type: application/json" \
    -d "{\"name\":\"$HOSTNAME\",\"address\":\"$SERVER_IP\",\"region\":\"$REGION\",\"country\":\"$COUNTRY\"}")
  HTTP_CODE=$(echo "$NODE_RESP" | tail -1)
  NODE_BODY=$(echo "$NODE_RESP" | sed '$d')

  if [[ "$HTTP_CODE" == "201" ]]; then
    NODE_ID=$(echo "$NODE_BODY" | python3 -c "import sys,json; print(json.load(sys.stdin)['node']['id'])" 2>/dev/null || echo "")
    echo "NODE_ID=$NODE_ID" >> "$CREDS_FILE"
    success "Node registered: ID=$NODE_ID"

    # Register the transport profile
    curl -s -X POST "$CONTROL_PLANE/api/v1/admin/nodes/$NODE_ID/transports" \
      -H "Authorization: Bearer $ADMIN_TOKEN" \
      -H "Content-Type: application/json" \
      -d "{
        \"type\": \"xray\",
        \"port\": $VLESS_PORT,
        \"priority\": 10,
        \"config\": {
          \"protocol\": \"vless\",
          \"transport\": \"reality\",
          \"uuid\": \"$VLESS_UUID\",
          \"public_key\": \"$REALITY_PUBLIC_KEY\",
          \"short_id\": \"$REALITY_SHORT_ID\",
          \"server_name\": \"$CAMOUFLAGE_DOMAIN\",
          \"flow\": \"xtls-rprx-vision\"
        }
      }" > /dev/null
    success "Transport profile registered"
  else
    warn "Node registration returned HTTP $HTTP_CODE — register manually via admin API"
  fi
else
  warn "ADMIN_TOKEN not set — skipping control-plane registration"
  warn "Register manually: POST $CONTROL_PLANE/api/v1/admin/nodes"
fi

# ── 8. Print client connection info ───────────────────────────────────────
VLESS_URI="vless://${VLESS_UUID}@${SERVER_IP}:${VLESS_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${CAMOUFLAGE_DOMAIN}&fp=chrome&pbk=${REALITY_PUBLIC_KEY}&sid=${REALITY_SHORT_ID}&type=tcp&headerType=none#VPNPlatform-$(hostname)"

echo ""
echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${GREEN}${BOLD}  SERVER SETUP COMPLETE${NC}"
echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""
echo -e "  ${BOLD}Server IP:${NC}        $SERVER_IP"
echo -e "  ${BOLD}Protocol:${NC}         VLESS + REALITY (port $VLESS_PORT)"
echo -e "  ${BOLD}Camouflage:${NC}       $CAMOUFLAGE_DOMAIN"
echo ""
echo -e "  ${BOLD}VLESS URI (import into any client):${NC}"
echo ""
echo -e "  ${CYAN}$VLESS_URI${NC}"
echo ""
echo -e "  ${BOLD}Credentials file:${NC} $CREDS_FILE"
echo ""
echo -e "  ${YELLOW}Import the VLESS URI above into:${NC}"
echo -e "  • iOS:     Shadowrocket / Quantumult X / Stash"
echo -e "  • Android: v2rayNG / Clash Meta for Android"
echo -e "  • macOS:   V2RayXS / NekoRay / Clash Verge"
echo -e "  • Windows: NekoRay / Hiddify / v2rayN"
echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""
