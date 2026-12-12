# vps-autoscript

A full tunnel server for **Ubuntu 22.04, 24.04 or 26.04 (x86_64)** — Xray,
SSH, Hysteria2, DNSTT and OpenVPN, all managed from one simple menu.

This is the **main repo**. No script password, no licence check, and all the
code is here so you can read it before you run it.

**Other editions** — install only one per VPS, they use the same ports and files:

- [unified-vps-panel](https://github.com/techclin/unified-vps-panel) — this, plus a web panel
- [unified-vps-panel-multi-language](https://github.com/techclin/unified-vps-panel-multi-language) — the web-panel edition, in 14 languages

## Features

- **Xray** — VMess, VLESS, Trojan and Shadowsocks. WebSocket (TLS and
  non-TLS), gRPC, and Shadowsocks direct on 8388.
- **SSH** — OpenSSH, Dropbear, SSH-WebSocket, SSH-SSL, and **any payload**:
  any method, any path, any Host, one request or many pipelined together
  (DarkTunnel, HTTP Injector, HTTP Custom style).
- **Hysteria2** — UDP 443, UDP 53, and port hopping 20000–30000, all at
  once. Any SNI works; Allow Insecure is ON in every link.
- **DNSTT** — real DNS tunnel to SSH, sharing UDP 53 with Hysteria2.
  Needs two DNS records (below).
- **OpenVPN** — TCP and UDP 1194, with `.ovpn` download links. Plus UDP
  gateway (udpgw) and SOCKS5.
- **Accounts** — you choose the username and password. Quota, IP/device
  limits, expiry, trial accounts, online users. SSH GB quota is real
  per-session traffic, enforced within about a second; raising a maxed
  account's quota or renewing an expired one switches it back on.
- **Banner Message** — coloured SSH welcome/rules banner, HTML for tunnel
  apps and plain text for terminal SSH. View, edit, reset, enable or disable.
- **Auto Reboot** — off by default: every 6, 12 or 24 hours, or every
  30 days, with timezone, next reboot and countdown.
- **Tools** — backup and restore, change domain, fix cert, bandwidth,
  ports, restart, update, uninstall, and the **official Speedtest.net by
  Ookla** test with the real result URL. Ookla's CLI is proprietary
  (downloaded from Ookla, not in this repo); running a test accepts
  Ookla's licence and GDPR terms.
- Free Let's Encrypt certificate, renewed automatically. BBR, fail2ban,
  vnStat and a firewall are set up for you.

## What you need

- A fresh VPS with **Ubuntu 22.04, 24.04 or 26.04, x86_64**
- Root access
- A domain already pointed to the VPS IP (an `A` record)

## Install

Copy, paste, done. Nothing to edit — the installer asks for your domain:

```bash
apt-get update -y && apt-get install -y wget && wget -O install.sh https://raw.githubusercontent.com/techclin/vps-autoscript/main/install.sh && chmod +x install.sh && ./install.sh
```

Rerunning the installer is safe: it keeps your packages, accounts and settings.

## Manage it

Type `menu`. Every protocol has its own submenu: create, trial, renew,
delete, check login, member list, quota and limits, lock, kick, expired
accounts. A green dot means the service is running *and* its ports are
listening; amber is partly up, red is down.

There is also an optional **Telegram panel** (admins only) — buttons, not
commands: dashboard, every protocol, accounts, online users, status and
backup from your phone. Set it up from the menu.

## Ports

| Service | Ports |
|---|---|
| TLS (Xray WS, SSH payload/WS) | 443, 8443, 2096, 2087 |
| Non-TLS (Xray WS, SSH payload/WS) | 80, 8080, 8880 |
| Xray gRPC | 2053 |
| Shadowsocks direct | 8388 TCP/UDP |
| OpenSSH | 22, 2222, 2223 |
| Dropbear | 109, 143 |
| SSH-SSL | 445, 777 |
| OpenVPN | 1194 TCP/UDP |
| UDP gateway | 7100, 7200, 7300 (in the tunnel) |
| SOCKS5 | 1080 |
| Hysteria2 | UDP 443, UDP 53, UDP 20000–30000 (hopping) |
| DNSTT | UDP 53 (shared with Hysteria2) |

Xray paths: `/vmess`, `/vless`, `/trojan`, `/ss`. SSH-WS: `/ssh-ws`.
OpenVPN-WS: `/ovpn-ws`. Any other payload goes to SSH.

## DNSTT setup

DNSTT is off until you add two DNS records. For `vpn.example.com`:

```text
A    tns.vpn.example.com  ->  your VPS IP
NS   t.vpn.example.com    ->  tns.vpn.example.com
```

No AAAA record, and nothing else under `t.vpn.example.com`. Then `menu` →
**DNSTT** → Setup / reconfigure, or **Setup DNSTT** in Telegram.
Hysteria2 on UDP 53 works without these records.

## Good to know

- **Use strong passwords.** SSH is reachable on 443 and 80, so scanners
  will find it. Delete or replace the seeded `admin` Xray accounts.
- **Allow Insecure is ON** in Hysteria2 links, so the client does not check
  the certificate. That is what makes any SNI work.
- **Many IPs, one phone.** CGNAT mobile networks give one phone many IPs, so
  Check login can show several IPs even with a limit of 1. The limit only
  acts when different networks use the account at the same time.
- **QUIC block (optional, off by default)** can block QUIC inside Xray only,
  forcing YouTube and similar apps to TCP. Hysteria2, DNS, calls and games
  are not affected.
- **SSH quota** counts SSH traffic (including payload, WS, SSL and DNSTT).
  OpenVPN and SOCKS5 are not counted.
- A carrier can still block UDP or check that port 53 is real DNS. DNSTT is
  actually DNS — and slow, like all DNS tunnels.

## Contact and support

Questions, test reports and help: [Telegram group](https://t.me/+KfbiD7eYYME5Y2Y0)

Free forever. If it saved you money, a tip helps keep it maintained:
**Binance ID** `383887370` · **Plasma** `@clin`. A star ⭐ and a test
report help just as much.

## Licence

Copyright (C) 2026 techclin. GPLv3, see [LICENSE](LICENSE): use it, change
it, share it, but your version must stay open source under the same licence.

Upstream tools keep their own licences: Hysteria2 is MIT, DNSTT is CC0, Xray
and the Ubuntu packages are under their own licences. The Ookla Speedtest
CLI is proprietary, downloaded from Ookla at install time (pinned by hash),
never bundled in this repo.
