# shellcheck shell=bash
# Steps shared by nordvpn.sh and mullvad.sh.
#
# The calling script sets PROVIDER, PROVIDER_NAME, IFACE and DEFAULT_LOCATION,
# provides say(), note(), die() and HERE, sources lib/unbound.sh, defines the
# functions below, and then runs:  vpn_main "$@"
#
#   provider_install            install the VPN's software
#   provider_prepare LOCATION   sign in and choose a server, without connecting
#   provider_trouble            print a hint when the VPN doesn't work
#   provider_remove             switch the VPN off for good and remove it

HELPER=/usr/local/sbin/pi-privacy-vpn
CONF_DIR=/etc/pi-privacy
VPN_CONF=${CONF_DIR}/vpn.conf
MOTD=/etc/update-motd.d/90-pi-privacy
GUARD=pi-privacy-vpn-guard
GUARD_MINUTES=10
SETUP_RUNNING=false

helper() { sudo "${HELPER}" "$@"; }

conf_get() {
  [[ -r ${VPN_CONF} ]] || return 0
  sed -n "s/^$1=//p" "${VPN_CONF}" | head -n1
}

provider_name_of() {
  case $1 in nordvpn) echo NordVPN ;; mullvad) echo Mullvad ;; *) echo "$1" ;; esac
}

# wait_until SECONDS COMMAND...  tries COMMAND every 3 seconds until it works.
wait_until() {
  local end=$((SECONDS + $1))
  shift
  until "$@"; do
    ((SECONDS < end)) || return 1
    sleep 3
  done
}

tailscale_online() { [[ $(helper tailscale) == online ]]; }

vpn_usage() {
  cat <<EOF
Usage:
  bash ${PROVIDER}.sh                set up ${PROVIDER_NAME} with a server in ${DEFAULT_LOCATION}
  bash ${PROVIDER}.sh <location>     use another location (see below)
  bash ${PROVIDER}.sh status         check how it's going
  bash ${PROVIDER}.sh remove         switch ${PROVIDER_NAME} off and remove it
EOF
  provider_locations_help
}

vpn_main() {
  local first=${1:-} saved
  case ${first,,} in
    status) vpn_checks_basic; vpn_status ;;
    remove | uninstall) vpn_checks_basic; vpn_remove ;;
    on | start | connect | up)
      saved=$(conf_get LOCATION)
      vpn_setup "${saved:-${DEFAULT_LOCATION}}" ;;
    off | stop | disconnect | down | disable)
      printf '\nTo switch %s off and remove it, run:  bash %s.sh remove\n' "${PROVIDER_NAME}" "${PROVIDER}"
      printf 'To stop just one device using it, turn off the exit node in its Tailscale app.\n\n' ;;
    help | -h | --help) vpn_usage ;;
    *) vpn_setup "$@" ;;
  esac
}

vpn_checks_basic() {
  [[ ${EUID} -ne 0 ]] || die "Run this as your normal user, without sudo. It asks for your password when it needs it."
  if [[ "$(uname -s)" != Linux ]] || ! command -v apt-get >/dev/null; then
    die "This script is for Raspberry Pi OS (or another Debian-based Linux)."
  fi
  sudo -v || die "Couldn't get sudo access."
}

# ------------------------------------------------------------- the guard --
# A timer that undoes the setup if it doesn't finish, for example because the
# connection to the Pi dropped halfway. Finishing the setup cancels it.
arm_guard() {
  disarm_guard
  sudo systemd-run --quiet --unit="${GUARD}" --on-active="${GUARD_MINUTES}min" \
    --timer-property=AccuracySec=1s "${HELPER}" rollback
}

disarm_guard() {
  sudo systemctl stop "${GUARD}.timer" >/dev/null 2>&1 || true
  sudo systemctl reset-failed "${GUARD}.timer" "${GUARD}.service" >/dev/null 2>&1 || true
}

# If the setup stops partway (an error, Ctrl+C or a dropped connection), put
# the Pi back the way it was.
on_exit() {
  local status=$?
  if [[ ${SETUP_RUNNING} == true ]]; then
    SETUP_RUNNING=false
    printf '\n'
    if sudo -n "${HELPER}" undo >/dev/null 2>&1; then
      sudo -n "${HELPER}" restore-conf >/dev/null 2>&1 || true
      disarm_guard
      note "${PROVIDER_NAME} is switched off again and the kill switch is removed, so the Pi"
      note "works like it did before. Devices using it as their exit node are not going"
      note "through ${PROVIDER_NAME}. To try again, run this script again."
    else
      note "Couldn't undo the changes right now. The Pi undoes them by itself within ${GUARD_MINUTES} minutes."
    fi
  fi
  return "${status}"
}

