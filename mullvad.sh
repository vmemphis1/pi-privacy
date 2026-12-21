#!/usr/bin/env bash
# Sends the internet traffic of devices that use this Pi as their Tailscale
# exit node through Mullvad, so neither the apartment network nor your
# internet provider can see it:
#
#   your device → Tailscale → this Pi → Mullvad → internet
#
#   bash mullvad.sh              set up Mullvad with a server in Australia
#   bash mullvad.sh jp           use another country, city or server
#   bash mullvad.sh status       check how it's going
#   bash mullvad.sh remove       switch Mullvad off and remove it
#
# Run install.sh first. Run this as your normal user, without sudo.
# It uses WireGuard directly instead of the Mullvad app, because the app's
# firewall would block Tailscale.

set -euo pipefail

PROVIDER=mullvad
PROVIDER_NAME=Mullvad
IFACE=mullvad
DEFAULT_LOCATION=au

API=https://api.mullvad.net
WG_CONF=/etc/wireguard/mullvad.conf
RELAYS=/etc/pi-privacy/mullvad-relays.json
DEVICE=/etc/pi-privacy/mullvad-device
SYSCTL=/etc/sysctl.d/99-pi-privacy-mullvad.conf
MARK=0xca6c
TABLE=51820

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

provider_install() {
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends wireguard-tools
  sudo modprobe wireguard 2>/dev/null ||
    die "This Pi's system doesn't include WireGuard. Update it with  sudo apt full-upgrade  then restart the Pi and try again."
  # Loose reverse path checking, so replies from Mullvad and Tailscale aren't
  # thrown away while the Pi's own traffic goes through the tunnel.
  sudo tee "${SYSCTL}" >/dev/null <<'EOF'
# Written by pi-privacy (mullvad.sh).
net.ipv4.conf.all.rp_filter = 2
EOF
  sudo sysctl -q -p "${SYSCTL}"
  note "WireGuard is installed."
}

# ------------------------------------------------------- Mullvad account --
read_account_number() {
  local number _
  [[ -t 0 ]] || die "Run this in a terminal so you can enter your Mullvad account number."
  for _ in 1 2 3; do
    read -rsp "    Mullvad account number: " number
    echo >&2
    number=${number//[[:space:]]/}
    if [[ ${number} =~ ^[0-9]{16}$ ]]; then
      printf '%s' "${number}"
      return 0
    fi
    note "That isn't a 16-digit number. Try again." >&2
  done
  return 1
}

# Calls Mullvad's API. Prints the reply, then a last line with the HTTP status.
# The account number or token comes in on stdin, so it never shows up in the
# list of running programs.
#   mullvad_api token                    (stdin: account number)
#   mullvad_api add-device PUBKEY        (stdin: token)
#   mullvad_api remove-device ID         (stdin: token)
mullvad_api() {
  local secret
  IFS= read -r secret || true
  case $1 in
    token)
      printf '{"account_number":"%s"}' "${secret}" |
        curl -sS --max-time 30 -w '\n%{http_code}' -X POST "${API}/auth/v1/token" \
          -H 'Content-Type: application/json' --data-binary @-
      ;;
    add-device)
      printf 'Authorization: Bearer %s\n' "${secret}" |
        curl -sS --max-time 30 -w '\n%{http_code}' -X POST "${API}/accounts/v1/devices" \
          -H @- -H 'Content-Type: application/json' \
          --data-binary "{\"pubkey\":\"$2\",\"hijack_dns\":false}"
      ;;
    remove-device)
      printf 'Authorization: Bearer %s\n' "${secret}" |
        curl -sS --max-time 30 -w '\n%{http_code}' -X DELETE "${API}/accounts/v1/devices/$2" -H @-
      ;;
  esac
}

