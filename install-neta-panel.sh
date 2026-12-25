#!/usr/bin/env bash
# ============================================================
#  Neta Panel installer — L2TP + OpenVPN + WireGuard + Monitoring
#  Fresh Ubuntu 22.04 / 24.04, run as root.
#
#  Main server (panel):   sudo ./install-neta-panel.sh
#  Second server (node):  sudo ROLE=node ./install-neta-panel.sh
#     (copy /root/neta-node-bundle.tar.gz from main to node /root first)
#
#  Non-interactive example:
#  sudo ROLE=main ADMIN_USER=neta ADMIN_PASS='...' SECOND_IP=1.2.3.4 ./install-neta-panel.sh
# ============================================================
set -euo pipefail

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  sed -n '2,14p' "$0"; exit 0
fi
if [[ $EUID -ne 0 ]]; then echo "Run as root: sudo $0"; exit 1; fi

ROLE="${ROLE:-}"
ADMIN_USER="${ADMIN_USER:-}"
ADMIN_PASS="${ADMIN_PASS:-}"
FIRST_USER="${FIRST_USER:-}"
FIRST_PASS="${FIRST_PASS:-}"
SECOND_IP="${SECOND_IP:-}"
PSK="${PSK:-}"
SERVER_IP="${SERVER_IP:-}"
BUNDLE="/root/neta-node-bundle.tar.gz"

ask() { # ask VAR "prompt" [secret]
  local var="$1" prompt="$2" secret="${3:-}" val=""
  if [[ -n "${!var:-}" ]]; then return; fi
  if [[ -t 0 ]]; then
    if [[ "$secret" == "secret" ]]; then read -rsp "$prompt" val; echo; else read -rp "$prompt" val; fi
    printf -v "$var" '%s' "$val"
  fi
}

if [[ -z "$ROLE" && -t 0 ]]; then
  echo "1) Main server  = panel + L2TP + OpenVPN + WireGuard + monitoring"
  echo "2) Second server = node only (L2TP + OpenVPN + WireGuard + monitoring log)"
  read -rp "Choose 1 or 2 [1]: " choice
  [[ "$choice" == "2" ]] && ROLE="node" || ROLE="main"
fi
ROLE="${ROLE:-main}"
[[ "$ROLE" == "main" || "$ROLE" == "node" ]] || { echo "ROLE must be main or node"; exit 1; }

if [[ "$ROLE" == "main" ]]; then
  ask ADMIN_USER "Panel admin username [neta]: "; ADMIN_USER="${ADMIN_USER:-neta}"
  if [[ -z "$ADMIN_PASS" && -t 0 ]]; then
    ask ADMIN_PASS "Panel admin password: " secret
    [[ -n "$ADMIN_PASS" ]] || { echo "Admin password is required"; exit 1; }
    read -rsp "Repeat panel admin password: " ADMIN_PASS_CONFIRM; echo
    [[ "$ADMIN_PASS" == "$ADMIN_PASS_CONFIRM" ]] || { echo "ERROR: Passwords do not match. Run the installer again."; exit 1; }
  else
    ask ADMIN_PASS "Panel admin password: " secret
    [[ -n "$ADMIN_PASS" ]] || { echo "Admin password is required"; exit 1; }
  fi
  ask SECOND_IP "Second server IP (optional, Enter = single server): "
  FIRST_USER="${FIRST_USER:-$ADMIN_USER}"
  FIRST_PASS="${FIRST_PASS:-$ADMIN_PASS}"
fi

echo "==> Installing packages..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq python3 qrencode tcpdump wireguard wireguard-tools \
  openvpn easy-rsa strongswan xl2tpd ppp iptables iproute2 openssl curl ca-certificates >/dev/null

if [[ -z "$SERVER_IP" ]]; then
  SERVER_IP="$(curl -4 -fsS --max-time 8 https://ifconfig.me 2>/dev/null || true)"
  [[ -n "$SERVER_IP" ]] || SERVER_IP="$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')"
fi
DEFAULT_IFACE="$(ip route show default | awk '{print $5; exit}')"
echo "==> Role=$ROLE  Server IP=$SERVER_IP  Interface=$DEFAULT_IFACE"