# ---------------------------------------------------------- installation --
install_helper() {
  sudo install -d -m 755 "${CONF_DIR}"
  sudo install -m 755 "${HERE}/lib/pi-privacy-vpn" "${HELPER}"
}

write_vpn_conf() {
  sudo tee "${VPN_CONF}" >/dev/null <<EOF
# Written by pi-privacy. Which VPN this Pi sends exit node traffic through.
PROVIDER=${PROVIDER}
IFACE=${IFACE}
LOCATION=$1
SCRIPT=${HERE}/${PROVIDER}.sh
EOF
}

install_watchdog() {
  sudo tee /etc/systemd/system/pi-privacy-watchdog.service >/dev/null <<EOF
[Unit]
Description=Pi Privacy VPN watchdog
After=network-online.target tailscaled.service

[Service]
Type=oneshot
ExecStart=${HELPER} watchdog
EOF
  sudo tee /etc/systemd/system/pi-privacy-watchdog.timer >/dev/null <<'EOF'
[Unit]
Description=Check the Pi Privacy VPN every 2 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=2min

[Install]
WantedBy=timers.target
EOF
  # Shows a note when you log in if the watchdog had to step in.
  sudo tee "${MOTD}" >/dev/null <<EOF
#!/bin/sh
[ -x ${HELPER} ] || exit 0
msg=\$(${HELPER} notice 2>/dev/null)
[ -n "\$msg" ] && printf '\nPi Privacy: %s\n\n' "\$msg"
exit 0
EOF
  sudo chmod 755 "${MOTD}"
  sudo systemctl daemon-reload
}

# ----------------------------------------------------------------- setup --
vpn_setup() {
  local location where problems ts_ip answer current
  location=$(IFS=_; echo "$*")
  location=${location:-${DEFAULT_LOCATION}}
  [[ ${location} =~ ^[A-Za-z0-9_-]{1,40}$ ]] ||
    die "A location can only use letters, numbers, dashes and underscores (for example ${DEFAULT_LOCATION})."

  vpn_checks_basic
  say "Checking the Pi is ready"
  if ! command -v tailscale >/dev/null || ! tailscale ip -4 >/dev/null 2>&1; then
    die "Tailscale isn't set up yet. Run install.sh first:  bash install.sh"
  fi
  if ! command -v pihole >/dev/null || [[ ! -f ${UNBOUND_CONF} ]]; then
    die "Pi-hole and Unbound aren't set up yet. Run install.sh first:  bash install.sh"
  fi
  current=$(conf_get PROVIDER)
  if [[ -n ${current} && ${current} != "${PROVIDER}" ]]; then
    die "This Pi already uses $(provider_name_of "${current}"), and only one VPN can be used at a time. Remove it first with:  bash ${current}.sh remove"
  fi
  install_helper
  if ! tailscale_online; then
    if [[ ${current} == "${PROVIDER}" ]] && helper connected; then
      note "Tailscale is offline. Switching ${PROVIDER_NAME} off to see if that helps."
      helper down
    fi
    note "Waiting for Tailscale to connect."
    wait_until 60 tailscale_online ||
      die "Tailscale can't connect right now. Check the Pi's internet connection with:  tailscale status"
  fi
  note "Tailscale and Pi-hole are set up."

  say "Installing ${PROVIDER_NAME}"
  sudo apt-get update -q
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends \
    curl ca-certificates gnupg nftables python3 dnsutils iproute2
  provider_install

  provider_prepare "${location}"

  say "Switching on the kill switch and connecting"
  note "If your connection to the Pi drops in the next few minutes, just wait."
  note "The Pi undoes everything by itself if the setup doesn't finish within ${GUARD_MINUTES} minutes."
  sudo systemctl stop pi-privacy-watchdog.timer >/dev/null 2>&1 || true
  # Keep the current settings, so a setup that doesn't finish can put them back.
  if [[ -f ${VPN_CONF} ]]; then
    sudo cp -p "${VPN_CONF}" "${VPN_CONF}.previous"
  else
    sudo rm -f "${VPN_CONF}.previous"
  fi
  write_vpn_conf "${location}"
  install_watchdog
  SETUP_RUNNING=true
  trap on_exit EXIT
  arm_guard || die "Couldn't start the safety timer."
  helper killswitch on || die "Couldn't switch on the kill switch."
  note "Kill switch on. Exit node traffic can now only leave through ${PROVIDER_NAME}."

  if ! helper up; then
    provider_trouble
    die "${PROVIDER_NAME} couldn't connect to ${location}."
  fi
  wait_until 30 helper connected || { provider_trouble; die "${PROVIDER_NAME} didn't finish connecting."; }

  say "Checking everything works through ${PROVIDER_NAME}"
  if ! where=$(wait_until 120 helper location); then
    provider_trouble
    die "${PROVIDER_NAME} is connected, but its own check says the Pi's traffic isn't going through it."
  fi
  note "The Pi's traffic now leaves from ${where}."

  problems=$(helper routes) || die "The routing isn't right. ${problems}"
  note "Exit node traffic goes through ${IFACE}, and Tailscale's own connection stays outside it."

  wait_until 90 tailscale_online || die "Tailscale lost its connection when ${PROVIDER_NAME} was switched on."
  note "Tailscale is still connected."

  # Fresh connections for Unbound, now that its traffic goes through the VPN.
  sudo systemctl restart unbound
  if unbound_works; then
    note "Unbound looks up websites through ${PROVIDER_NAME}."
  else
    note "Unbound stopped working through ${PROVIDER_NAME}. Trying another way."
    setup_unbound || die "Unbound can't look anything up through ${PROVIDER_NAME}."
    describe_unbound_mode "${UNBOUND_MODE}"
  fi

  ts_ip=$(tailscale ip -4 | head -n1)
  answer=$(dig +short +time=5 +tries=2 example.com @"${ts_ip}" 2>/dev/null | grep -E '^[0-9.]+$' | head -n1 || true)
  [[ -n ${answer} ]] || die "Pi-hole stopped answering on ${ts_ip}."
  note "Pi-hole answers on ${ts_ip}."

  say "Finishing up"
  helper autostart on || die "Couldn't make ${PROVIDER_NAME} connect when the Pi starts."
  sudo systemctl enable --now pi-privacy-watchdog.timer >/dev/null 2>&1 ||
    die "Couldn't start the watchdog."
  helper clear-notice
  SETUP_RUNNING=false
  disarm_guard
  sudo rm -f "${VPN_CONF}.previous"
  if systemctl is-active --quiet "${GUARD}.timer"; then
    note "Couldn't cancel the safety timer. Run this to stop it undoing the setup:"
    note "  sudo systemctl stop ${GUARD}.timer"
  fi
  note "${PROVIDER_NAME} connects by itself whenever the Pi starts."
  note "A watchdog checks every 2 minutes that ${PROVIDER_NAME} and Tailscale get along."

  cat <<EOF

All done. Devices that use this Pi as their exit node now go through
${PROVIDER_NAME}, and websites see an address in ${where}.

  your device → Tailscale → this Pi → ${PROVIDER_NAME} → internet

If ${PROVIDER_NAME} drops, the kill switch blocks exit node traffic until it's back,
so nothing goes out through the apartment network. Ad blocking keeps working on
every device with Tailscale on, whether or not it uses the exit node.

Useful commands:
  bash ${PROVIDER}.sh status       check how it's going
  bash ${PROVIDER}.sh <location>   move to another location
  bash ${PROVIDER}.sh remove       switch ${PROVIDER_NAME} off and remove it
EOF
}

