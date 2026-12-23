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
# A timer that stops the VPN if it doesn't finish, for example because the
# connection to the Pi dropped halfway. Finishing the setup cancels it.
arm_guard() {
  disarm_guard
  sudo systemd-run --quiet --unit="${GUARD}" --on-active="${GUARD_MINUTES}min" \
    --timer-property=AccuracySec=1s "${HELPER}" rollback timer
}

disarm_guard() {
  sudo systemctl stop "${GUARD}.timer" >/dev/null 2>&1 || true
  sudo systemctl reset-failed "${GUARD}.timer" "${GUARD}.service" >/dev/null 2>&1 || true
}

# Ctrl+C, a failed check and a dropped SSH connection use the same safe path.
on_exit() {
  local status=$?
  if [[ ${SETUP_RUNNING} == true ]]; then
    SETUP_RUNNING=false
    printf '\n'
    if sudo -n "${HELPER}" rollback; then
      disarm_guard
      note "The kill switch stays on. Exit traffic and upstream DNS are blocked"
      note "without ${PROVIDER_NAME}. Retry with: bash ${PROVIDER}.sh start"
    else
      note "Couldn't verify protection. Stop using this exit node and check the Pi locally."
    fi
  fi
  return "${status}"
}

# ---------------------------------------------------------- installation --
install_helper() {
  sudo install -d -m 755 "${CONF_DIR}"
  sudo install -m 755 "${HERE}/lib/pi-privacy-vpn" "${HELPER}.new"
  sudo mv -f "${HELPER}.new" "${HELPER}"
}

write_vpn_conf() {
  sudo tee "${VPN_CONF}.new" >/dev/null <<EOF
# Written by pi-privacy. Which VPN this Pi sends exit node traffic through.
PROVIDER=${PROVIDER}
IFACE=${IFACE}
LOCATION=$1
SCRIPT=${HERE}/${PROVIDER}.sh
EOF
  sudo mv -f "${VPN_CONF}.new" "${VPN_CONF}"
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
  # Upgrade existing protection before even the offline recovery path can
  # disconnect a tunnel. Keep the old tunnel running if the refresh fails.
  if [[ -n ${current} ]]; then
    helper killswitch on || die "Couldn't refresh the kill switch. Check the Pi locally."
  fi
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

  # First sign-in can take a while. On an existing installation, prepare
  # changes the live provider settings and must be inside the safety timer.
  if [[ -z ${current} ]]; then provider_prepare "${location}"; fi

  say "Switching on the kill switch and connecting"
  note "If setup doesn't finish within ${GUARD_MINUTES} minutes the Pi stops the VPN."
  note "The kill switch stays on, including for upstream DNS."
  sudo systemctl stop pi-privacy-watchdog.timer pi-privacy-watchdog.service >/dev/null 2>&1 || true
  install_watchdog
  write_vpn_conf "${location}"
  if [[ -z ${current} ]]; then
    helper killswitch on || die "Couldn't install the kill switch. Don't use this exit node until setup succeeds."
  fi
  helper begin
  SETUP_RUNNING=true
  trap on_exit EXIT
  arm_guard || die "Couldn't start the safety timer."
  if [[ -n ${current} ]]; then provider_prepare "${location}"; fi

  if ! helper up setup; then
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
  helper finish || die "Setup timed out or couldn't enable VPN protection and the watchdog."
  SETUP_RUNNING=false
  disarm_guard
  note "${PROVIDER_NAME} connects by itself whenever the Pi starts."
  note "A watchdog checks every 2 minutes that ${PROVIDER_NAME} and Tailscale get along."

  cat <<EOF

All done. Devices that use this Pi as their exit node now go through
${PROVIDER_NAME}, and websites see an address in ${where}.

  your device → Tailscale → this Pi → ${PROVIDER_NAME} → internet

If ${PROVIDER_NAME} drops, the kill switch blocks exit node traffic until it's back,
including upstream DNS for all devices using Pi-hole. Local and cached DNS
answers may still work while the VPN is down.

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
  install_helper
  helper uninstall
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