# ---------- node bundle (shared OpenVPN certs / PSK / panel key) ----------
BUNDLE_DIR=""
if [[ "$ROLE" == "node" && -f "$BUNDLE" ]]; then
  BUNDLE_DIR="$(mktemp -d)"
  tar -xzf "$BUNDLE" -C "$BUNDLE_DIR"
  [[ -z "$PSK" && -f "$BUNDLE_DIR/psk.txt" ]] && PSK="$(cat "$BUNDLE_DIR/psk.txt")"
  echo "==> Using node bundle from main server"
fi
PSK="${PSK:-$(openssl rand -hex 12)}"

# ---------- kernel / NAT ----------
cat > /etc/sysctl.d/99-neta-panel.conf <<'EOF'
net.ipv4.ip_forward=1
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
sysctl -p /etc/sysctl.d/99-neta-panel.conf >/dev/null 2>&1 || sysctl -w net.ipv4.ip_forward=1 >/dev/null

cat > /usr/local/sbin/neta-nat.sh <<EOF
#!/bin/sh
IFACE="\$(ip route show default | awk '{print \$5; exit}')"
for net in 10.10.10.0/24 10.20.23.0/24 10.30.0.0/16; do
  iptables -t nat -C POSTROUTING -s "\$net" -o "\$IFACE" -j MASQUERADE 2>/dev/null || \\
    iptables -t nat -A POSTROUTING -s "\$net" -o "\$IFACE" -j MASQUERADE
done
iptables -C FORWARD -j ACCEPT 2>/dev/null || iptables -A FORWARD -j ACCEPT
EOF
chmod +x /usr/local/sbin/neta-nat.sh
cat > /etc/systemd/system/neta-nat.service <<'EOF'
[Unit]
Description=Neta panel NAT rules
After=network.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/neta-nat.sh
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now neta-nat.service >/dev/null 2>&1 || /usr/local/sbin/neta-nat.sh

# ---------- OpenVPN (UDP 15021, tls-auth, compression) ----------
echo "==> OpenVPN..."
mkdir -p /etc/openvpn/server /etc/openvpn/easy-rsa/pki/issued /etc/openvpn/easy-rsa/pki/private /opt/openvpn-panel
if [[ -n "$BUNDLE_DIR" && -f "$BUNDLE_DIR/openvpn/ca.crt" ]]; then
  cp "$BUNDLE_DIR/openvpn/ca.crt" "$BUNDLE_DIR/openvpn/server.crt" \
     "$BUNDLE_DIR/openvpn/server.key" "$BUNDLE_DIR/openvpn/ta.key" /etc/openvpn/server/
  cp "$BUNDLE_DIR/openvpn/neta.crt" /etc/openvpn/easy-rsa/pki/issued/neta.crt
  cp "$BUNDLE_DIR/openvpn/neta.key" /etc/openvpn/easy-rsa/pki/private/neta.key
elif [[ ! -f /etc/openvpn/server/ca.crt ]]; then
  rm -rf /etc/openvpn/easy-rsa
  make-cadir /etc/openvpn/easy-rsa >/dev/null 2>&1 || cp -r /usr/share/easy-rsa /etc/openvpn/easy-rsa
  cd /etc/openvpn/easy-rsa
  export EASYRSA_BATCH=1 EASYRSA_REQ_CN="Neta VPN CA"
  ./easyrsa init-pki >/dev/null
  ./easyrsa build-ca nopass >/dev/null
  ./easyrsa gen-req server nopass >/dev/null
  ./easyrsa sign-req server server >/dev/null
  ./easyrsa gen-req neta nopass >/dev/null
  ./easyrsa sign-req client neta >/dev/null
  cp pki/ca.crt pki/issued/server.crt pki/private/server.key /etc/openvpn/server/
  cd /
fi
[[ -f /etc/openvpn/server/ta.key ]] || openvpn --genkey secret /etc/openvpn/server/ta.key 2>/dev/null \
  || openvpn --genkey --secret /etc/openvpn/server/ta.key
chmod 600 /etc/openvpn/server/server.key /etc/openvpn/server/ta.key

