#!/usr/bin/env bash
# Sets up ad blocking (Pi-hole), private DNS lookups (Unbound) and a Tailscale
# exit node on a Raspberry Pi. Everything is reached through Tailscale only, so
# no port forwarding is needed and nothing is exposed to the local network.
#
# Run it on the Pi as your normal user:   bash install.sh
# It is safe to run again. A second run just checks and repairs the settings.

set -euo pipefail

ADMIN_PORT=8081
UNBOUND_PORT=5335
UNBOUND_CONF=/etc/unbound/unbound.conf.d/pi-hole.conf
BLOCKLIST=https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts
PIHOLE_INSTALLER=https://install.pi-hole.net

say() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
note() { printf '    %s\n' "$*"; }
die() { printf '\n\033[31mStopped: %s\033[0m\n' "$*" >&2; exit 1; }

if [[ ${EUID} -eq 0 ]]; then
  die "Run this as your normal user, without sudo. It asks for your password when it needs it."
fi
if [[ "$(uname -s)" != Linux ]] || ! command -v apt-get >/dev/null; then
  die "This script is for Raspberry Pi OS (or another Debian-based Linux)."
fi
sudo -v || die "Couldn't get sudo access."

# ---------------------------------------------------------------- Tailscale --
say "Checking Tailscale"
if ! command -v tailscale >/dev/null; then
  note "Installing Tailscale."
  curl -fsSL https://tailscale.com/install.sh | sh
fi
if ! tailscale ip -4 >/dev/null 2>&1; then
  note "Signing in to Tailscale. Open the link it prints on any device."
  sudo tailscale up
fi
TS_IP=$(tailscale ip -4 | head -n1)
[[ -n ${TS_IP} ]] || die "Tailscale isn't connected. Run: sudo tailscale up"
ip link show tailscale0 >/dev/null 2>&1 || die "The tailscale0 network interface is missing. Try: sudo systemctl restart tailscaled"
note "This Pi's Tailscale address is ${TS_IP}."

# The Pi keeps using its normal DNS for itself. If it used the tailnet DNS
# setting (which will point at this Pi), it would ask itself in a loop.
sudo tailscale set --accept-dns=false

# ------------------------------------------------------------------ Unbound --
say "Installing Unbound (private DNS lookups)"
sudo apt-get update -q
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q unbound dnsutils curl ca-certificates

# Unbound normally asks the internet's root DNS servers directly, so no single
# company sees every site you visit. Some apartment and ISP networks intercept
# or block that. In that case it sends lookups to Quad9 over an encrypted
# connection instead, so the building's network still can't read them.
roots_reachable() {
  local udp tcp chaos
  udp=$(dig @198.41.0.4 . NS +norec +time=3 +tries=1 2>/dev/null | grep 'flags:' || true)
  tcp=$(dig @198.41.0.4 . NS +norec +tcp +time=3 +tries=1 2>/dev/null | grep 'flags:' || true)
  chaos=$(dig @198.41.0.4 version.bind CH TXT +short +time=3 +tries=1 2>/dev/null || true)
  [[ ${udp} == *" aa"* && ${udp} != *" ra"* && ${tcp} == *" aa"* && ${chaos} == *ATLAS* ]]
}

