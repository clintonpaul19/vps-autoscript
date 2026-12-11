#!/usr/bin/env bash
# vps-autoscript - original, readable VPS tunnel installer.
#
# No script password, no licence or IP check, no phone-home, no compiled
# blobs. Ubuntu distro packages plus the official XTLS Xray installer
# only; the one piece Ubuntu does not package (a badvpn-udpgw compatible
# UDP gateway) is a small original Python program written out below,
# never a binary downloaded from a stranger's repository.
# Fail-fast throughout: if a stage breaks, the install stops there and
# says so, instead of printing success over a dead stack.
#
# Stack: HAProxy in front (TLS 443/8443/2096/2087, HTTP 80/8080/8880,
# path routing with PROXY protocol v2), nginx behind it (ACME webroot,
# tokenised client downloads, gRPC over TLS on 2053), Xray (VMess,
# VLESS, Trojan, Shadowsocks over WebSocket and gRPC, Shadowsocks
# direct on 8388 TCP/UDP, stats API for quota/IP limits), OpenSSH,
# Dropbear, SSH over SSL and over WebSocket, OpenVPN TCP/UDP and over
# WebSocket, authenticated SOCKS5, UDP gateway on 7100/7200/7300,
# optional iodine SlowDNS, vnstat, fail2ban, chrony, haveged, sysstat,
# rclone for backups, UFW, BBR, swap, and systemd timers for limit
# enforcement, expiry pruning, autobackup and optional daily reboot.
#
# Supported: Ubuntu 22.04 (fresh VPS recommended). Run as root:
#   ./install.sh
# It asks for the domain. Automation may instead pass
# --domain NAME [--email ADDRESS] [--skip-dns-check].

set -Eeuo pipefail

REPO_RAW="${VPS_AUTOSCRIPT_RAW:-https://raw.githubusercontent.com/clintonpaul19/vps-autoscript/main}"
# sha256 of the component files in this repo; update these in the same
# commit whenever manage.py, ssh_ws_proxy.py or telegram_bot.py changes.
MANAGE_SHA256="1ace7d4387c5a8d61dc454e2fc7e20d389c59a83845c91c78e19d42a3812121e"
WS_SHA256="361dc3fa20555cf47856076dd5f22de8c5e79a939075dab6d5adaad8c78b68aa"
TELEGRAM_SHA256="44e4eaeaf9373a2cef3ea0983e48c1a142700f75631f76e70158f5c2a4aac7e2"

DOMAIN="${DOMAIN:-}"
EMAIL="${EMAIL:-}"
SKIP_DNS_CHECK=0
LOG_FILE="/var/log/vps-autoscript-install.log"
STATE_DIR="/etc/vps-autoscript"
LIB_DIR="/usr/local/lib/vps-autoscript"
TLS_DIR="$STATE_DIR/tls"
# Every port a client may reach from the internet. Loopback backends
# (10001-10015, 10080, 10085, 7100/7200/7300) are deliberately absent.
PUBLIC_TCP=(22 80 109 143 443 445 777 1080 1194 2053 2087 2096 2222 2223
            8080 8388 8443 8880)
PUBLIC_UDP=(1194 8388)

log()  { printf '\n==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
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
        -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done

[[ $EUID -eq 0 ]] || die "run as root"
mkdir -p "$(dirname "$LOG_FILE")" "$STATE_DIR" "$LIB_DIR"
# 0751: nginx workers may traverse to the downloads directory (which has
# its own group), but nobody can list the state directory, and the state
# file, token and keys inside keep their own tight modes.
chmod 751 "$STATE_DIR"
exec > >(tee -a "$LOG_FILE") 2>&1

# --- One OS check, from ID + VERSION_ID (never the pretty name, so point
# --- releases like 22.04.5 still match 22.04) ---------------------------
# shellcheck disable=SC1091
source /etc/os-release
if [[ "${ID:-}" != "ubuntu" || "${VERSION_ID:-}" != "22.04" ]]; then
    die "unsupported OS: ${PRETTY_NAME:-unknown}. This supports Ubuntu 22.04 only; refusing cleanly instead of half-installing."
fi
log "Ubuntu 22.04 confirmed (${PRETTY_NAME})"

# No editing the install command: with no arguments the domain is asked
# for here, on the terminal even though installer output is being logged.
valid_domain() {
    [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]
}
have_tty() { [[ -r /dev/tty && -w /dev/tty ]]; }
prompt_domain() {
    while true; do
        printf '\nDomain pointed at this server (its A record must be this VPS): ' > /dev/tty
        IFS= read -r DOMAIN < /dev/tty || die "no domain entered"
        DOMAIN="${DOMAIN//[[:space:]]/}"
        DOMAIN="${DOMAIN%.}"
        if valid_domain "$DOMAIN"; then
            return
        fi
        printf 'That does not look like a domain: %s\nTry again, for example vpn.example.com\n' "$DOMAIN" > /dev/tty
    done
}
if [[ -z "$DOMAIN" ]]; then
    have_tty || die "no domain given and no terminal to ask on; rerun interactively or pass --domain NAME"
    prompt_domain
elif ! valid_domain "$DOMAIN"; then
    if have_tty; then
        printf 'That does not look like a domain: %s\n' "$DOMAIN" > /dev/tty
        prompt_domain
    else
        die "that does not look like a domain: $DOMAIN"
    fi
fi
log "Domain: $DOMAIN"

# --- Packages: non-interactive, correct Ubuntu names, no full upgrade,
# --- no timezone change --------------------------------------------------
# Notes on names other scripts get wrong: the time daemon is "chrony"
# (not chronyd), Python is python3, stunnel is stunnel4, Dante is
# dante-server, and there is no badvpn package in Ubuntu 22.04 at all.
# iodine (SlowDNS) installs masked/disabled and stays that way until
# slowdns-setup.sh is run on purpose; dante starts only once its real
# config is written below. ssl-cert provides the ssl-cert group the TLS
# keys are shared through.
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=l
log "Installing distro packages"
apt-get update -y
apt-get install -y \
    ca-certificates curl wget unzip jq openssl python3 ssl-cert \
    nginx certbot haproxy dropbear openvpn easy-rsa stunnel4 \
    dante-server iodine rclone vnstat fail2ban chrony haveged sysstat \
    iptables iproute2 dnsutils cron ufw logrotate

systemctl enable --now chrony haveged
# sysstat ships with collection switched off in its defaults file.
if [[ -f /etc/default/sysstat ]]; then
    sed -i 's/^ENABLED=.*/ENABLED="true"/' /etc/default/sysstat
fi
systemctl enable --now sysstat || warn "sysstat service would not start; sar history is optional, continuing"
# SlowDNS must not run just because its package arrived. A rerun after a
# deliberate setup keeps our own unit; the distro iodined unit, which we
# never use, stays off either way.
systemctl disable --now iodined.service >/dev/null 2>&1 || true
# The distro unit starts once on package install, fails for want of a
# domain, and stays in "systemctl --failed" forever unless reset.
systemctl reset-failed iodined.service >/dev/null 2>&1 || true

# --- IPv4, forced (a dual-stack VPS must not end up configured for IPv6) --
SERVER_IPV4="$(curl -4 -fsS --max-time 10 https://api.ipify.org || true)"
if [[ ! "$SERVER_IPV4" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    SERVER_IPV4="$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')"
fi
[[ "$SERVER_IPV4" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "could not detect the server IPv4"
IFACE="$(ip -4 route show default | awk '{print $5; exit}')"
[[ -n "$IFACE" ]] || die "could not detect the default network interface"
log "Server IPv4: $SERVER_IPV4 on $IFACE"

while [[ $SKIP_DNS_CHECK -eq 0 ]]; do
    mapfile -t A_RECORDS < <(dig +short A "$DOMAIN" | grep -E '^[0-9.]+$' || true)
    FOUND=0
    for record in "${A_RECORDS[@]:-}"; do
        [[ "$record" == "$SERVER_IPV4" ]] && FOUND=1
    done
    if [[ $FOUND -eq 1 ]]; then
        log "DNS check passed: $DOMAIN -> $SERVER_IPV4"
        break
    fi
    if ! have_tty; then
        die "DNS A record for $DOMAIN is '${A_RECORDS[*]:-none}', not $SERVER_IPV4. Fix DNS and wait for it to propagate, or rerun with --skip-dns-check if you know better. TLS issuance will fail until DNS is right."
    fi
    printf '\nDNS A record for %s is %s, not this server (%s).\n' \
        "$DOMAIN" "${A_RECORDS[*]:-none}" "$SERVER_IPV4" > /dev/tty
    printf 'Fix the A record, then choose: [r] retry  [d] different domain  [s] skip DNS check  [q] quit: ' > /dev/tty
    IFS= read -r DNS_CHOICE < /dev/tty || die "installation cancelled"
    case "${DNS_CHOICE,,}" in
        r|retry|"") ;;
        d|different) prompt_domain ;;
        s|skip) SKIP_DNS_CHECK=1; warn "DNS check skipped at the operator's request; TLS will fail if DNS is wrong" ;;
        q|quit) die "installation cancelled; fix DNS and rerun ./install.sh" ;;
        *) printf 'Please enter r, d, s or q.\n' > /dev/tty ;;
    esac