cat > /opt/openvpn-panel/auth.py <<'PYEOF'
#!/usr/bin/env python3
import os, json, sys
username=os.environ.get('username','')
password=os.environ.get('password','')
try:
    users=json.load(open('/opt/openvpn-panel/users.json'))
except Exception:
    sys.exit(1)
for user in users:
    if user.get('username')==username and user.get('password')==password and user.get('enabled',True):
        quota=float(user.get('quota_gb',0) or 0)
        if quota>0 and int(user.get('used_bytes',0))>=quota*1024**3:
            sys.exit(1)
        sys.exit(0)
sys.exit(1)
PYEOF
chmod 755 /opt/openvpn-panel/auth.py
[[ -f /opt/openvpn-panel/users.json ]] || echo '[]' > /opt/openvpn-panel/users.json
chgrp nogroup /opt/openvpn-panel/users.json; chmod 640 /opt/openvpn-panel/users.json

cat > /etc/openvpn/server/udp15021.conf <<'EOF'
port 15021
proto udp
dev tun
topology subnet
server 10.20.23.0 255.255.255.0
push "redirect-gateway def1 bypass-dhcp"
push "dhcp-option DNS 8.8.8.8"
push "dhcp-option DNS 9.9.9.9"
push "compress lzo"
push "reneg-sec 0"
keepalive 10 120
cipher AES-128-GCM
data-ciphers AES-128-GCM:AES-256-GCM
auth SHA256
compress lzo
allow-compression yes
tls-auth ta.key 0
ca ca.crt
cert server.crt
key server.key
dh none
ecdh-curve prime256v1
auth-user-pass-verify /opt/openvpn-panel/auth.py via-env
script-security 3
username-as-common-name
user nobody
group nogroup
persist-key
persist-tun
status /var/log/openvpn-udp15021-status.log
log-append /var/log/openvpn-udp15021.log
verb 3
explicit-exit-notify 1
management 127.0.0.1 7505
duplicate-cn
max-clients 100
reneg-sec 0
tun-mtu 1280
mssfix 1240
sndbuf 524288
rcvbuf 524288
push "sndbuf 524288"
push "rcvbuf 524288"
fast-io
EOF
systemctl enable openvpn-server@udp15021 >/dev/null 2>&1 || true
systemctl restart openvpn-server@udp15021

# ---------- L2TP/IPsec PSK ----------
echo "==> L2TP/IPsec..."
cat > /etc/ipsec.conf <<'EOF'
config setup
    charondebug="ike 1, knl 1, cfg 0"
    uniqueids=no

conn L2TP-PSK
    keyexchange=ikev1
    authby=secret
    type=transport
    left=%defaultroute
    leftprotoport=17/1701
    right=%any
    rightprotoport=17/%any
    auto=add
    ike=aes256-sha1-modp1024,aes128-sha1-modp1024,3des-sha1-modp1024!
    esp=aes256-sha1,aes128-sha1,3des-sha1!
    dpdaction=clear
    dpddelay=300s
EOF
printf ': PSK "%s"\n' "$PSK" > /etc/ipsec.secrets
chmod 600 /etc/ipsec.secrets
cat > /etc/xl2tpd/xl2tpd.conf <<'EOF'
[global]
port = 1701
access control = no

