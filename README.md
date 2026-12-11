# vps-autoscript

A clean, readable VPS tunnel installer for **Ubuntu 22.04**, written from
scratch after watching a popular compiled autoscript fail on a fresh
22.04.5 server while still printing "successfully installed".

No script password. No licence or IP check. No phone-home. No compiled
blobs or mystery zips — Ubuntu packages plus the official XTLS Xray
installer, and every line is in this repo for you to read first.

> **Honesty note:** v1 has passed syntax, static and local component tests
> (shell syntax, Python compile, WebSocket proxy bridge tests for both real
> RFC 6455 WebSocket and plain HTTP-upgrade payloads, Xray config rendering
> and JSON validation, account-link generation). It has **not yet been
> test-installed on a fresh VPS**. Try it on a throwaway server first, and
> read the log it leaves at `/var/log/vps-autoscript-install.log`.

## Install

Fresh Ubuntu 22.04 VPS, root, and a domain whose **A record already points
at the server's IPv4** (the installer checks and stops if it does not):

```bash
apt-get update -y && apt-get install -y wget
wget https://raw.githubusercontent.com/clintonpaul19/vps-autoscript/main/install.sh
chmod +x install.sh
./install.sh --domain vpn.example.com
```

Optional: `--email you@example.com` for the Let's Encrypt account,
`--skip-dns-check` if you really know better than the DNS check.
`DOMAIN=` / `EMAIL=` environment variables work too, or it will prompt
for the domain.

The two Python components (`manage.py`, `ssh_ws_proxy.py`) are fetched from
this repo and **sha256-verified** against hashes pinned in `install.sh`
before anything runs them.

## What's included

| Service | Ports | Notes |
|---|---|---|
| Xray VMess / VLESS / Trojan, WebSocket + TLS | 443 | paths `/vmess` `/vless` `/trojan`, behind nginx |
| SSH over WebSocket | 443 | path `/ssh-ws`, real WebSocket and plain HTTP-upgrade payloads |
| OpenSSH | 22, 2222, 2223 | root login left exactly as found |
| Dropbear | 109, 143 | Ubuntu package, not a 2019 source build |
| OpenVPN | TCP/UDP 1194 | PKI generated on your server, PAM username/password, client files in `/etc/vps-autoscript/clients/` |
| nginx + Let's Encrypt | 80, 443 | ECDSA P-384, webroot renewal with reload hook |
| vnstat, fail2ban, chrony | — | distro packages, current syntax |
| Swap | — | 1G, `0600`, only on small VPS with none |

Account management, seeded with 30-day `admin` Xray accounts you should
replace:

```bash
menu                                   # interactive
menu list                              # accounts + connection links
menu add-ssh alice 30                  # SSH/Dropbear/WS/OpenVPN user
menu add-xray vless alice 30           # vmess | vless | trojan
menu delete vless alice
menu status
menu restart
menu prune                             # also runs daily via a timer
```

Tunnel users get `/bin/false` as their shell and a real expiry date;
expired SSH and Xray accounts are removed daily. The Xray config is
rendered from one JSON state file, tested with the xray binary itself,
and only swapped in if the binary accepts it.

## Deliberately not included in v1

Shipping broken units is how the script that inspired this one ended up
with six failed services. These are omitted until they can be done
correctly, not faked:

- **HAProxy** — nginx terminates TLS and routes every WebSocket path
  itself. Extra front ports (8443/2096/2087) added a daemon and a failure
  mode, not a feature.
- **Quota / limit-IP enforcement** — the observed build downloaded a
  0-byte binary and a `ProjectAfter=` typo. Real per-user quota needs
  Xray stats plumbing; planned, not present.
- **udp-mini / badvpn, Shadowsocks, Telegram bot, rclone backup, daily
  reboot, speedtest/lolcat decoration.**

## Errors this design fixes

Each of these was observed breaking a compiled autoscript on Ubuntu
22.04.5; each is addressed here by design:

1. **TLS never issued** — acme.sh refused `--keylength ec-256`, the script
   never checked, and nginx/HAProxy died on a missing/0-byte certificate.
   Here: certbot ECDSA P-384, issuance result and non-empty cert/key are
   checked, install stops if they are not there.
2. **OS check rejected 22.04.5 mid-install** — a second check compared the
   pretty name, exited, and no Xray config was ever written. Here: one
   check, `ID` + `VERSION_ID` from `/etc/os-release`, clean refusal on
   anything but Ubuntu 22.04.
3. **Dead downloads** — an OpenVPN zip returned 404, a limit-IP binary was
   0 bytes, both installed anyway. Here: OpenVPN PKI is generated locally,
   components are hash-verified, the Xray installer download is checked.
4. **Wrong package names** — `python` and `chronyd` do not exist on 22.04
   and took a whole apt transaction down with them. Here: `python3`,
   `chrony`.
5. **Undefined functions and unit typos** — calls to functions that do not
   exist, `ProjectAfter=` in systemd units. Here: small, tested, readable
   code; `bash -n` clean.
6. **IPv6 detection on a dual-stack VPS** — links and checks built from the
   wrong address. Here: IPv4 is forced and validated, and the domain's A
   record is checked against it.
7. **Interactive blockers** — an apt prompt without `-y`, full-screen
   needrestart dialogs after a surprise kernel upgrade, timezone silently
   changed. Here: `DEBIAN_FRONTEND=noninteractive`, needrestart list-only,
   no full upgrade, timezone untouched.
8. **Zero error handling** — success printed over six failed units. Here:
   `set -Eeuo pipefail`, an error trap that names the failing line, and a
   final service-and-port verification that must pass before the word
   "complete" appears.

## Notes

- Re-running `install.sh` keeps existing accounts and updates the domain.
- No firewall is enabled for you — if your provider has one, open
  22, 80, 109, 143, 443, 1194 (TCP+UDP), 2222, 2223.
- Password authentication is on because tunnel accounts need it;
  fail2ban watches sshd. Consider key-only root login once you are set up.
- Uninstall is manual for now: stop/disable `ssh-ws`,
  `vps-autoscript-nat`, `vps-autoscript-prune.timer`, the OpenVPN units
  and `xray`; remove `/etc/vps-autoscript`, `/usr/local/lib/vps-autoscript`,
  the nginx site, the sshd drop-in, and the tunnel users. On a disposable
  VPS, rebuilding is honestly faster.
- No licence file yet — that choice belongs to the repo owner.