done

# --- Firewall, before anything else listens. SSH is allowed first, the
# --- rules are complete before UFW is switched on, and established
# --- connections are kept by UFW's own base rules, so this cannot cut
# --- off the session running the installer. Forwarding is allowed as a
# --- policy because OpenVPN and iodine clients are NATed through this
# --- box; the NAT rules themselves live in nat.sh, reapplied on boot by
# --- vps-autoscript-nat.service after UFW, which is our netfilter
# --- persistence (no separate netfilter-persistent to fight UFW). -----
log "Configuring UFW (SSH first, then the tunnel ports)"
ufw allow 22/tcp >/dev/null
for port in "${PUBLIC_TCP[@]}"; do ufw allow "$port/tcp" >/dev/null; done
for port in "${PUBLIC_UDP[@]}"; do ufw allow "$port/udp" >/dev/null; done
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
sed -i 's/^DEFAULT_FORWARD_POLICY=.*/DEFAULT_FORWARD_POLICY="ACCEPT"/' /etc/default/ufw
ufw --force enable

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
fetch_component manage.py "$MANAGE_SHA256" "$LIB_DIR/manage.py"
fetch_component ssh_ws_proxy.py "$WS_SHA256" "$LIB_DIR/ssh_ws_proxy.py"
fetch_component telegram_bot.py "$TELEGRAM_SHA256" "$LIB_DIR/telegram_bot.py"
chmod 755 "$LIB_DIR/manage.py" "$LIB_DIR/ssh_ws_proxy.py" "$LIB_DIR/telegram_bot.py"
ln -sf "$LIB_DIR/manage.py" /usr/local/sbin/menu

# Random path segment for client downloads, generated once and kept.
# The file is 0600; the nginx site that names it is 0640 root, so local
# tunnel accounts (nologin anyway) cannot read the token off disk.
if [[ ! -s "$STATE_DIR/download-token" ]]; then
    openssl rand -hex 16 > "$STATE_DIR/download-token"
fi
chmod 600 "$STATE_DIR/download-token"
DOWNLOAD_TOKEN="$(tr -d '[:space:]' < "$STATE_DIR/download-token")"
[[ "$DOWNLOAD_TOKEN" =~ ^[A-Za-z0-9_-]{16,}$ ]] || die "download token in $STATE_DIR/download-token is not usable"
mkdir -p "$STATE_DIR/clients"
chown root:www-data "$STATE_DIR/clients"
chmod 750 "$STATE_DIR/clients"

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

# --- Kernel tuning: forwarding always, BBR only when the kernel really
# --- offers it (a missing congestion module is a warning, not a reason
# --- to abandon an otherwise good install) -------------------------------
log "Applying sysctl settings"
modprobe tcp_bbr 2>/dev/null || true
{
    echo 'net.ipv4.ip_forward=1'
    echo 'net.ipv4.tcp_fastopen=3'
    echo 'net.core.somaxconn=8192'
    echo 'fs.file-max=1048576'
    if sysctl -n net.ipv4.tcp_available_congestion_control | grep -w bbr >/dev/null; then
        echo 'net.core.default_qdisc=fq'
        echo 'net.ipv4.tcp_congestion_control=bbr'
    else
        warn "kernel does not offer BBR; leaving the default congestion control"
    fi
} > /etc/sysctl.d/99-vps-autoscript.conf
sysctl -p /etc/sysctl.d/99-vps-autoscript.conf

cat > /etc/security/limits.d/99-vps-autoscript.conf <<'EOF'
* soft nofile 65535
* hard nofile 65535
root soft nofile 65535
root hard nofile 65535
EOF
mkdir -p /etc/systemd/system.conf.d
cat > /etc/systemd/system.conf.d/99-vps-autoscript.conf <<'EOF'
[Manager]
DefaultLimitNOFILE=65535
EOF

# --- SSH accounts group, banner and OpenSSH --------------------------------
# Root login is left exactly as found. Tunnel users get /bin/false.
getent group vps-tunnel >/dev/null || groupadd vps-tunnel
grep -qx '/bin/false' /etc/shells || echo '/bin/false' >> /etc/shells
cat > "$STATE_DIR/banner.txt" <<'EOF'
Authorised tunnel accounts only.
EOF
chmod 644 "$STATE_DIR/banner.txt"
cat > /etc/ssh/sshd_config.d/99-vps-autoscript.conf <<EOF
Port 22
Port 2222
Port 2223
PasswordAuthentication yes
AllowTcpForwarding yes
ClientAliveInterval 60
ClientAliveCountMax 3
Banner $STATE_DIR/banner.txt
EOF
sshd -t
systemctl restart ssh

