# shellcheck shell=bash
# Unbound setup shared by install.sh, nordvpn.sh and mullvad.sh.
# The calling script provides note() and runs as a normal user with sudo.

UNBOUND_PORT=5335
UNBOUND_CONF=/etc/unbound/unbound.conf.d/pi-hole.conf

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
# Written by pi-privacy. Pi-hole sends its lookups here.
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
  sudo unbound-checkconf >/dev/null || return 1
  sudo systemctl enable unbound >/dev/null 2>&1
  sudo systemctl restart unbound
}

# Debian's openresolv hook would point the Pi's own DNS at Unbound on the
# wrong port. Pi-hole's guide says to switch it off.
disable_unbound_resolvconf() {
  if systemctl list-unit-files unbound-resolvconf.service >/dev/null 2>&1; then
    sudo systemctl disable --now unbound-resolvconf.service >/dev/null 2>&1 || true
  fi
  if [[ -f /etc/resolvconf.conf ]]; then
    sudo sed -Ei 's/^unbound_conf=/#unbound_conf=/' /etc/resolvconf.conf
  fi
  sudo rm -f /etc/unbound/unbound.conf.d/resolvconf_resolvers.conf
}

# Picks the most private way of looking up websites that works on this
# network, and sets UNBOUND_MODE to direct, encrypted or plain.
setup_unbound() {
  local modes try
  if roots_reachable; then
    modes=(direct encrypted plain)
    note "This network lets the Pi talk to the root DNS servers directly."
  else
    modes=(encrypted plain)
    note "This network blocks or intercepts direct DNS. Using encrypted DNS to Quad9 instead."
  fi
  # shellcheck disable=SC2034  # read by the scripts that source this file
  UNBOUND_MODE=
  for try in "${modes[@]}"; do
    write_unbound_conf "${try}"
    if start_unbound && unbound_works; then
      # shellcheck disable=SC2034
      UNBOUND_MODE=${try}
      return 0
    fi
    note "That didn't work on this network. Trying another way."
  done
  return 1
}

describe_unbound_mode() {
  case $1 in
    direct) note "Lookups go straight to the root DNS servers through Unbound." ;;
    encrypted) note "Lookups go to Quad9 over encrypted DNS through Unbound." ;;
    plain) note "This network blocks encrypted DNS, so lookups go to Quad9 unencrypted. Ad blocking still works." ;;
  esac
}