write_unbound_conf() {
  local mode=$1
  {
    cat <<EOF
# Written by pi-privacy install.sh. Pi-hole sends its lookups here.
server:
    verbosity: 0
    interface: 127.0.0.1
    port: ${UNBOUND_PORT}
    do-ip4: yes
    do-udp: yes
    do-tcp: yes
    do-ip6: no
    prefer-ip6: no
    harden-glue: yes
    harden-dnssec-stripped: yes
    use-caps-for-id: no
    edns-buffer-size: 1232
    prefetch: yes
    num-threads: 1
    private-address: 192.168.0.0/16
    private-address: 169.254.0.0/16
    private-address: 172.16.0.0/12
    private-address: 10.0.0.0/8
    private-address: fd00::/8
    private-address: fe80::/10
    private-address: 192.0.2.0/24
    private-address: 198.51.100.0/24
    private-address: 203.0.113.0/24
    private-address: 255.255.255.255/32
    private-address: 2001:db8::/32
EOF
    if [[ ${mode} == encrypted ]]; then
      cat <<'EOF'
    tls-cert-bundle: /etc/ssl/certs/ca-certificates.crt

forward-zone:
    name: "."
    forward-tls-upstream: yes
    forward-addr: 9.9.9.9@853#dns.quad9.net
    forward-addr: 149.112.112.112@853#dns.quad9.net
EOF
    elif [[ ${mode} == plain ]]; then
      cat <<'EOF'

forward-zone:
    name: "."
    forward-addr: 9.9.9.9
    forward-addr: 149.112.112.112
EOF
    fi
  } | sudo tee "${UNBOUND_CONF}" >/dev/null
}

unbound_works() {
  local _
  for _ in 1 2 3 4 5 6; do
    if [[ -n $(dig +short +time=5 +tries=1 example.com @127.0.0.1 -p "${UNBOUND_PORT}" 2>/dev/null | grep -E '^[0-9.]+$' || true) ]]; then
      return 0
    fi
    sleep 2
  done
  return 1
}

start_unbound() {
  sudo unbound-checkconf >/dev/null || die "Unbound's settings are invalid. See: sudo unbound-checkconf"
  sudo systemctl enable unbound >/dev/null 2>&1
  sudo systemctl restart unbound
}

# Debian's openresolv hook would point the Pi's own DNS at Unbound on the
# wrong port. Pi-hole's guide says to switch it off.
if systemctl list-unit-files unbound-resolvconf.service >/dev/null 2>&1; then
  sudo systemctl disable --now unbound-resolvconf.service >/dev/null 2>&1 || true
fi
if [[ -f /etc/resolvconf.conf ]]; then
  sudo sed -Ei 's/^unbound_conf=/#unbound_conf=/' /etc/resolvconf.conf
fi
sudo rm -f /etc/unbound/unbound.conf.d/resolvconf_resolvers.conf

if roots_reachable; then
  modes=(direct encrypted plain)
  note "This network lets the Pi talk to the root DNS servers directly."
else
  modes=(encrypted plain)
  note "This network blocks or intercepts direct DNS. Using encrypted DNS to Quad9 instead."
fi
MODE=
for try in "${modes[@]}"; do
  write_unbound_conf "${try}"
  start_unbound
  if unbound_works; then
    MODE=${try}
    break
  fi
  note "That didn't work on this network. Trying another way."
done
[[ -n ${MODE} ]] || die "Unbound can't look anything up on this network. See: sudo journalctl -u unbound"
note "Unbound is working."

# ------------------------------------------------------------------ Pi-hole --
say "Installing Pi-hole (ad blocking)"
# dns.listeningMode SINGLE with dns.interface tailscale0 means Pi-hole only
# answers devices on your tailnet. Other people on the apartment network get
# no answer. The admin page only listens inside the Pi and is shared to your
# tailnet with Tailscale below.
FRESH=false
if ! command -v pihole >/dev/null; then
  FRESH=true
  if [[ ! -f /etc/pihole/pihole.toml ]]; then
    # Pi-hole's installer skips all its setup questions when this file exists
    # and it is run with --unattended.
    sudo install -d -m 755 /etc/pihole
    sudo tee /etc/pihole/pihole.toml >/dev/null <<EOF
[dns]
  upstreams = ["127.0.0.1#${UNBOUND_PORT}"]
  interface = "tailscale0"
  listeningMode = "SINGLE"

[webserver]
  port = "127.0.0.1:${ADMIN_PORT}"
EOF
  fi
  installer=$(mktemp)
  curl -fsSL "${PIHOLE_INSTALLER}" -o "${installer}" || die "Couldn't download the Pi-hole installer."
  sudo bash "${installer}" --unattended || die "The Pi-hole installer stopped. Its log is in /etc/pihole/install.log"
  rm -f "${installer}"