# --- Dropbear: distro package, not an old source build ---------------------
log "Configuring Dropbear on 109/143"
set_default() {  # file key value, whether or not the line exists yet
    local file="$1" key="$2" value="$3"
    if grep -q "^${key}=" "$file"; then
        sed -i "s|^${key}=.*|${key}=${value}|" "$file"
    else
        echo "${key}=${value}" >> "$file"
    fi
}
set_default /etc/default/dropbear NO_START 0
set_default /etc/default/dropbear DROPBEAR_PORT 109
set_default /etc/default/dropbear DROPBEAR_EXTRA_ARGS "\"-p 143 -b $STATE_DIR/banner.txt\""
for keytype in rsa ecdsa ed25519; do
    key="/etc/dropbear/dropbear_${keytype}_host_key"
    [[ -s "$key" ]] || dropbearkey -t "$keytype" -f "$key"
done
systemctl enable --now dropbear
systemctl restart dropbear

# --- Xray: official XTLS installer, verified download. Done before TLS
# --- so the state file (which names the domain) already exists when the
# --- certbot deploy hook first runs; every Xray inbound is plain
# --- loopback or Shadowsocks, so none of them needs a certificate. ------
log "Installing Xray (official XTLS installer)"
XRAY_INSTALLER="$(mktemp)"
curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh -o "$XRAY_INSTALLER"
[[ -s "$XRAY_INSTALLER" ]] || die "Xray installer downloaded empty"
bash "$XRAY_INSTALLER" install
rm -f "$XRAY_INSTALLER"
[[ -x /usr/local/bin/xray ]] || die "Xray binary missing after official install"
/usr/local/bin/xray version | awk 'NR == 1'  # not head: pipefail+SIGPIPE

# The access log the limit enforcer reads lives here, so the directory
# must be writable by whoever the xray unit actually runs as.
XRAY_USER="$(systemctl show xray -p User --value 2>/dev/null || true)"
[[ -n "$XRAY_USER" ]] || XRAY_USER="nobody"
id "$XRAY_USER" >/dev/null 2>&1 || XRAY_USER="nobody"
install -d -m 750 -o "$XRAY_USER" -g root /var/log/vps-autoscript
# Root-run "xray -test" would otherwise create this root-owned and the
# service user could not open it (proven on a fresh VPS).
touch /var/log/vps-autoscript/xray-access.log
chown "$XRAY_USER:root" /var/log/vps-autoscript/xray-access.log
chmod 640 /var/log/vps-autoscript/xray-access.log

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
    "$LIB_DIR/manage.py" render --no-restart
else
    "$LIB_DIR/manage.py" init "$DOMAIN"
fi
systemctl enable --now xray
systemctl restart xray
sleep 2  # Type=simple: restart succeeds even if xray exits immediately
systemctl is-active --quiet xray || die "xray died on start; see: journalctl -u xray"

# --- Stable TLS files and the refresh script certbot calls on renewal ----
# HAProxy and nginx masters start as root and read keys before dropping
# privileges, but HAProxy reloads and stunnel restarts are not the place
# to rely on that alone: keys are 0640 root:ssl-cert and the daemons that
# need them are in ssl-cert, never world-readable.
for tls_user in haproxy stunnel4; do
    id "$tls_user" >/dev/null 2>&1 && usermod -aG ssl-cert "$tls_user"
done
cat > "$LIB_DIR/tls-refresh.sh" <<'EOF'
#!/usr/bin/env bash
# Rebuild the stable TLS files from the certbot lineage and reload the
# daemons that serve them. Used by the installer and as certbot's deploy
# hook, so a renewal can never leave HAProxy holding an expired bundle.
set -Eeuo pipefail
STATE_DIR="/etc/vps-autoscript"
TLS_DIR="$STATE_DIR/tls"
DOMAIN="${1:-}"
if [ -z "$DOMAIN" ]; then
    DOMAIN="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["domain"])' "$STATE_DIR/state.json")"
fi
SRC="/etc/letsencrypt/live/$DOMAIN"
[ -s "$SRC/fullchain.pem" ] || { echo "missing $SRC/fullchain.pem" >&2; exit 1; }
[ -s "$SRC/privkey.pem" ] || { echo "missing $SRC/privkey.pem" >&2; exit 1; }
install -d -m 750 -o root -g ssl-cert "$TLS_DIR"
install -m 644 -o root -g ssl-cert "$SRC/fullchain.pem" "$TLS_DIR/fullchain.pem"
install -m 640 -o root -g ssl-cert "$SRC/privkey.pem" "$TLS_DIR/privkey.pem"
TMP="$(mktemp "$TLS_DIR/.haproxy.pem.XXXXXX")"
trap 'rm -f "$TMP"' EXIT
cat "$TLS_DIR/fullchain.pem" "$TLS_DIR/privkey.pem" > "$TMP"
chown root:ssl-cert "$TMP"
chmod 640 "$TMP"
[ -s "$TMP" ] || { echo "HAProxy TLS bundle came out empty" >&2; exit 1; }
mv "$TMP" "$TLS_DIR/haproxy.pem"
trap - EXIT
if systemctl is-active --quiet haproxy; then systemctl reload haproxy; fi
if systemctl is-active --quiet nginx; then systemctl reload nginx; fi
# stunnel reads its certificate only at startup.
if systemctl is-active --quiet vps-autoscript-stunnel; then
    systemctl restart vps-autoscript-stunnel
fi
EOF
chmod 755 "$LIB_DIR/tls-refresh.sh"
mkdir -p /etc/letsencrypt/renewal-hooks/deploy
cat > /etc/letsencrypt/renewal-hooks/deploy/vps-autoscript.sh <<EOF
#!/bin/sh
exec $LIB_DIR/tls-refresh.sh
EOF
chmod 755 /etc/letsencrypt/renewal-hooks/deploy/vps-autoscript.sh

