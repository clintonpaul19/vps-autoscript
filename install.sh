#!/usr/bin/env bash
# vps-autoscript - original, readable VPS tunnel installer.
#
# No script password, no licence or IP check, no phone-home, no compiled
# blobs. Distro packages plus the official XTLS Xray installer only.
# Fail-fast throughout: if a stage breaks, the install stops there and
# says so, instead of printing success over a dead stack.
#
# Supported: Ubuntu 22.04 (fresh VPS recommended). Run as root:
#   ./install.sh --domain vpn.example.com [--email you@example.com]
#                [--skip-dns-check]

set -Eeuo pipefail

REPO_RAW="${VPS_AUTOSCRIPT_RAW:-https://raw.githubusercontent.com/clintonpaul19/vps-autoscript/main}"
# sha256 of the two component files in this repo; update these in the same
# commit whenever manage.py or ssh_ws_proxy.py changes.
MANAGE_SHA256="eb9f2c06d0c81dc56472ac6d70d39e84153f105fb3bcdde4dc218f1e350fec36"
WS_SHA256="c69549ff789939c079902ca4dcfc640631d5fafdb5620e00b0d5de60c8a5fd03"

DOMAIN="${DOMAIN:-}"
EMAIL="${EMAIL:-}"
SKIP_DNS_CHECK=0
LOG_FILE="/var/log/vps-autoscript-install.log"
STATE_DIR="/etc/vps-autoscript"

log()  { printf '\n==> %s\n' "$*"; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }
on_error() {
    printf '\nINSTALL FAILED at line %s: %s\n' "$1" "$2" >&2
    printf 'Nothing after this point ran. Full log: %s\n' "$LOG_FILE" >&2
}
trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR

while [[ $# -gt 0 ]]; do
    case "$1" in
        --domain) DOMAIN="${2:?--domain needs a value}"; shift 2 ;;
        --email)  EMAIL="${2:?--email needs a value}"; shift 2 ;;
        --skip-dns-check) SKIP_DNS_CHECK=1; shift ;;
        -h|--help) sed -n '2,11p' "$0"; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done

[[ $EUID -eq 0 ]] || die "run as root"
mkdir -p "$(dirname "$LOG_FILE")" "$STATE_DIR"
exec > >(tee -a "$LOG_FILE") 2>&1

# --- One OS check, from ID + VERSION_ID (never the pretty name, so point
# --- releases like 22.04.5 still match 22.04) ---------------------------
# shellcheck disable=SC1091
source /etc/os-release
if [[ "${ID:-}" != "ubuntu" || "${VERSION_ID:-}" != "22.04" ]]; then
    die "unsupported OS: ${PRETTY_NAME:-unknown}. v1 supports Ubuntu 22.04 only; refusing cleanly instead of half-installing."
fi
log "Ubuntu 22.04 confirmed (${PRETTY_NAME})"

if [[ -z "$DOMAIN" ]]; then
    read -r -p "Domain pointed at this server (A record): " DOMAIN