# Reads a reply from mullvad_api. Prints FIELD from the JSON if the request
# worked, or a plain English reason if it didn't.
api_result() {
  python3 -I -c '
import json, re, sys
text = sys.stdin.read().rstrip("\n")
body, _, status = text.rpartition("\n")
field = sys.argv[1]
try:
    status = int(status)
except ValueError:
    status = 0
if status == 0:
    print("Mullvad did not answer. Check the Pi'"'"'s internet connection.")
    sys.exit(1)
try:
    data = json.loads(body) if body.strip() else {}
except ValueError:
    data = {}
if 200 <= status < 300:
    if not field:
        sys.exit(0)
    value = data.get(field) if isinstance(data, dict) else None
    if isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9._~+/=-]{1,4096}", value):
        print(value)
        sys.exit(0)
    print("Mullvad sent a reply this script does not understand.")
    sys.exit(1)
code = ""
if isinstance(data, dict):
    code = str(data.get("code") or data.get("type") or "")
code = code.rsplit("/", 1)[-1].upper()
reasons = {
    "INVALID_ACCOUNT": "Mullvad does not recognise that account number.",
    "MAX_DEVICES_REACHED": "Your Mullvad account already has 5 devices. Remove one at mullvad.net (Account, then Devices) and run this again.",
    "INVALID_ACCESS_TOKEN": "Mullvad did not accept the sign in. Run this again.",
    "DEVICE_NOT_FOUND": "That device is no longer on your Mullvad account.",
    "PUBKEY_IN_USE": "This key is already in use on another Mullvad account.",
}
if status == 429:
    print("Mullvad says there were too many tries. Wait a few minutes and run this again.")
elif code in reasons:
    print(reasons[code])
else:
    safe = re.sub(r"[^A-Za-z0-9_ .-]", "", code)[:60]
    print("Mullvad refused the request (error %d%s)." % (status, " " + safe if safe else ""))
sys.exit(1)
' "${1:-}"
}