# --- nginx: loopback backend always, gRPC TLS front once a certificate
# --- exists ---------------------------------------------------------------
write_nginx_config() {
    mkdir -p /var/www/html
    if [[ ! -s /var/www/html/index.html ]]; then
        printf '<!doctype html><title>%s</title><p>OK</p>\n' "$DOMAIN" > /var/www/html/index.html
    fi
    cat > /etc/nginx/sites-available/vps-autoscript <<EOF
# vps-autoscript: HAProxy is the public front; this server is loopback
# only, for the ACME webroot, the plain site and client downloads.
server {
    listen 127.0.0.1:10080 default_server;
    server_name $DOMAIN _;
    root /var/www/html;

    location /.well-known/acme-challenge/ { try_files \$uri =404; }
    location / { try_files \$uri \$uri/ =404; }

    # Unguessable token path. A generated index.html (not autoindex)
    # makes the directory URL on account cards list the profiles;
    # without it nginx answers 403 even though the files exist.
    location /clients-$DOWNLOAD_TOKEN/ {
        alias $STATE_DIR/clients/;
        index index.html;
        autoindex off;
        add_header Cache-Control "no-store";
    }
}
EOF
    if [[ -s "$TLS_DIR/fullchain.pem" && -s "$TLS_DIR/privkey.pem" ]]; then
        cat >> /etc/nginx/sites-available/vps-autoscript <<EOF

# Xray gRPC inbounds are plain loopback; TLS and HTTP/2 end here.
server {
    listen 2053 ssl http2;
    server_name $DOMAIN;

    ssl_certificate $TLS_DIR/fullchain.pem;
    ssl_certificate_key $TLS_DIR/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;

    root /var/www/html;
    client_max_body_size 0;
    location / { return 404; }

    location /vmess-grpc {
        grpc_pass grpc://127.0.0.1:10005;
        grpc_read_timeout 86400s;
        grpc_send_timeout 86400s;
        grpc_set_header X-Real-IP \$remote_addr;
    }
    location /vless-grpc {
        grpc_pass grpc://127.0.0.1:10006;
        grpc_read_timeout 86400s;
        grpc_send_timeout 86400s;
        grpc_set_header X-Real-IP \$remote_addr;
    }
    location /trojan-grpc {
        grpc_pass grpc://127.0.0.1:10007;
        grpc_read_timeout 86400s;
        grpc_send_timeout 86400s;
        grpc_set_header X-Real-IP \$remote_addr;
    }
}
EOF
    fi
    chmod 640 /etc/nginx/sites-available/vps-autoscript
    ln -sf /etc/nginx/sites-available/vps-autoscript /etc/nginx/sites-enabled/vps-autoscript
    rm -f /etc/nginx/sites-enabled/default
    nginx -t
}

# --- HAProxy: the public HTTP/TLS front -----------------------------------
# HTTP mode so one port can carry every WebSocket path, PROXY protocol
# v2 to each tunnel backend so Xray and the WS proxies see the real
# client address (that is what IP limits are counted from), and tunnel
# timeouts long enough for a connection that is meant to stay up.
# Known HAProxy limit, tested: since 2.4 it answers 400 to a bare
# "Upgrade: websocket" request with no Sec-WebSocket-Key, and no option
# turns that off in HTTP mode. Real WebSocket clients (Xray, and tunnel
# apps in WebSocket mode) send a key and work; a payload with no upgrade
# headers at all is also passed through. accept-invalid-http-request
# covers the other header quirks those apps produce.
haproxy_routes() {
    cat <<'EOF'
    http-request set-header X-Real-IP %[src]
    acl p_ssh_ws  path_beg /ssh-ws
    acl p_ovpn_ws path_beg /ovpn-ws
    acl p_vmess   path_beg /vmess
    acl p_vless   path_beg /vless
    acl p_trojan  path_beg /trojan
    acl p_ss      path_beg /ss
    # /ssh-ws before /ss: path_beg /ss would otherwise swallow it.
    use_backend ssh_ws  if p_ssh_ws
    use_backend ovpn_ws if p_ovpn_ws
    use_backend vmess   if p_vmess
    use_backend vless   if p_vless
    use_backend trojan  if p_trojan
    use_backend ss      if p_ss
    default_backend web
EOF
}

write_haproxy_config() {
    local mode="$1"   # http (before a certificate exists) or full
    {
        cat <<'EOF'
# vps-autoscript HAProxy front. Regenerated by install.sh.
global
    log /dev/log local0
    log /dev/log local1 notice
    user haproxy
    group haproxy
    maxconn 8192
    ssl-default-bind-options ssl-min-ver TLSv1.2 no-tls-tickets

defaults
    log global
    mode http
    option httplog
    option dontlognull
    option forwardfor
    option accept-invalid-http-request
    retries 3
    timeout connect 10s
    timeout queue 1m
    timeout http-request 30s
    timeout http-keep-alive 60s
    timeout client 86400s
    timeout server 86400s
    timeout tunnel 86400s

frontend http_in
    bind :80
    bind :8080
    bind :8880
EOF
        haproxy_routes
        if [[ "$mode" == "full" ]]; then
            cat <<EOF

frontend https_in
    bind :443 ssl crt $TLS_DIR/haproxy.pem alpn http/1.1
    bind :8443 ssl crt $TLS_DIR/haproxy.pem alpn http/1.1
    bind :2096 ssl crt $TLS_DIR/haproxy.pem alpn http/1.1
    bind :2087 ssl crt $TLS_DIR/haproxy.pem alpn http/1.1
EOF
            haproxy_routes
        fi
        cat <<'EOF'

backend vmess
    server xray 127.0.0.1:10001 send-proxy-v2

backend vless
    server xray 127.0.0.1:10002 send-proxy-v2

backend trojan
    server xray 127.0.0.1:10003 send-proxy-v2

backend ss
    server xray 127.0.0.1:10004 send-proxy-v2

backend ssh_ws
    server ws 127.0.0.1:10015 send-proxy-v2

backend ovpn_ws
    server ws 127.0.0.1:10012 send-proxy-v2

backend web
    server nginx 127.0.0.1:10080
EOF
    } > /etc/haproxy/haproxy.cfg
    chmod 644 /etc/haproxy/haproxy.cfg
    haproxy -c -f /etc/haproxy/haproxy.cfg
}

# maxconn 8192 needs the file descriptors to go with it, whatever the
# manager default on this box happens to be.
mkdir -p /etc/systemd/system/haproxy.service.d
cat > /etc/systemd/system/haproxy.service.d/99-vps-autoscript.conf <<'EOF'
[Service]
LimitNOFILE=65535
EOF
systemctl daemon-reload

# --- TLS: nginx backend and HAProxy HTTP first, so webroot issuance and
# --- every later renewal work through the real front door, then the full
# --- configuration. ECDSA P-384, and the result is checked before any
# --- daemon is pointed at it. ---------------------------------------------
log "Starting nginx backend and HAProxy HTTP front for ACME"
write_nginx_config
systemctl enable --now nginx
systemctl reload nginx
write_haproxy_config http
systemctl enable --now haproxy
systemctl restart haproxy

log "Requesting TLS certificate for $DOMAIN"
CERTBOT_ARGS=(certonly --webroot -w /var/www/html -d "$DOMAIN"
              --non-interactive --agree-tos --keep-until-expiring
              --key-type ecdsa --elliptic-curve secp384r1)
if [[ -n "$EMAIL" ]]; then
    CERTBOT_ARGS+=(--email "$EMAIL")