[lns default]
ip range = 10.10.10.10-10.10.10.100
local ip = 10.10.10.1
require chap = yes
refuse pap = yes
require authentication = yes
name = l2tpd
pppoptfile = /etc/ppp/options.xl2tpd
length bit = yes
EOF
cat > /etc/ppp/options.xl2tpd <<'EOF'
ipcp-accept-local
ipcp-accept-remote
ms-dns 8.8.8.8
ms-dns 9.9.9.9
auth
crtscts
idle 1800
mtu 1280
mru 1280
lock
connect-delay 5000
refuse-pap
require-mschap-v2
EOF
[[ -f /etc/ppp/chap-secrets ]] || touch /etc/ppp/chap-secrets
chmod 600 /etc/ppp/chap-secrets
mkdir -p /var/lib/l2tp-sessions
touch /var/log/l2tp-accounting.log
cat > /etc/ppp/ip-up.d/999l2tp-accounting <<'EOF'
#!/bin/sh
iface="$1"
remote_ip="$5"
username="${PEERNAME:-unknown}"
mkdir -p /var/lib/l2tp-sessions
printf '%s %s %s\n' "$username" "$remote_ip" "$(date +%s)" > "/var/lib/l2tp-sessions/$iface"
printf '%s up %s %s %s 0 0\n' "$(date +%s)" "$iface" "$username" "$remote_ip" >> /var/log/l2tp-accounting.log
EOF
cat > /etc/ppp/ip-down.d/999l2tp-accounting <<'EOF'
#!/bin/sh
iface="$1"
remote_ip="$5"
username="${PEERNAME:-unknown}"
rx=$(cat "/sys/class/net/$iface/statistics/rx_bytes" 2>/dev/null || echo 0)
tx=$(cat "/sys/class/net/$iface/statistics/tx_bytes" 2>/dev/null || echo 0)
printf '%s down %s %s %s %s %s\n' "$(date +%s)" "$iface" "$username" "$remote_ip" "$rx" "$tx" >> /var/log/l2tp-accounting.log
rm -f "/var/lib/l2tp-sessions/$iface"
EOF
chmod +x /etc/ppp/ip-up.d/999l2tp-accounting /etc/ppp/ip-down.d/999l2tp-accounting
systemctl enable strongswan-starter >/dev/null 2>&1 || systemctl enable ipsec >/dev/null 2>&1 || true
systemctl restart strongswan-starter 2>/dev/null || systemctl restart ipsec 2>/dev/null || true
systemctl enable xl2tpd >/dev/null 2>&1 || true
systemctl restart xl2tpd

# ---------- WireGuard (UDP 15022) ----------
echo "==> WireGuard..."
mkdir -p /etc/wireguard
if [[ ! -f /etc/wireguard/server_private.key ]]; then
  (umask 077; wg genkey > /etc/wireguard/server_private.key)
fi
chmod 600 /etc/wireguard/server_private.key
wg pubkey < /etc/wireguard/server_private.key > /etc/wireguard/server_public.key
if [[ "$ROLE" == "main" ]]; then WG_IFACE="wg0"; WG_SUBNET="41"; else WG_IFACE="wg1"; WG_SUBNET="31"; fi
if [[ ! -f "/etc/wireguard/${WG_IFACE}.conf" ]]; then
  cat > "/etc/wireguard/${WG_IFACE}.conf" <<EOF
[Interface]
Address = 10.30.${WG_SUBNET}.1/16
ListenPort = 15022
PrivateKey = $(cat /etc/wireguard/server_private.key)
MTU = 1160
PostUp = iptables -A FORWARD -i ${WG_IFACE} -j ACCEPT; iptables -A FORWARD -o ${WG_IFACE} -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT; iptables -t nat -A POSTROUTING -s 10.30.0.0/16 -o ${DEFAULT_IFACE} -j MASQUERADE
PostDown = iptables -D FORWARD -i ${WG_IFACE} -j ACCEPT; iptables -D FORWARD -o ${WG_IFACE} -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT; iptables -t nat -D POSTROUTING -s 10.30.0.0/16 -o ${DEFAULT_IFACE} -j MASQUERADE
EOF
  chmod 600 "/etc/wireguard/${WG_IFACE}.conf"
fi
systemctl enable "wg-quick@${WG_IFACE}" >/dev/null 2>&1 || true
systemctl restart "wg-quick@${WG_IFACE}" || true