# ---------------------------------------------------------------- status --
vpn_status() {
  if [[ ! -x ${HELPER} ]]; then
    printf '\nNo VPN is set up on this Pi yet. To set up %s run:  bash %s.sh\n\n' "${PROVIDER_NAME}" "${PROVIDER}"
    return 0
  fi
  helper status
}

# ---------------------------------------------------------------- remove --
vpn_remove() {
  local current
  current=$(conf_get PROVIDER)
  if [[ -n ${current} && ${current} != "${PROVIDER}" ]]; then
    die "This Pi uses $(provider_name_of "${current}"), not ${PROVIDER_NAME}. To remove it run:  bash ${current}.sh remove"
  fi
  say "Removing ${PROVIDER_NAME}"
  disarm_guard
  if [[ -x ${HELPER} ]]; then
    helper undo
  fi
  provider_remove
  sudo systemctl disable --now pi-privacy-watchdog.timer >/dev/null 2>&1 || true
  sudo rm -f /etc/systemd/system/pi-privacy-watchdog.service /etc/systemd/system/pi-privacy-watchdog.timer \
    "${MOTD}" "${VPN_CONF}" "${VPN_CONF}.previous" "${HELPER}"
  sudo rm -rf /var/lib/pi-privacy /run/pi-privacy
  sudo systemctl daemon-reload

  # Fresh connections for Unbound, now that its traffic no longer goes through the VPN.
  sudo systemctl restart unbound
  if unbound_works; then
    note "Unbound is working without the VPN."
  else
    note "Unbound isn't answering yet. If websites don't load in a minute, run:  bash install.sh"
  fi
  cat <<EOF

${PROVIDER_NAME} is removed. Devices that use this Pi as their exit node now go
straight out through the apartment's internet again, like before.
Pi-hole, Unbound and the exit node are unchanged.
EOF
}