else
    CERTBOT_ARGS+=(--register-unsafely-without-email)
fi
certbot "${CERTBOT_ARGS[@]}"
[[ -s "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" && -s "/etc/letsencrypt/live/$DOMAIN/privkey.pem" ]] \
    || die "certbot finished but the certificate or its key is missing/empty; stopping here"
"$LIB_DIR/tls-refresh.sh" "$DOMAIN"
for tls_file in fullchain.pem privkey.pem haproxy.pem; do
    [[ -s "$TLS_DIR/$tls_file" ]] || die "$TLS_DIR/$tls_file missing/empty after tls-refresh"
done
openssl x509 -in "$TLS_DIR/fullchain.pem" -noout -subject -enddate

log "Switching HAProxy and nginx to the full TLS configuration"
write_nginx_config
systemctl reload nginx
write_haproxy_config full
systemctl reload haproxy

# --- SSH over SSL: Ubuntu's stunnel4 binary under our own unit. The
# --- legacy stunnel4 init script is left disabled and the package's
# --- per-config template is not used, so exactly one thing owns these
# --- ports and the manager knows its name. foreground=yes because the
# --- unit is Type=simple. --------------------------------------------------
log "Configuring stunnel SSH-SSL on 445/777"
systemctl disable stunnel4.service >/dev/null 2>&1 || true
mkdir -p /etc/stunnel
cat > /etc/stunnel/vps-autoscript.conf <<EOF
foreground = yes
pid =
setuid = stunnel4
setgid = stunnel4
cert = $TLS_DIR/fullchain.pem
key = $TLS_DIR/privkey.pem
sslVersionMin = TLSv1.2
socket = a:SO_REUSEADDR=1
socket = l:TCP_NODELAY=1
socket = r:TCP_NODELAY=1

[ssh-ssl-445]
accept = 445
connect = 127.0.0.1:109

[ssh-ssl-777]
accept = 777
connect = 127.0.0.1:109
EOF
cat > /etc/systemd/system/vps-autoscript-stunnel.service <<'EOF'
[Unit]
Description=SSH over SSL (vps-autoscript stunnel)
After=network.target dropbear.service
Wants=dropbear.service

[Service]
Type=simple
ExecStart=/usr/bin/stunnel4 /etc/stunnel/vps-autoscript.conf
Restart=on-failure
RestartSec=3
PrivateTmp=yes
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF

# --- WebSocket proxies: one program, two units -----------------------------
write_ws_unit() {
    local unit="$1" what="$2" port="$3" upstream="$4" after="$5"
    cat > "/etc/systemd/system/${unit}.service" <<EOF
[Unit]
Description=$what over WebSocket proxy (vps-autoscript)
After=network.target $after

[Service]
Environment=WS_LISTEN_HOST=127.0.0.1
Environment=WS_LISTEN_PORT=$port
Environment=WS_UPSTREAM_HOST=127.0.0.1
Environment=WS_UPSTREAM_PORT=$upstream
ExecStart=/usr/bin/python3 $LIB_DIR/ssh_ws_proxy.py
Restart=on-failure
RestartSec=3
DynamicUser=yes
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
}
write_ws_unit ssh-ws SSH 10015 22 ssh.service
write_ws_unit ovpn-ws OpenVPN 10012 1194 openvpn-server@server-tcp.service

# --- UDP gateway (7100/7200/7300) ------------------------------------------
# Ubuntu 22.04 has no badvpn package, and the usual alternative in these
# scripts is an unlabelled binary pulled from somebody's GitHub. This is
# an original implementation of the same wire protocol tunnel apps
# speak (2-byte little-endian length, flags, little-endian connection
# id, address in network order, payload), so clients need no changes.
# Loopback only: it is reachable through an authenticated SSH tunnel,
# and it refuses private destinations so it cannot be used to poke at
# services on this box.
log "Installing the UDP gateway on 127.0.0.1:7100/7200/7300"
cat > "$LIB_DIR/udpgw.py" <<'PYEOF'
#!/usr/bin/env python3
"""UDP gateway for vps-autoscript: UDP datagrams over one TCP stream.

Original code, standard library only, wire-compatible with the
badvpn-udpgw protocol tunnel clients already speak:

  uint16le length of everything after it
  uint8    flags (1 keepalive, 2 rebind, 4 DNS, 8 IPv6)
  uint16le connection id
  address  4 or 16 bytes of IP plus a big-endian port (data only)
  payload  the UDP datagram

Usage: udpgw.py <port>   (always bound to 127.0.0.1)
"""
import ipaddress
import socket
import struct
import sys
import threading
from collections import OrderedDict

KEEPALIVE, REBIND, DNS, IPV6 = 0x01, 0x02, 0x04, 0x08
DNS_V4 = ("1.1.1.1", 53)
DNS_V6 = ("2606:4700:4700::1111", 53)
MAX_CONNECTIONS = 256          # UDP flows per TCP client
MAX_MESSAGE = 65535


def read_exact(sock, count):
    data = b""
    while len(data) < count:
        chunk = sock.recv(count - len(data))
        if not chunk:
            raise ConnectionError("client closed")
        data += chunk
    return data


def message(flags, conid, host, port, payload):
    if ":" in host:
        address = socket.inet_pton(socket.AF_INET6, host)
        flags |= IPV6
    else:
        address = socket.inet_aton(host)
    body = (struct.pack("<BH", flags, conid) + address
            + struct.pack("!H", port) + payload)
    return struct.pack("<H", len(body)) + body


class Flow:
    """One UDP socket for one connection id, with its reply thread."""

    def __init__(self, client, send_lock, conid, family):
        self.client = client
        self.send_lock = send_lock
        self.conid = conid
        self.sock = socket.socket(family, socket.SOCK_DGRAM)
        self.requested = None      # (host, port) the client asked for
        self.transparent_dns = False
        self.closed = False
        threading.Thread(target=self._replies, daemon=True).start()

    def _replies(self):
        while not self.closed:
            try:
                payload, sender = self.sock.recvfrom(65535)
            except OSError:
                return
            # A DNS query redirected to our resolver must look as if the
            # address the client named answered it.
            host, port = (self.requested if self.transparent_dns
                          and self.requested else (sender[0], sender[1]))
            try:
                with self.send_lock:
                    self.client.sendall(
                        message(0, self.conid, host, port, payload))
            except OSError:
                return

    def close(self):
        self.closed = True
        self.sock.close()