# ---------- Monitoring DNS logger (24h retention) ----------
echo "==> Monitoring logger..."
base64 -d <<'B64EOF' | gunzip > /opt/panel-dns-log.py
H4sIAMA1LmsC/7VW4XLaRhD+r6fYptORVIMAO8m0tNTj2LihcTBjiMeNcTWydIBq6U65O+GQ4Hfv7kkIsOM4nU41jNDt7e7t7X37
7X3/XSNXsnEd8wbjc8gWeib4nvXs2bNBoFQ8Z3DUH0Ik0iDmkIjplEmYCAl6xiALOEsgFTzWQsZ8ioIp8yzrMMh0LpkCwZMFZAmZ
kpcPOZMxikORkvZEihTOB33QOSdHKr/mTCsIeGQFWcZ4pOCzVjVQMqyVIdTgg15kDGVMzpm8gz+Gp31IYs6UB32BESwSEUSNUHDN
uPasN4xlZSAUchIoDbvPYSZyqTzaphWnmZAa/lYCvQtcTpL7/DqTImSKll/gS8cps6xh9+y8ewYdknmBnM4vW1cQTyBh3FmJXPgN
WsASxcDGbKUBX9jWyenv/uBg9BpN7cY8kA1MZcPkrx5x5dHiiW29PbjwX/056g5RbbcJP0KribEWf9ZZd9Ttj3qnfX/YPTztHxkl
mt172Wxax72TkYnMsR3MF2Am0cwrfs0GKuKhbUzsohTlrZf35HsruQu2BdVj46FAHmUQYf5Mvl7s2a510ut3cU3JPDzTLE6YY2yk
/ZczjnbGHr5ccPbb4+HOWO3gR48vT3Pt4sDd7w2g0lq/XPPGHD6cGnsv9tplWNImwc4++oTxJX4H+fjK3QfnYHmAz/L1aDQYLofn
h6+Wh/2Dt93lYHS2fHuxHF2MlsOzc3e8XzlyLg/q74P6p2b9Z98b168oBBg7uL3hm97AH747Pu5dmMx6Ma8HUSTxnLPArgEKspfr
QSLCICm+Am7+ZyJlxXzprHtxcDhCX59tozwTSpOiGRQIt+8sy4rYBDKZc+aLJPIRyFQ3jts2ESNoCdWPgBrEhOoUSiOPIE5WYa7F
ZIJLE5I9ejku1OEBqoyylot2dfq3sZ6BwHp0ViiuofdQRFjEHTvXk/pPuAcmpZCqY8dTLiSzXQgUTNobEIKiTDGCiSdZEJmR4xoN
9jFkmYau+YsFX9tJhlTCzfCGNt2ByyszIhIiF0C8RK7WNlvR04MVOkFa0A7VmUcEoRyycb0p046tFcbfdLFwO2Wats1Xi3sFKxWm
lcbjsZu0IxHFPGdFWlPaQMUFO4gQFBU4XGcZRQiJW/thlu8ndeLdylizIpMUYRGVUJhgpN2QFb5WC7oPz9aopmLOnK2oWvZT55Jh
dyiBSqhdYVOyEIFHAL8rdoXxIRGjoGnGXwC1kROEfTO5jdBiPzl5vIdAO/hSgspFREgcXXG4NzDGVfCXtg6zKMfUo5+6Kdm6Kdi6
NuVYj+lNxE2D9/SWQtBUQbNXtcqV0hGG19lcqzfo1kiOFbEpP+qe99+dnGArYR91ZyRzbDPX+UTFn1in5T7ANJl5hfd11lOCD3Ku
lwY6nBkgoo6MM8ddAxLRzoWG9CtANDgwpWjKIvWmUuSZ03LdX0wz6MBKtLv2azrvxtQeKpcXg7XwuYv1dcuk45aB2Z79ILTSCndb
fuFvgx4ruUd3ACoMZ4OJ3Sf2hWvgmmYddFs4esLkhi2I3zfuGVshY6bqJbINYaA68QX8ig3zCc+F1SVaXBGw1aZbujQU83Rl2G3i
s+1tXUw3bZgbdNzU8AO3VUaDxZ9iCVVBzjEmvA3cres71wVHFNRHmFfOZ2K8NtDVysY946fZuV02oPbqrvWABLcf2wAC1csrmV3c
yVBQXJPunnDAuMJboh+oMI47xwFemFwinzHfAAzFP0lyNXPWshWn7HSgtXVMW41tg1GQ1umOdK8ZfY1xHu0kq5jCRKj7yl/jt3v2
/4rOvq3RPBruf1ny25at+kFlkuBxrI7pB6ySZhM62ALaTycXDbEnZYGeUakROVYRU5VUN+RH9/no0Xzr8fy/R1T2Tdym7/MgZb5P
mbF9nyrO9+3Comip1j/FGDwdnQ0AAA==
B64EOF
chmod 755 /opt/panel-dns-log.py
touch /var/log/panel-dns.jsonl; chmod 600 /var/log/panel-dns.jsonl
LOGGER_ARG="germany"; [[ "$ROLE" == "node" ]] && LOGGER_ARG="turkey"
cat > /etc/systemd/system/panel-dns-log.service <<EOF
[Unit]
Description=Panel DNS domain logger (monitoring)
After=network.target
[Service]
ExecStart=/usr/bin/python3 /opt/panel-dns-log.py ${LOGGER_ARG}
Restart=always
RestartSec=3
Nice=10
[Install]
WantedBy=multi-user.target
EOF