fi
[[ "$DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]] \
    || die "that does not look like a domain: $DOMAIN"

# --- Packages: non-interactive, correct Ubuntu names, no full upgrade,
# --- no timezone change --------------------------------------------------
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=l
log "Installing distro packages"
apt-get update -y
apt-get install -y \
    ca-certificates curl wget unzip jq openssl python3 \
    nginx certbot dropbear openvpn easy-rsa \
    vnstat fail2ban chrony iptables iproute2 dnsutils cron

systemctl enable --now chrony

# --- IPv4, forced (a dual-stack VPS must not end up configured for IPv6) --
SERVER_IPV4="$(curl -4 -fsS --max-time 10 https://api.ipify.org || true)"
if [[ ! "$SERVER_IPV4" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    SERVER_IPV4="$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')"
fi
[[ "$SERVER_IPV4" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "could not detect the server IPv4"
log "Server IPv4: $SERVER_IPV4"

if [[ $SKIP_DNS_CHECK -eq 0 ]]; then
    mapfile -t A_RECORDS < <(dig +short A "$DOMAIN" | grep -E '^[0-9.]+$' || true)
    FOUND=0
    for record in "${A_RECORDS[@]:-}"; do
        [[ "$record" == "$SERVER_IPV4" ]] && FOUND=1
    done
    if [[ $FOUND -eq 0 ]]; then
        die "DNS A record for $DOMAIN is '${A_RECORDS[*]:-none}', not $SERVER_IPV4. Fix DNS and wait for it to propagate, or rerun with --skip-dns-check if you know better. TLS issuance will fail until DNS is right."
    fi
    log "DNS check passed: $DOMAIN -> $SERVER_IPV4"
fi

# --- Component files: local copies if present, else this repo, always
# --- hash-verified (an empty or 404 download can never slip through) -----
fetch_component() {
    local name="$1" expected="$2" dest="$3"
    local script_dir
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    if [[ -s "$script_dir/$name" ]]; then
        cp "$script_dir/$name" "$dest"
    else
        curl -fsSL "$REPO_RAW/$name" -o "$dest"
    fi
    [[ -s "$dest" ]] || die "$name downloaded empty"
    local actual
    actual="$(sha256sum "$dest" | awk '{print $1}')"
    [[ "$actual" == "$expected" ]] \
        || die "$name hash mismatch (got $actual). If you edited the component, update its sha256 in install.sh in the same commit."
    python3 -m py_compile "$dest"
}
log "Fetching and verifying components"
mkdir -p /usr/local/lib/vps-autoscript
fetch_component manage.py "$MANAGE_SHA256" /usr/local/lib/vps-autoscript/manage.py
fetch_component ssh_ws_proxy.py "$WS_SHA256" /usr/local/lib/vps-autoscript/ssh_ws_proxy.py
chmod 755 /usr/local/lib/vps-autoscript/manage.py /usr/local/lib/vps-autoscript/ssh_ws_proxy.py
ln -sf /usr/local/lib/vps-autoscript/manage.py /usr/local/sbin/menu

# --- Swap on small VPS, 0600 from the start --------------------------------
RAM_KB="$(awk '/MemTotal/ {print $2}' /proc/meminfo)"
if [[ "$RAM_KB" -lt 2097152 && -z "$(swapon --show --noheadings)" && ! -e /swapfile ]]; then
    log "Adding 1G swapfile"
    fallocate -l 1G /swapfile
    chmod 600 /swapfile
    mkswap /swapfile
    swapon /swapfile
    grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# --- SSH accounts group and OpenSSH ---------------------------------------
# Root login is left exactly as found. Tunnel users get /bin/false.
getent group vps-tunnel >/dev/null || groupadd vps-tunnel
grep -qx '/bin/false' /etc/shells || echo '/bin/false' >> /etc/shells
cat > /etc/ssh/sshd_config.d/99-vps-autoscript.conf <<'EOF'
Port 22
Port 2222
Port 2223
PasswordAuthentication yes
AllowTcpForwarding yes
ClientAliveInterval 60
ClientAliveCountMax 3
EOF
sshd -t
systemctl restart ssh

# --- Dropbear: distro package, not a 2019 source build --------------------
log "Configuring Dropbear on 109/143"
sed -i \
    -e 's/^NO_START=.*/NO_START=0/' \
    -e 's/^DROPBEAR_PORT=.*/DROPBEAR_PORT=109/' \
    -e 's|^DROPBEAR_EXTRA_ARGS=.*|DROPBEAR_EXTRA_ARGS="-p 143"|' \
    /etc/default/dropbear
for keytype in rsa ecdsa ed25519; do
    key="/etc/dropbear/dropbear_${keytype}_host_key"
    [[ -s "$key" ]] || dropbearkey -t "$keytype" -f "$key"
done
systemctl enable --now dropbear
systemctl restart dropbear

# --- TLS: HTTP site first so webroot issuance and renewal both work,
# --- ECDSA P-384, and the result is checked before anything uses it ------
log "Requesting TLS certificate for $DOMAIN"
mkdir -p /var/www/html
cat > /etc/nginx/sites-available/vps-autoscript <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;
    root /var/www/html;
    location /.well-known/acme-challenge/ { try_files \$uri =404; }
    location / { return 301 https://\$host\$request_uri; }
}
EOF
ln -sf /etc/nginx/sites-available/vps-autoscript /etc/nginx/sites-enabled/vps-autoscript
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl enable --now nginx
systemctl reload nginx

CERTBOT_ARGS=(certonly --webroot -w /var/www/html -d "$DOMAIN"
              --non-interactive --agree-tos
              --key-type ecdsa --elliptic-curve secp384r1)
if [[ -n "$EMAIL" ]]; then
    CERTBOT_ARGS+=(--email "$EMAIL")
else
    CERTBOT_ARGS+=(--register-unsafely-without-email)
fi
certbot "${CERTBOT_ARGS[@]}"
CERT="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
KEY="/etc/letsencrypt/live/$DOMAIN/privkey.pem"
[[ -s "$CERT" && -s "$KEY" ]] || die "certbot finished but $CERT or its key is missing/empty; stopping here"
openssl x509 -in "$CERT" -noout -subject -enddate
mkdir -p /etc/letsencrypt/renewal-hooks/deploy
cat > /etc/letsencrypt/renewal-hooks/deploy/vps-autoscript.sh <<'EOF'
#!/bin/sh
systemctl reload nginx
EOF
chmod 755 /etc/letsencrypt/renewal-hooks/deploy/vps-autoscript.sh

# --- Xray: official XTLS installer, verified download ----------------------
log "Installing Xray (official XTLS installer)"
XRAY_INSTALLER="$(mktemp)"
curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh -o "$XRAY_INSTALLER"
[[ -s "$XRAY_INSTALLER" ]] || die "Xray installer downloaded empty"
bash "$XRAY_INSTALLER" install
rm -f "$XRAY_INSTALLER"
[[ -x /usr/local/bin/xray ]] || die "Xray binary missing after official install"
/usr/local/bin/xray version | head -1

if [[ -s "$STATE_DIR/state.json" ]]; then
    log "Existing state found; keeping accounts, updating domain"
    DOMAIN="$DOMAIN" python3 - <<'PY'
import json, os
path = "/etc/vps-autoscript/state.json"
with open(path, encoding="utf-8") as fh:
    state = json.load(fh)
state["domain"] = os.environ["DOMAIN"]
with open(path, "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
PY
    chmod 600 "$STATE_DIR/state.json"
    /usr/local/lib/vps-autoscript/manage.py render --no-restart
else
    /usr/local/lib/vps-autoscript/manage.py init "$DOMAIN"
fi
systemctl enable --now xray
systemctl restart xray

# --- SSH-over-WebSocket proxy ----------------------------------------------
cat > /etc/systemd/system/ssh-ws.service <<'EOF'
[Unit]
Description=SSH over WebSocket proxy (vps-autoscript)
After=network.target ssh.service

[Service]
ExecStart=/usr/bin/python3 /usr/local/lib/vps-autoscript/ssh_ws_proxy.py
Restart=on-failure
RestartSec=3
DynamicUser=yes
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF

# --- Daily expiry pruning ----------------------------------------------------
cat > /etc/systemd/system/vps-autoscript-prune.service <<'EOF'
[Unit]
Description=Remove expired vps-autoscript accounts
After=network.target

[Service]
Type=oneshot
ExecStart=/usr/local/lib/vps-autoscript/manage.py prune
EOF
cat > /etc/systemd/system/vps-autoscript-prune.timer <<'EOF'
[Unit]
Description=Daily vps-autoscript expiry check

[Timer]
OnCalendar=daily
Persistent=true

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now ssh-ws vps-autoscript-prune.timer

# --- nginx TLS front. No HAProxy: nginx terminates TLS and routes every
# --- WebSocket path itself, one less daemon to break ------------------------
log "Configuring nginx TLS front on 443"
cat >> /etc/nginx/sites-available/vps-autoscript <<EOF

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name $DOMAIN;

    ssl_certificate $CERT;
    ssl_certificate_key $KEY;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;

    root /var/www/html;
    location / { return 404; }

    location /vmess  { proxy_pass http://127.0.0.1:10001; include /etc/nginx/vps-autoscript-ws.conf; }
    location /vless  { proxy_pass http://127.0.0.1:10002; include /etc/nginx/vps-autoscript-ws.conf; }
    location /trojan { proxy_pass http://127.0.0.1:10003; include /etc/nginx/vps-autoscript-ws.conf; }
    location /ssh-ws { proxy_pass http://127.0.0.1:10015; include /etc/nginx/vps-autoscript-ws.conf; }
}
EOF
cat > /etc/nginx/vps-autoscript-ws.conf <<'EOF'
proxy_http_version 1.1;
proxy_set_header Upgrade $http_upgrade;
proxy_set_header Connection "upgrade";
proxy_set_header Host $host;
proxy_set_header X-Real-IP $remote_addr;
proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
proxy_read_timeout 86400s;
proxy_send_timeout 86400s;
proxy_buffering off;
EOF
nginx -t
systemctl reload nginx

# --- OpenVPN: PKI generated locally, PAM username/password auth -----------
log "Setting up OpenVPN TCP/UDP 1194 with a local PKI"
if [[ ! -s "$STATE_DIR/pki/pki/ca.crt" ]]; then
    rm -rf "$STATE_DIR/pki"
    make-cadir "$STATE_DIR/pki"
    (
        cd "$STATE_DIR/pki"
        export EASYRSA_BATCH=1 EASYRSA_REQ_CN="vps-autoscript"
        ./easyrsa init-pki
        ./easyrsa build-ca nopass
        ./easyrsa build-server-full server nopass
    )
    openvpn --genkey --secret "$STATE_DIR/pki/ta.key"
fi
install -m 644 "$STATE_DIR/pki/pki/ca.crt" /etc/openvpn/server/ca.crt
install -m 644 "$STATE_DIR/pki/pki/issued/server.crt" /etc/openvpn/server/server.crt
install -m 600 "$STATE_DIR/pki/pki/private/server.key" /etc/openvpn/server/server.key
install -m 600 "$STATE_DIR/pki/ta.key" /etc/openvpn/server/ta.key
for f in ca.crt server.crt server.key ta.key; do
    [[ -s "/etc/openvpn/server/$f" ]] || die "OpenVPN file $f missing/empty"
done
PAM_PLUGIN="$(dpkg -L openvpn | grep 'openvpn-plugin-auth-pam.so$' | head -1)"
[[ -n "$PAM_PLUGIN" && -e "$PAM_PLUGIN" ]] || die "OpenVPN PAM plugin not found in the distro package"

write_openvpn() {
    local proto="$1" subnet="$2"
    cat > "/etc/openvpn/server/server-${proto}.conf" <<EOF
port 1194
proto ${proto}
dev tun-${proto}
topology subnet
server ${subnet} 255.255.255.0
ca ca.crt
cert server.crt
key server.key
dh none
ecdh-curve prime256v1
tls-crypt ta.key
plugin $PAM_PLUGIN login
verify-client-cert none
username-as-common-name
duplicate-cn
push "redirect-gateway def1 bypass-dhcp"
push "dhcp-option DNS 1.1.1.1"
push "dhcp-option DNS 8.8.8.8"
keepalive 10 60
data-ciphers AES-256-GCM:AES-128-GCM
auth SHA256
persist-key
persist-tun
status /var/log/openvpn-${proto}-status.log
verb 3
EOF
}
write_openvpn tcp 10.8.0.0
write_openvpn udp 10.9.0.0

mkdir -p "$STATE_DIR/clients"
for proto in tcp udp; do
    {
        cat <<EOF
client
dev tun
proto $proto
remote $DOMAIN 1194
resolv-retry infinite
nobind
persist-key
persist-tun
remote-cert-tls server
auth-user-pass
data-ciphers AES-256-GCM:AES-128-GCM
auth SHA256
verb 3
<ca>
EOF
        cat /etc/openvpn/server/ca.crt
        echo "</ca>"
        echo "<tls-crypt>"
        cat /etc/openvpn/server/ta.key
        echo "</tls-crypt>"
    } > "$STATE_DIR/clients/client-${proto}.ovpn"
    chmod 600 "$STATE_DIR/clients/client-${proto}.ovpn"
done

cat > /etc/sysctl.d/99-vps-autoscript.conf <<'EOF'
net.ipv4.ip_forward=1
EOF
sysctl -p /etc/sysctl.d/99-vps-autoscript.conf

cat > /usr/local/lib/vps-autoscript/nat.sh <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
IFACE="$(ip -4 route show default | awk '{print $5; exit}')"
[ -n "$IFACE" ] || { echo "no default interface" >&2; exit 1; }
for net in 10.8.0.0/24 10.9.0.0/24; do
    iptables -t nat -C POSTROUTING -s "$net" -o "$IFACE" -j MASQUERADE 2>/dev/null \
        || iptables -t nat -A POSTROUTING -s "$net" -o "$IFACE" -j MASQUERADE
    iptables -C FORWARD -s "$net" -j ACCEPT 2>/dev/null \
        || iptables -A FORWARD -s "$net" -j ACCEPT
    iptables -C FORWARD -d "$net" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null \
        || iptables -A FORWARD -d "$net" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
done
EOF
chmod 755 /usr/local/lib/vps-autoscript/nat.sh
cat > /etc/systemd/system/vps-autoscript-nat.service <<'EOF'
[Unit]
Description=NAT for vps-autoscript OpenVPN subnets
After=network-online.target
Wants=network-online.target
Before=openvpn-server@server-tcp.service openvpn-server@server-udp.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/lib/vps-autoscript/nat.sh

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now vps-autoscript-nat \
    openvpn-server@server-tcp openvpn-server@server-udp

# --- vnstat (distro package, current syntax) and fail2ban -------------------
systemctl enable --now vnstat
cat > /etc/fail2ban/jail.d/vps-autoscript.local <<'EOF'
[sshd]
enabled = true
backend = systemd
maxretry = 5
bantime = 1h
findtime = 10m
EOF
systemctl enable --now fail2ban
systemctl restart fail2ban

# --- Verify everything before claiming success ------------------------------
log "Verifying services and ports"
FAILED=0
for svc in ssh dropbear nginx xray ssh-ws openvpn-server@server-tcp \
           openvpn-server@server-udp vnstat fail2ban chrony; do
    if systemctl is-active --quiet "$svc"; then
        printf '  ok      %s\n' "$svc"
    else
        printf '  FAILED  %s\n' "$svc"; FAILED=1
    fi
done
check_port() {
    local proto="$1" port="$2" flags="-tln"
    [[ "$proto" == "udp" ]] && flags="-uln"
    if ss "$flags" | awk '{print $4}' | grep -qE "[:.]${port}$"; then
        printf '  ok      %s/%s listening\n' "$port" "$proto"
    else
        printf '  FAILED  %s/%s not listening\n' "$port" "$proto"; FAILED=1
    fi
}
for port in 22 80 109 143 443 1194 2222 2223; do check_port tcp "$port"; done
check_port udp 1194
[[ $FAILED -eq 0 ]] || die "verification failed above; the install is NOT complete. See: systemctl --failed, and $LOG_FILE"

log "Install complete and verified"
cat <<EOF
Domain:        $DOMAIN
Xray WS TLS:   443  /vmess /vless /trojan
SSH-WS:        443  /ssh-ws
OpenSSH:       22, 2222, 2223
Dropbear:      109, 143
OpenVPN:       TCP/UDP 1194  (client files in $STATE_DIR/clients/)
Manage:        menu            (interactive)
               menu list | add-ssh <user> <days> | add-xray <proto> <name> <days>
Log:           $LOG_FILE

Seeded Xray admin accounts (30 days; delete or replace them):
EOF
/usr/local/lib/vps-autoscript/manage.py list