def handle(client):
    flows = OrderedDict()
    send_lock = threading.Lock()
    try:
        client.settimeout(300)
        while True:
            length = struct.unpack("<H", read_exact(client, 2))[0]
            if length < 3 or length > MAX_MESSAGE:
                return
            body = read_exact(client, length)
            flags, conid = struct.unpack("<BH", body[:3])
            if flags & KEEPALIVE:
                continue
            ipv6 = bool(flags & IPV6)
            addr_len = 16 if ipv6 else 4
            if len(body) < 3 + addr_len + 2:
                return
            raw = body[3:3 + addr_len]
            host = (socket.inet_ntop(socket.AF_INET6, raw) if ipv6
                    else socket.inet_ntoa(raw))
            port = struct.unpack("!H", body[3 + addr_len:5 + addr_len])[0]
            payload = body[5 + addr_len:]
            if flags & REBIND and conid in flows:
                flows.pop(conid).close()
            destination = (DNS_V6 if ipv6 else DNS_V4) if flags & DNS \
                else (host, port)
            if not ipaddress.ip_address(destination[0]).is_global:
                continue           # never relay into this box or its LAN
            flow = flows.get(conid)
            if flow is None:
                if len(flows) >= MAX_CONNECTIONS:
                    flows.popitem(last=False)[1].close()
                flow = Flow(client, send_lock, conid,
                            socket.AF_INET6 if ipv6 else socket.AF_INET)
                flows[conid] = flow
            flows.move_to_end(conid)
            flow.requested = (host, port)
            flow.transparent_dns = bool(flags & DNS)
            try:
                flow.sock.sendto(payload, destination)
            except OSError:
                continue
    except (ConnectionError, OSError, ValueError, struct.error):
        pass
    finally:
        for flow in flows.values():
            flow.close()
        client.close()


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 7300
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(("127.0.0.1", port))
    server.listen(128)
    print(f"udpgw listening on 127.0.0.1:{port}", flush=True)
    while True:
        client, _ = server.accept()
        threading.Thread(target=handle, args=(client,), daemon=True).start()


if __name__ == "__main__":
    main()
PYEOF
chmod 755 "$LIB_DIR/udpgw.py"
python3 -m py_compile "$LIB_DIR/udpgw.py"
cat > /etc/systemd/system/vps-autoscript-udpgw@.service <<EOF
[Unit]
Description=UDP gateway on 127.0.0.1:%i (vps-autoscript)
After=network.target

[Service]
ExecStart=/usr/bin/python3 $LIB_DIR/udpgw.py %i
Restart=on-failure
RestartSec=3
DynamicUser=yes
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF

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
PAM_PLUGIN="$(dpkg -L openvpn | grep 'openvpn-plugin-auth-pam.so$' | awk 'NR == 1')"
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

# One generator, shared with account creation, writes client-tcp.ovpn,
# client-udp.ovpn and the download index.html.
"$LIB_DIR/manage.py" refresh-openvpn-clients
for f in client-tcp.ovpn client-udp.ovpn index.html; do
    [[ -s "$STATE_DIR/clients/$f" ]] || die "OpenVPN download $f missing/empty"
done

# NAT for OpenVPN and for iodine if it is ever set up. Idempotent, run on
# boot after UFW, and rerun by slowdns-setup.sh after it opens port 53.
cat > "$LIB_DIR/nat.sh" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
IFACE="$(ip -4 route show default | awk '{print $5; exit}')"
[ -n "$IFACE" ] || { echo "no default interface" >&2; exit 1; }
for net in 10.8.0.0/24 10.9.0.0/24 10.10.0.0/24; do
    iptables -t nat -C POSTROUTING -s "$net" -o "$IFACE" -j MASQUERADE 2>/dev/null \
        || iptables -t nat -A POSTROUTING -s "$net" -o "$IFACE" -j MASQUERADE
    iptables -C FORWARD -s "$net" -j ACCEPT 2>/dev/null \
        || iptables -A FORWARD -s "$net" -j ACCEPT
    iptables -C FORWARD -d "$net" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null \
        || iptables -A FORWARD -d "$net" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
done
EOF
chmod 755 "$LIB_DIR/nat.sh"
cat > /etc/systemd/system/vps-autoscript-nat.service <<EOF
[Unit]
Description=NAT for vps-autoscript VPN subnets
After=network-online.target ufw.service
Wants=network-online.target
Before=openvpn-server@server-tcp.service openvpn-server@server-udp.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$LIB_DIR/nat.sh

[Install]
WantedBy=multi-user.target
EOF

# --- SOCKS5 on 1080, authenticated -----------------------------------------
# Ubuntu's dante-server is built with PAM, so the same tunnel accounts
# work here, and only those: pam_succeed_if keeps root and any other
# system account out. Private destinations are blocked before the pass
# rule, so a SOCKS login cannot be turned into a route to the loopback
# Xray API or the UDP gateway. No open proxy, ever.
log "Configuring authenticated SOCKS5 (Dante) on 1080"
cat > /etc/pam.d/danted <<'EOF'
auth required pam_succeed_if.so user ingroup vps-tunnel
auth include common-auth
account include common-account
EOF
cat > /etc/danted.conf <<EOF
# vps-autoscript SOCKS5. Regenerated by install.sh.
logoutput: stderr
internal: 0.0.0.0 port = 1080
external: $IFACE
socksmethod: pam.username
clientmethod: none
user.privileged: root
user.unprivileged: nobody

client pass {
    from: 0.0.0.0/0 to: 0.0.0.0/0
    log: error
}

socks block {
    from: 0.0.0.0/0 to: 127.0.0.0/8
    log: error
}
socks block {
    from: 0.0.0.0/0 to: 10.0.0.0/8
    log: error
}
socks block {
    from: 0.0.0.0/0 to: 172.16.0.0/12
    log: error
}
socks block {
    from: 0.0.0.0/0 to: 192.168.0.0/16
    log: error
}
socks block {
    from: 0.0.0.0/0 to: 169.254.0.0/16
    log: error
}
socks pass {
    from: 0.0.0.0/0 to: 0.0.0.0/0
    command: connect udpassociate
    log: error
}
EOF
danted -V -f /etc/danted.conf

# --- SlowDNS (iodine), optional and off by default -------------------------
# A DNS tunnel needs a subdomain whose NS records are delegated to this
# server; no installer can conjure that, so nothing here is enabled
# until slowdns-setup.sh is run with that subdomain. iodine is Ubuntu's
# own package. It listens on the interface address, not 0.0.0.0, so
# systemd-resolved keeps its 127.0.0.53 stub and nothing has to be
# switched off to free port 53.
cat > /etc/systemd/system/vps-autoscript-slowdns.service <<EOF
[Unit]
Description=SlowDNS iodine tunnel (vps-autoscript, optional)
After=network-online.target vps-autoscript-nat.service
Wants=network-online.target
ConditionPathExists=$STATE_DIR/slowdns.env