# ---------- Panel (main only) ----------
if [[ "$ROLE" == "main" ]]; then
  echo "==> Panel..."
  mkdir -p /opt/l2tp-panel /root/.ssh
  chmod 700 /root/.ssh
  base64 -d <<'B64EOF' | gunzip > /opt/l2tp-panel/app.py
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
B64EOF
  chmod 700 /opt/l2tp-panel/app.py
  if [[ ! -f /opt/l2tp-panel/cert.pem ]]; then
    openssl req -x509 -newkey rsa:2048 -keyout /opt/l2tp-panel/key.pem \
      -out /opt/l2tp-panel/cert.pem -days 3650 -nodes \
      -subj "/CN=${SERVER_IP}" -addext "subjectAltName=IP:${SERVER_IP}" >/dev/null 2>&1
    chmod 600 /opt/l2tp-panel/key.pem
  fi
  [[ -f /root/.ssh/l2tp_panel_ed25519 ]] || \
    ssh-keygen -t ed25519 -N '' -f /root/.ssh/l2tp_panel_ed25519 -q
  ADMIN_USER="$ADMIN_USER" ADMIN_PASS="$ADMIN_PASS" FIRST_USER="$FIRST_USER" \
  FIRST_PASS="$FIRST_PASS" SERVER_IP="$SERVER_IP" SECOND_IP="$SECOND_IP" PSK="$PSK" \
  python3 - <<'PYEOF'
import hashlib, json, os, secrets
base = '/opt/l2tp-panel'
salt = secrets.token_bytes(16)
admin_pass = os.environ['ADMIN_PASS']
config = {
    'admin_username': os.environ['ADMIN_USER'],
    'admin_salt': salt.hex(),
    'admin_hash': hashlib.pbkdf2_hmac('sha256', admin_pass.encode(), salt, 200000).hex(),
    'certfile': base + '/cert.pem',
    'keyfile': base + '/key.pem',
    'germany_ip': os.environ['SERVER_IP'],
    'turkey_ip': os.environ.get('SECOND_IP', ''),
    'port': 8443,
    'psk': os.environ['PSK'],
    'marzban_subscription_url': '',
}
with open(base + '/config.json', 'w') as f:
    json.dump(config, f, ensure_ascii=False, indent=2)
os.chmod(base + '/config.json', 0o600)
if not os.path.exists(base + '/users.json'):
    users = [{
        'username': os.environ['FIRST_USER'],
        'password': os.environ['FIRST_PASS'],
        'enabled': True, 'quota_gb': 0, 'used_bytes': 0,
        'download_bytes': 0, 'upload_bytes': 0, 'quota_exceeded': False,
        'sub_token': secrets.token_urlsafe(24),
    }]
    with open(base + '/users.json', 'w') as f:
        json.dump(users, f, ensure_ascii=False, indent=2)
    os.chmod(base + '/users.json', 0o600)
if not os.path.exists(base + '/accounting_state.json'):
    with open(base + '/accounting_state.json', 'w') as f:
        json.dump({'sessions': {}, 'processed_down': []}, f)
PYEOF
  cat > /etc/systemd/system/l2tp-panel.service <<'EOF'