fi
command -v pihole >/dev/null || die "Pi-hole didn't install."

set_pihole() {
  sudo pihole-FTL --config "$1" "$2" >/dev/null || die "Couldn't set Pi-hole's $1 setting."
}
set_pihole dns.upstreams "[\"127.0.0.1#${UNBOUND_PORT}\"]"
set_pihole dns.interface tailscale0
set_pihole dns.listeningMode SINGLE
set_pihole webserver.port "127.0.0.1:${ADMIN_PORT}"
sudo systemctl restart pihole-FTL

# Add the standard blocklist if there are no blocklists yet.
lists=$(sudo pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT COUNT(*) FROM adlist;" 2>/dev/null || echo 0)
if [[ ${lists} == 0 ]]; then
  note "Adding StevenBlack's blocklist."
  sudo /opt/pihole/gravity.sh --addadlist "${BLOCKLIST}" >/dev/null
  sudo pihole -g
fi

if [[ ${FRESH} == true ]]; then
  say "Choose a password for the Pi-hole admin page"
  sudo pihole setpassword
fi

# Share the admin page with your tailnet only.
sudo tailscale serve --bg --tcp "${ADMIN_PORT}" "tcp://127.0.0.1:${ADMIN_PORT}" >/dev/null

# ---------------------------------------------------------------- Exit node --
say "Turning the Pi into a Tailscale exit node"
sudo tee /etc/sysctl.d/99-tailscale.conf >/dev/null <<'EOF'
# Lets Tailscale send other devices' internet traffic through this Pi.
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
EOF
sudo sysctl -q -p /etc/sysctl.d/99-tailscale.conf
sudo tailscale set --advertise-exit-node

# -------------------------------------------------------------------- Check --
say "Checking everything works"
ok=true
answer=$(dig +short +time=5 +tries=2 example.com @"${TS_IP}" 2>/dev/null | grep -E '^[0-9.]+$' | head -n1 || true)
if [[ -n ${answer} ]]; then
  note "Pi-hole answers on ${TS_IP}. example.com is ${answer}."
else
  note "Pi-hole didn't answer on ${TS_IP}. See: sudo journalctl -u pihole-FTL"
  ok=false
fi
blocked=$(dig +short +time=5 +tries=2 doubleclick.net @"${TS_IP}" 2>/dev/null | head -n1 || true)
if [[ ${blocked} == 0.0.0.0 ]]; then
  note "Ads are blocked. doubleclick.net returns 0.0.0.0."
else
  note "doubleclick.net wasn't blocked (got '${blocked}'). The blocklist may still be loading."
  ok=false
fi
case ${MODE} in
  direct) note "Lookups go straight to the root DNS servers through Unbound." ;;
  encrypted) note "Lookups go to Quad9 over encrypted DNS through Unbound." ;;
  plain) note "This network blocks encrypted DNS, so lookups go to Quad9 unencrypted. Ad blocking still works." ;;
esac

host=$(hostname)
cat <<EOF

$( [[ ${ok} == true ]] && echo "All done." || echo "Finished, but a check above didn't pass." )

Three things to do in the Tailscale admin console (login.tailscale.com/admin):

  1. Approve the exit node.
     Machines → ${host} → the ... menu → Edit route settings → turn on "Use as exit node".

  2. Point your devices at Pi-hole.
     DNS → Nameservers → Add nameserver → Custom → enter ${TS_IP}
     Then turn on "Override DNS servers".

  3. (Optional) In Machines → ${host} → ... → Disable key expiry, so the Pi
     doesn't drop off your tailnet in a few months.

Using it:
  Ad blocking works on every device that has Tailscale switched on.
  To send all your internet traffic through the Pi, pick "${host}" as the
  exit node in the Tailscale app.
  Pi-hole's admin page is at http://${host}:${ADMIN_PORT}/admin

If the Pi is switched off, devices with Tailscale on can't look up websites.
Switch Tailscale off on that device, or remove the nameserver in step 2.
EOF