[Service]
Type=simple
EnvironmentFile=$STATE_DIR/slowdns.env
RuntimeDirectory=iodine
ExecStart=/usr/sbin/iodined -f -u iodine -t /run/iodine \$IODINED_ARGS -P \${IODINED_PASSWORD}
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
cat > "$LIB_DIR/slowdns-setup.sh" <<'EOF'
#!/usr/bin/env bash
# Optional SlowDNS setup for vps-autoscript, using Ubuntu's iodine.
#
# Before running this, delegate a subdomain to this server in DNS, e.g.
#   ns.example.com.      A    <this server IPv4>
#   t.example.com.       NS   ns.example.com.
# then run, as root:
#   slowdns-setup.sh --ns t.example.com
# The password is prompted for (or read from $SLOWDNS_PASSWORD), never
# taken on the command line. --disable stops and disables the tunnel.
set -Eeuo pipefail
STATE_DIR="/etc/vps-autoscript"
NS_DOMAIN=""
DISABLE=0
while [ $# -gt 0 ]; do
    case "$1" in
        --ns) NS_DOMAIN="${2:?--ns needs the delegated subdomain}"; shift 2 ;;
        --disable) DISABLE=1; shift ;;
        -h|--help) sed -n '2,11p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 1 ;;
    esac
done
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }
if [ "$DISABLE" -eq 1 ]; then
    systemctl disable --now vps-autoscript-slowdns
    ufw delete allow 53/udp >/dev/null 2>&1 || true
    echo "SlowDNS disabled. $STATE_DIR/slowdns.env kept; delete it to forget the password."
    exit 0
fi
if [ -z "$NS_DOMAIN" ]; then
    read -r -p "Delegated NS subdomain (e.g. t.example.com): " NS_DOMAIN
fi
case "$NS_DOMAIN" in
    *[!A-Za-z0-9.-]*|.*|*..*|*.)
        echo "that does not look like a domain: $NS_DOMAIN" >&2; exit 1 ;;
esac
case "$NS_DOMAIN" in *.*) ;; *) echo "give a full subdomain" >&2; exit 1 ;; esac
PASSWORD="${SLOWDNS_PASSWORD:-}"
if [ -z "$PASSWORD" ]; then
    read -r -s -p "iodine password (max 32 chars): " PASSWORD; echo
fi
# iodine uses at most 32 characters, and the value lives in a systemd
# environment file, so keep it to characters that need no quoting.
case "$PASSWORD" in
    ""|*[!A-Za-z0-9._-]*)
        echo "password must be 1-32 characters of A-Za-z0-9._-" >&2; exit 1 ;;
esac
[ "${#PASSWORD}" -le 32 ] || { echo "password is longer than 32 characters" >&2; exit 1; }
# Listen on the interface address only: systemd-resolved owns
# 127.0.0.53:53, and 0.0.0.0:53 would collide with it.
LISTEN_IP="$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')"
PUBLIC_IP="$(curl -4 -fsS --max-time 10 https://api.ipify.org || true)"
case "$PUBLIC_IP" in *[!0-9.]*|"") PUBLIC_IP="$LISTEN_IP" ;; esac
[ -n "$LISTEN_IP" ] || { echo "could not detect the interface IPv4" >&2; exit 1; }
umask 077
cat > "$STATE_DIR/slowdns.env" <<ENVEOF
IODINED_ARGS=-c -d dns0 -l $LISTEN_IP -n $PUBLIC_IP 10.10.0.1/24 $NS_DOMAIN
IODINED_PASSWORD=$PASSWORD
ENVEOF
chmod 600 "$STATE_DIR/slowdns.env"
ufw allow 53/udp >/dev/null
# UFW has just been reloaded; make sure the NAT rules are still there.
if [ -x /usr/local/lib/vps-autoscript/nat.sh ]; then
    /usr/local/lib/vps-autoscript/nat.sh
fi
systemctl daemon-reload
systemctl enable --now vps-autoscript-slowdns
sleep 2
if ! ss -uln | awk '{print $4}' | grep -E '[:.]53$' >/dev/null; then
    echo "iodined is not listening on 53/udp; see: journalctl -u vps-autoscript-slowdns" >&2
    exit 1
fi
echo "SlowDNS up: iodine on $LISTEN_IP:53/udp for $NS_DOMAIN, tunnel 10.10.0.1/24."
echo "Clients need an iodine client, that subdomain and the password."
echo "Check the delegation from elsewhere with: dig +short NS $NS_DOMAIN"
EOF
chmod 755 "$LIB_DIR/slowdns-setup.sh"

# --- Timers and boot units (the cron jobs of other scripts, as systemd) ---
log "Installing timers and service units"
cat > /etc/systemd/system/vps-autoscript-enforce.service <<EOF
[Unit]
Description=Enforce vps-autoscript quotas and IP limits
After=network.target xray.service

[Service]
Type=oneshot
ExecStart=$LIB_DIR/manage.py enforce
EOF
cat > /etc/systemd/system/vps-autoscript-enforce.timer <<'EOF'
[Unit]
Description=Check vps-autoscript quotas and IP limits every minute

[Timer]
OnBootSec=1min
OnUnitActiveSec=1min
AccuracySec=10s

[Install]
WantedBy=timers.target
EOF
cat > /etc/systemd/system/vps-autoscript-prune.service <<EOF
[Unit]
Description=Remove expired vps-autoscript accounts
After=network.target

[Service]
Type=oneshot
ExecStart=$LIB_DIR/manage.py prune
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
cat > /etc/systemd/system/vps-autoscript-autobackup.service <<EOF
[Unit]
Description=Daily vps-autoscript backup (local, plus rclone if configured)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$LIB_DIR/manage.py backup --auto
EOF
cat > /etc/systemd/system/vps-autoscript-autobackup.timer <<'EOF'
[Unit]
Description=Daily vps-autoscript autobackup

[Timer]
OnCalendar=daily
Persistent=true

[Install]
WantedBy=timers.target
EOF
# Speed limit: tc state does not survive a reboot, the stored rate does.
# "limit-speed apply" exits 0 when no limit is set.
cat > /etc/systemd/system/vps-autoscript-tc.service <<EOF
[Unit]
Description=Reapply the vps-autoscript speed limit
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$LIB_DIR/manage.py limit-speed apply

[Install]
WantedBy=multi-user.target
EOF
# Telegram bot and daily reboot exist but are NOT enabled: the bot needs
# a token the operator supplies, and rebooting a server daily is a
# choice, not a default. The menu switches both on.
cat > /etc/systemd/system/vps-autoscript-telegram.service <<EOF
[Unit]
Description=vps-autoscript Telegram bot
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=-$STATE_DIR/telegram.env
ExecStart=/usr/bin/python3 $LIB_DIR/telegram_bot.py
Restart=on-failure
RestartSec=5
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
cat > /etc/systemd/system/vps-autoscript-reboot.service <<'EOF'
[Unit]
Description=Daily reboot (vps-autoscript, optional)