# Adds this Pi to the Mullvad account as a new device. Sets PRIVATE_KEY and
# ADDRESS, and saves the device's ID and name.
register_device() {
  local number token reply pub info
  cat <<'EOF'
    Mullvad needs your account number to add this Pi as one of your devices.
    It's the 16-digit number you sign in to mullvad.net with. It stays hidden
    while you type or paste it, and it isn't saved on the Pi.

EOF
  number=$(read_account_number) || die "No account number entered."
  reply=$(printf '%s\n' "${number}" | mullvad_api token) || true
  token=$(api_result access_token <<<"${reply}") || die "${token}"
  number=
  PRIVATE_KEY=$(wg genkey)
  pub=$(wg pubkey <<<"${PRIVATE_KEY}")
  reply=$(printf '%s\n' "${token}" | mullvad_api add-device "${pub}") || true
  token=
  info=$(api_result "" <<<"${reply}") || die "${info}"
  info=$(python3 -I -c '
import ipaddress, json, re, sys
text = sys.stdin.read().rstrip("\n")
body, _, status = text.rpartition("\n")
if not status.isdigit() or not 200 <= int(status) < 300:
    sys.exit(1)
d = json.loads(body)
ipaddress.IPv4Interface(d["ipv4_address"])
dev_id = str(d["id"])
name = re.sub(r"[^A-Za-z0-9 -]", "", str(d.get("name") or ""))[:40] or "unnamed"
if not re.fullmatch(r"[A-Za-z0-9-]{1,64}", dev_id):
    sys.exit(1)
print(d["ipv4_address"])
print(dev_id)
print(name.title())
' <<<"${reply}") || die "Mullvad added this Pi, but sent a reply this script does not understand."
  ADDRESS=$(sed -n 1p <<<"${info}")
  [[ ${ADDRESS} == */* ]] || ADDRESS=${ADDRESS}/32
  sudo tee "${DEVICE}" >/dev/null <<EOF
# Written by pi-privacy (mullvad.sh). This Pi's entry in your Mullvad account.
ID=$(sed -n 2p <<<"${info}")
NAME=$(sed -n 3p <<<"${info}")
EOF
  NEW_DEVICE=true
  note "Added this Pi to your Mullvad account as \"$(sed -n 3p <<<"${info}")\"."
}

# ------------------------------------------------------- Mullvad servers --
# Reads Mullvad's server list on stdin and prints the servers that match
# LOCATION, or fails if none do.
match_servers() {
  python3 -I -c '
import ipaddress, json, re, sys

def norm(text):
    return re.sub(r"[\s_]+", " ", str(text)).strip().lower()

def clean(text):
    return re.sub(r"[^\w .,()-]", "", str(text))[:40]

want = norm(sys.argv[1])
data = json.load(sys.stdin)
relays = []
if "wireguard" in data:                      # the list Mullvad'"'"'s apps use
    places = data.get("locations") or {}
    for r in data["wireguard"].get("relays") or []:
        place = places.get(r.get("location")) or {}
        relays.append((r, place.get("city", ""), place.get("country", "")))
else:                                        # the older public list
    for country in data.get("countries") or []:
        for city in country.get("cities") or []:
            for r in city.get("relays") or []:
                relays.append((r, city.get("name", ""), country.get("name", "")))

found = []
for r, city, country in relays:
    host = str(r.get("hostname", ""))
    key = str(r.get("public_key", ""))
    addr = str(r.get("ipv4_addr_in", ""))
    if r.get("active") is False:
        continue
    if not re.fullmatch(r"[a-z0-9-]{1,40}", host) or not re.fullmatch(r"[A-Za-z0-9+/]{43}=", key):
        continue
    try:
        ipaddress.IPv4Address(addr)
    except ValueError:
        continue
    by_country = want in (host.split("-")[0], norm(country))
    if by_country and r.get("include_in_country") is False:
        continue
    if host == want or host.startswith(want + "-") or want == norm(city) or by_country:
        weight = r.get("weight") if isinstance(r.get("weight"), int) else 1
        found.append({"hostname": host, "public_key": key, "ipv4": addr,
                      "city": clean(city), "country": clean(country), "weight": weight})
if not found:
    sys.exit(1)
json.dump(found, sys.stdout, indent=1)
' "$1"
}

write_wg_conf() {
  local host=$1 key=$2 addr=$3
  sudo install -d -m 700 /etc/wireguard
  sudo install -m 600 /dev/null "${WG_CONF}.new"
  sudo tee "${WG_CONF}.new" >/dev/null <<EOF
# Written by pi-privacy (mullvad.sh). Sends this Pi's traffic, and the traffic
# of devices that use it as their Tailscale exit node, through Mullvad.
# Tailscale's own connection and the local network stay outside the tunnel.
# Server: ${host}
[Interface]
PrivateKey = ${PRIVATE_KEY}
Address = ${ADDRESS}
Table = off
FwMark = ${MARK}
PostUp = ip -4 route replace default dev %i table ${TABLE}
PostUp = ip -4 rule del pref 32765 2>/dev/null || true
PostUp = ip -4 rule add pref 32765 not fwmark ${MARK} table ${TABLE}
PostUp = ip -4 rule del pref 32764 2>/dev/null || true
PostUp = ip -4 rule add pref 32764 table main suppress_prefixlength 0
PreDown = ip -4 rule del pref 32764 2>/dev/null || true
PreDown = ip -4 rule del pref 32765 2>/dev/null || true
PreDown = ip -4 route flush table ${TABLE} 2>/dev/null || true

[Peer]
PublicKey = ${key}
Endpoint = ${addr}:51820
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF
  sudo mv "${WG_CONF}.new" "${WG_CONF}"
}

provider_prepare() {
  local location=$1 list servers count host key addr
  PRIVATE_KEY='' ADDRESS='' NEW_DEVICE=false
  say "Signing in to Mullvad"
  if sudo test -f "${WG_CONF}" && [[ -f ${DEVICE} ]]; then
    PRIVATE_KEY=$(sudo sed -n 's/^PrivateKey = //p' "${WG_CONF}" | head -n1)
    ADDRESS=$(sudo sed -n 's/^Address = //p' "${WG_CONF}" | head -n1)
  fi
  if [[ ${PRIVATE_KEY} =~ ^[A-Za-z0-9+/]{43}=$ && ${ADDRESS} =~ ^[0-9.]+/32$ ]]; then
    note "This Pi is already on your Mullvad account as \"$(sed -n 's/^NAME=//p' "${DEVICE}")\"."
  else
    register_device
  fi

  say "Choosing a Mullvad server"
  list=$(curl -fsS --max-time 30 "${API}/app/v1/relays" 2>/dev/null) ||
    list=$(curl -fsS --max-time 30 "${API}/public/relays/wireguard/v1/") ||
    die "Couldn't download Mullvad's list of servers. Check the Pi's internet connection."
  servers=$(match_servers "${location}" <<<"${list}") ||
    die "No Mullvad servers match \"${location}\". Try a country code (au, jp), a city (au-syd, Sydney) or a server name (au-syd-wg-001)."
  printf '%s\n' "${servers}" | sudo tee "${RELAYS}" >/dev/null
  count=$(python3 -I -c 'import json, sys; print(len(json.load(sys.stdin)))' <<<"${servers}")
  read -r host key addr < <(python3 -I -c '
import json, random, sys
relays = json.load(sys.stdin)
r = random.choices(relays, weights=[max(1, int(r.get("weight") or 1)) for r in relays])[0]
print(r["hostname"], r["public_key"], r["ipv4"])' <<<"${servers}")
  write_wg_conf "${host}" "${key}" "${addr}"
  PRIVATE_KEY=
  if ((count > 1)); then
    note "Using ${host}, one of ${count} matching servers. If it stops answering,"
    note "the watchdog moves to another one by itself."
  else
    note "Using ${host}, the only matching server."
  fi
  if [[ ${NEW_DEVICE} == true ]]; then
    note "Mullvad can take up to a minute to accept a new device, so the first connection may be slow."
  fi
}

provider_trouble() {
  note "If Mullvad doesn't connect, check that your account still has time left at"
  note "mullvad.net, and that this Pi is still listed under Devices there."
  note "If it isn't, run  bash mullvad.sh remove  and then set it up again."
}

provider_locations_help() {
  cat <<'EOF'

A location can be a country code (au, jp, gb), a city (au-syd, Sydney), a
country name (Japan, United_Kingdom) or a single server (au-syd-wg-001). Use
underscores instead of spaces. Mullvad's full list is at mullvad.net/servers.
EOF
}

provider_remove() {
  local id="" name="" number token reply message
  if [[ -r ${DEVICE} ]]; then
    id=$(sed -n 's/^ID=//p' "${DEVICE}")
    name=$(sed -n 's/^NAME=//p' "${DEVICE}")
  fi
  sudo systemctl disable --now wg-quick@mullvad >/dev/null 2>&1 || true
  sudo rm -f "${WG_CONF}" "${WG_CONF}.new" "${RELAYS}" "${SYSCTL}"
  note "Mullvad is switched off and its settings are removed from the Pi."
  [[ -n ${id} ]] || return 0

  if [[ -t 0 ]]; then
    cat <<EOF

    This Pi still takes up one of the 5 device slots on your Mullvad account,
    as "${name}". To free it, enter your account number. It stays hidden.
    Or just press Enter to skip, and remove "${name}" at mullvad.net yourself.

EOF
    read -rsp "    Mullvad account number (or Enter to skip): " number
    echo
    number=${number//[[:space:]]/}
    if [[ ${number} =~ ^[0-9]{16}$ ]]; then
      reply=$(printf '%s\n' "${number}" | mullvad_api token) || true
      number=
      if token=$(api_result access_token <<<"${reply}"); then
        reply=$(printf '%s\n' "${token}" | mullvad_api remove-device "${id}") || true
        token=
        if message=$(api_result "" <<<"${reply}"); then
          note "Removed \"${name}\" from your Mullvad account."
          sudo rm -f "${DEVICE}"
          return 0
        fi
        note "${message}"
      else
        note "${token}"
      fi
    elif [[ -n ${number} ]]; then
      note "That isn't a 16-digit number."
    fi
  fi
  note "To free the device slot, sign in at mullvad.net, open Devices and remove \"${name}\"."
  sudo rm -f "${DEVICE}"
}

vpn_main "$@"
