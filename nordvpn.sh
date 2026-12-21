#!/usr/bin/env bash
# Sends the internet traffic of devices that use this Pi as their Tailscale
# exit node through NordVPN, so neither the apartment network nor your
# internet provider can see it:
#
#   your device → Tailscale → this Pi → NordVPN → internet
#
#   bash nordvpn.sh              set up NordVPN with a server in Australia
#   bash nordvpn.sh Japan        use another country, city or server
#   bash nordvpn.sh status       check how it's going
#   bash nordvpn.sh remove       switch NordVPN off and remove it
#
# Run install.sh first. Run this as your normal user, without sudo.

set -euo pipefail

PROVIDER=nordvpn
PROVIDER_NAME=NordVPN
IFACE=nordlynx
DEFAULT_LOCATION=Australia

say() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
note() { printf '    %s\n' "$*"; }
die() { printf '\n\033[31mStopped: %s\033[0m\n' "$*" >&2; exit 1; }

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
[[ -f ${HERE}/lib/vpn.sh && -f ${HERE}/lib/unbound.sh ]] ||
  die "Run this from inside the pi-privacy folder (git clone the whole repository)."
# shellcheck source=lib/unbound.sh
source "${HERE}/lib/unbound.sh"
# shellcheck source=lib/vpn.sh
source "${HERE}/lib/vpn.sh"

# Changes one NordVPN setting. NordVPN reports an error when a setting already
# has the value asked for, so that counts as success too.
nord_set() {
  local out
  if out=$(sudo nordvpn set "$@" 2>&1); then
    return 0
  fi
  [[ ${out,,} == *already* ]] && return 0
  printf '%s\n' "${out}" | sed 's/^/    /' >&2
  return 1
}

nordvpn_ready() { sudo nordvpn status >/dev/null 2>&1; }

provider_install() {
  if ! command -v nordvpn >/dev/null; then
    note "Adding NordVPN's software source."
    sudo install -d -m 755 /etc/apt/keyrings
    curl -fsSL https://repo.nordvpn.com/gpg/nordvpn_public.asc |
      sudo gpg --dearmor --yes -o /etc/apt/keyrings/nordvpn.gpg ||
      die "Couldn't download NordVPN's signing key."
    echo "deb [signed-by=/etc/apt/keyrings/nordvpn.gpg] https://repo.nordvpn.com/deb/nordvpn/debian stable main" |
      sudo tee /etc/apt/sources.list.d/nordvpn.list >/dev/null
    sudo apt-get update -q
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q nordvpn ||
      die "Couldn't install the NordVPN app."
  fi
  sudo systemctl enable --now nordvpnd.socket nordvpnd.service >/dev/null 2>&1 || true
  wait_until 30 nordvpn_ready || die "NordVPN's background service didn't start. See: sudo journalctl -u nordvpnd"
  note "The NordVPN app is installed."
}

provider_prepare() {
  local settings
  say "Signing in to NordVPN"
  # Answer NordVPN's question about sending app usage data (no), so signing in
  # doesn't stop to ask.
  nord_set analytics off >/dev/null 2>&1 || true
  if sudo nordvpn account >/dev/null 2>&1; then
    note "Already signed in."
  else
    [[ -t 0 ]] || die "Run this in a terminal so you can paste your NordVPN token."
    cat <<'EOF'
    The Pi signs in to NordVPN with an access token:
      1. On any device, go to my.nordaccount.com and sign in.
      2. Choose NordVPN, then "Set up NordVPN manually".
      3. Choose "Generate new token" (a token that doesn't expire is easiest),
         then copy it.
    Paste it below and press Enter. It stays hidden while you paste.

EOF
    sudo nordvpn login --token || die "NordVPN didn't accept that token. Run this again to try another."
    sudo nordvpn account >/dev/null 2>&1 || die "NordVPN still isn't signed in."
    note "Signed in."
  fi

  say "Choosing NordVPN's settings"
  # Connect only after the setup below has been checked.
  nord_set autoconnect off >/dev/null || true
  # NordVPN's own firewall and kill switch block Tailscale, so this Pi's own
  # kill switch does that job instead. NordVPN only allows the firewall off
  # once its kill switch is off.
  nord_set killswitch off || die "Couldn't switch off NordVPN's own kill switch."
  nord_set firewall off || die "Couldn't switch off NordVPN's own firewall."
  nord_set protocol nordlynx >/dev/null 2>&1 || nord_set technology nordlynx ||
    die "Couldn't switch NordVPN to its NordLynx protocol."
  # Keeps the apartment network reachable from the Pi, so SSH still works.
  nord_set lan-discovery on || die "Couldn't switch on NordVPN's LAN discovery."
  nord_set routing on >/dev/null 2>&1 || true

  settings=$(sudo nordvpn settings 2>/dev/null || true)
  grep -qiE '^(protocol|technology): *nordlynx' <<<"${settings}" ||
    die "NordVPN isn't using NordLynx. Check with:  nordvpn settings"
  grep -qiE '^firewall: *disabled' <<<"${settings}" ||
    die "NordVPN's firewall is still on. Check with:  nordvpn settings"
  grep -qiE '^lan discovery: *enabled' <<<"${settings}" ||
    die "NordVPN's LAN discovery is still off. Check with:  nordvpn settings"
  if grep -qiE '^routing: *disabled' <<<"${settings}"; then
    die "NordVPN's routing setting is off. Switch it on with:  sudo nordvpn set routing on"
  fi
  note "NordVPN uses NordLynx, with its own firewall and kill switch off. This Pi's"
  note "kill switch does that job instead, in a way that leaves Tailscale working."
}

provider_trouble() {
  note "NordVPN's own status says:"
  sudo nordvpn status 2>/dev/null | sed 's/^/      /' || true
  note "If the location might be the problem, see the choices with:  nordvpn countries"
  note "Check that your NordVPN subscription is active at my.nordaccount.com."
}

provider_locations_help() {
  cat <<'EOF'

A location can be a country (Japan, United_Kingdom), a city (Sydney, Tokyo) or
a server (au123). Use underscores instead of spaces. To list them:
  nordvpn countries
  nordvpn cities Australia
EOF
}

provider_remove() {
  if command -v nordvpn >/dev/null; then
    sudo nordvpn set autoconnect off >/dev/null 2>&1 || true
    sudo nordvpn disconnect >/dev/null 2>&1 || true
    # Sign out, and cancel the access token so it can't be used again.
    sudo nordvpn logout --revoke-token >/dev/null 2>&1 || sudo nordvpn logout >/dev/null 2>&1 || true
    sudo DEBIAN_FRONTEND=noninteractive apt-get purge -y -q nordvpn >/dev/null ||
      note "Couldn't uninstall the NordVPN app. Try:  sudo apt-get purge nordvpn"
  fi
  sudo rm -f /etc/apt/sources.list.d/nordvpn.list /etc/apt/keyrings/nordvpn.gpg
  note "NordVPN is signed out and uninstalled."
}

vpn_main "$@"