[Service]
Type=oneshot
ExecStart=/usr/bin/systemctl reboot
EOF
cat > /etc/systemd/system/vps-autoscript-reboot.timer <<'EOF'
[Unit]
Description=Daily reboot at 04:00 server time (vps-autoscript, optional)

[Timer]
OnCalendar=*-*-* 04:00:00
Persistent=false

[Install]
WantedBy=timers.target
EOF

# Log cleaning, the logrotate way. copytruncate because Xray keeps the
# access log open; su matches the directory owner logrotate insists on.
cat > /etc/logrotate.d/vps-autoscript <<EOF
/var/log/vps-autoscript/*.log {
    daily
    rotate 14
    compress
    missingok
    notifempty
    copytruncate
    su $XRAY_USER root
}
/var/log/vps-autoscript-install.log {
    monthly
    rotate 6
    compress
    missingok
    notifempty
    copytruncate
}
EOF

systemctl daemon-reload
systemctl enable --now vps-autoscript-stunnel ssh-ws ovpn-ws \
    vps-autoscript-udpgw@7100 vps-autoscript-udpgw@7200 \
    vps-autoscript-udpgw@7300 vps-autoscript-nat \
    openvpn-server@server-tcp openvpn-server@server-udp \
    vps-autoscript-tc vps-autoscript-enforce.timer \
    vps-autoscript-prune.timer vps-autoscript-autobackup.timer
systemctl enable danted
systemctl restart danted

# --- vnstat (distro package, current syntax) and fail2ban -------------------
systemctl enable --now vnstat
cat > /etc/fail2ban/jail.d/vps-autoscript.local <<'EOF'
[sshd]
enabled = true
backend = systemd
port = 22,2222,2223
maxretry = 5
bantime = 1h
findtime = 10m
EOF
systemctl enable --now fail2ban
systemctl restart fail2ban

# --- Verify everything before claiming success ------------------------------
log "Verifying configurations, services and ports"
FAILED=0
check_cmd() {
    local what="$1"; shift
    if "$@" >/dev/null 2>&1; then
        printf '  ok      %s\n' "$what"
    else
        printf '  FAILED  %s\n' "$what"; FAILED=1
    fi
}
check_cmd "haproxy config" haproxy -c -f /etc/haproxy/haproxy.cfg
check_cmd "nginx config" nginx -t
check_cmd "sshd config" sshd -t
check_cmd "danted config" danted -V -f /etc/danted.conf
if [[ -s /usr/local/etc/xray/config.json ]]; then
    check_cmd "xray config" /usr/local/bin/xray run -test -config /usr/local/etc/xray/config.json
else
    printf '  FAILED  xray config missing\n'; FAILED=1
fi
for tls_file in fullchain.pem privkey.pem haproxy.pem; do
    if [[ -s "$TLS_DIR/$tls_file" ]]; then
        printf '  ok      TLS %s\n' "$tls_file"
    else
        printf '  FAILED  TLS %s missing/empty\n' "$tls_file"; FAILED=1
    fi
done

for download in client-tcp.ovpn client-udp.ovpn index.html; do
    if [[ -s "$STATE_DIR/clients/$download" ]]; then
        printf '  ok      OpenVPN download %s\n' "$download"
    else
        printf '  FAILED  OpenVPN download %s missing/empty\n' "$download"; FAILED=1
    fi
done

for svc in ssh dropbear haproxy nginx xray ssh-ws ovpn-ws \
           vps-autoscript-stunnel vps-autoscript-udpgw@7100 \
           vps-autoscript-udpgw@7200 vps-autoscript-udpgw@7300 \
           vps-autoscript-nat vps-autoscript-tc \
           openvpn-server@server-tcp openvpn-server@server-udp \
           danted vnstat fail2ban chrony haveged cron \
           vps-autoscript-enforce.timer vps-autoscript-prune.timer \
           vps-autoscript-autobackup.timer; do
    if systemctl is-active --quiet "$svc"; then
        printf '  ok      %s\n' "$svc"
    else
        printf '  FAILED  %s\n' "$svc"; FAILED=1
    fi
done

check_port() {   # proto port [loopback]
    local proto="$1" port="$2" where="${3:-}" flags="-tln" pattern
    [[ "$proto" == "udp" ]] && flags="-uln"
    pattern="[:.]${port}$"
    [[ "$where" == "loopback" ]] && pattern="^127\\.0\\.0\\.1:${port}$"
    if ss "$flags" | awk '{print $4}' | grep -E "$pattern" >/dev/null; then
        printf '  ok      %s/%s listening%s\n' "$port" "$proto" \
            "${where:+ on loopback}"
    else
        printf '  FAILED  %s/%s not listening%s\n' "$port" "$proto" \
            "${where:+ on loopback}"; FAILED=1
    fi
}
for port in "${PUBLIC_TCP[@]}"; do check_port tcp "$port"; done
for port in "${PUBLIC_UDP[@]}"; do check_port udp "$port"; done
for port in 7100 7200 7300 10001 10002 10003 10004 10005 10006 10007 \
            10012 10015 10080 10085; do
    check_port tcp "$port" loopback
done
[[ $FAILED -eq 0 ]] || die "verification failed above; the install is NOT complete. See: systemctl --failed, and $LOG_FILE"

log "Install complete and verified"
cat <<EOF
Domain:        $DOMAIN  ($SERVER_IPV4)
Xray WS TLS:   443, 8443, 2096, 2087   /vmess /vless /trojan /ss
Xray WS plain: 80, 8080, 8880          same paths
Xray gRPC TLS: 2053                    vmess-grpc vless-grpc trojan-grpc
Shadowsocks:   8388 TCP/UDP direct, and /ss above
SSH-WS:        /ssh-ws on every HAProxy port
OpenVPN-WS:    /ovpn-ws on every HAProxy port
OpenSSH:       22, 2222, 2223
Dropbear:      109, 143
SSH-SSL:       445, 777 (stunnel to Dropbear)
SOCKS5:        1080, tunnel accounts only
OpenVPN:       TCP/UDP 1194
UDP gateway:   127.0.0.1:7100, 7200, 7300 (through the SSH tunnel)
SlowDNS:       off; needs an NS-delegated subdomain, then
               $LIB_DIR/slowdns-setup.sh --ns t.$DOMAIN
Telegram bot:  off until a token is set in the menu
Daily reboot:  off until switched on in the menu
Downloads:     https://$DOMAIN/clients-$DOWNLOAD_TOKEN/client-tcp.ovpn
               https://$DOMAIN/clients-$DOWNLOAD_TOKEN/client-udp.ovpn
               (token kept in $STATE_DIR/download-token; treat the
               URLs above as secrets, they are in $LOG_FILE)
Manage:        menu
Log:           $LOG_FILE

Seeded Xray admin accounts (delete or replace them):
EOF
"$LIB_DIR/manage.py" list --brief 2>/dev/null || "$LIB_DIR/manage.py" list