[Unit]
Description=L2TP Panel
After=network.target
[Service]
Type=simple
ExecStart=/usr/bin/python3 /opt/l2tp-panel/app.py
Restart=always
RestartSec=3
WorkingDirectory=/opt/l2tp-panel
[Install]
WantedBy=multi-user.target
EOF
  # Bundle for the second server (SECRET: contains private keys + PSK)
  BUNDLE_TMP="$(mktemp -d)"
  mkdir -p "$BUNDLE_TMP/openvpn"
  cp /etc/openvpn/server/ca.crt /etc/openvpn/server/server.crt \
     /etc/openvpn/server/server.key /etc/openvpn/server/ta.key "$BUNDLE_TMP/openvpn/"
  cp /etc/openvpn/easy-rsa/pki/issued/neta.crt "$BUNDLE_TMP/openvpn/neta.crt"
  cp /etc/openvpn/easy-rsa/pki/private/neta.key "$BUNDLE_TMP/openvpn/neta.key"
  printf '%s' "$PSK" > "$BUNDLE_TMP/psk.txt"
  cp /root/.ssh/l2tp_panel_ed25519.pub "$BUNDLE_TMP/panel.pub"
  tar -czf "$BUNDLE" -C "$BUNDLE_TMP" .
  chmod 600 "$BUNDLE"
  rm -rf "$BUNDLE_TMP"
fi

# ---------- node: trust panel key ----------
if [[ "$ROLE" == "node" && -n "$BUNDLE_DIR" && -f "$BUNDLE_DIR/panel.pub" ]]; then
  mkdir -p /root/.ssh; chmod 700 /root/.ssh
  touch /root/.ssh/authorized_keys; chmod 600 /root/.ssh/authorized_keys
  grep -qxF "$(cat "$BUNDLE_DIR/panel.pub")" /root/.ssh/authorized_keys || \
    cat "$BUNDLE_DIR/panel.pub" >> /root/.ssh/authorized_keys
  echo "==> Panel SSH key added"
fi
[[ -n "$BUNDLE_DIR" ]] && rm -rf "$BUNDLE_DIR"

# ---------- firewall (only if ufw is active) ----------
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow 8443/tcp >/dev/null; ufw allow 15021/udp >/dev/null; ufw allow 15022/udp >/dev/null
  ufw allow 500/udp >/dev/null; ufw allow 4500/udp >/dev/null; ufw allow 1701/udp >/dev/null
fi

systemctl daemon-reload
systemctl enable panel-dns-log >/dev/null 2>&1 || true
systemctl restart panel-dns-log
if [[ "$ROLE" == "main" ]]; then
  systemctl enable l2tp-panel >/dev/null 2>&1 || true
  systemctl restart l2tp-panel
  sleep 3
  # First sync: create WireGuard peers / chap-secrets / OpenVPN users
  python3 - <<'PYEOF' || true
import importlib.util
spec = importlib.util.spec_from_file_location('panel', '/opt/l2tp-panel/app.py')
mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
print('sync errors:', mod.sync_users(mod.users()))
PYEOF
fi

echo
echo "============================================================"
echo " INSTALLATION COMPLETE / نصب کامل شد  role=$ROLE"
if [[ "$ROLE" == "main" ]]; then
  echo " Panel URL:       https://${SERVER_IP}:8443/"
  echo " Monitoring URL:  https://${SERVER_IP}:8443/monitoring"
  echo " Panel username:  ${ADMIN_USER}"
  echo " Panel password:  ${ADMIN_PASS}"
  echo " VPN username:    ${FIRST_USER}"
  echo " VPN password:    ${FIRST_PASS}"
  echo " L2TP PSK:        ${PSK}"
  echo " Ports: panel 8443/tcp, OpenVPN 15021/udp, WireGuard 15022/udp, L2TP 500/4500/1701 udp"
  echo " Node bundle (SECRET, keep private): ${BUNDLE}"
  echo " For a second server: copy that bundle to its /root, then run:"
  echo "   sudo ROLE=node ./install-neta-panel.sh"
  echo " Then set SECOND_IP in /opt/l2tp-panel/config.json (turkey_ip) and restart l2tp-panel."
else
  echo " Node ready. L2TP PSK: ${PSK}"
  echo " OpenVPN 15021/udp, WireGuard 15022/udp, L2TP 500/4500/1701 udp"
fi
echo "============================================================"
