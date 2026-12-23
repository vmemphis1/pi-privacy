#!/usr/bin/env bash
# Exercise the installed helper through both normal user entry points.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
trap 'echo "Failed at line $LINENO"; tail -15 "$ROOT/log"; cat "$ROOT/out"' ERR

# An allowlist prevents accidental fallback to real privileged commands.
mkdir "$tmp/bin"
for cmd in bash env cat cp date rm mv install mkdir touch chmod sed awk grep head cut tee \
           dirname uname python3 seq flock tail; do
  ln -s "$(command -v "$cmd")" "$tmp/bin/$cmd"
done
for cmd in sudo id nft systemctl systemd-run tailscale ip wg nordvpn curl dig apt-get pihole modprobe sysctl; do
  ln -s "$PWD/tests/mock" "$tmp/bin/$cmd"
done
ln -s /usr/bin/test "$tmp/bin/test"
original_path=$PATH
export PATH=$tmp/bin

for provider in mullvad nordvpn; do
  export ROOT=$tmp/$provider
  export TUNNEL=mullvad
  if [[ $provider == nordvpn ]]; then TUNNEL=nordlynx; fi
  mkdir -p "$ROOT"/{etc/{unbound/unbound.conf.d,sysctl.d,systemd/system,wireguard,pi-privacy,update-motd.d},usr/local/sbin,lib}
  for file in "$provider.sh" lib/*; do
    # shellcheck disable=SC2016  # Match the literal EUID checks in the staged copy.
    sed -e "s|/etc/|$ROOT/etc/|g; s|/usr/local/|$ROOT/usr/local/|g; s|/var/lib/|$ROOT/var/lib/|g; s|/run/pi-privacy|$ROOT/run/pi-privacy|g" \
        -e 's/\${EUID} -eq 0/0 -eq 0/; s/\${EUID} -ne 0/1 -ne 0/' "$file" > "$ROOT/$file"
  done
  script=$ROOT/$provider.sh
  helper=$ROOT/usr/local/sbin/pi-privacy-vpn
  conf=$ROOT/etc/pi-privacy
  unit=$ROOT/etc/systemd/system
  rules=$conf/killswitch.nft
  touch "$ROOT/etc/unbound/unbound.conf.d/pi-hole.conf"
  if [[ $provider == mullvad ]]; then
    # Reuse a fake registered device. No account or network needed.
    echo NAME=Test > "$conf/mullvad-device"
    printf 'PrivateKey = %043d=\nAddress = 10.0.0.1/32\n' 0 > "$ROOT/etc/wireguard/mullvad.conf"
    printf '{"wireguard":{"relays":[
      {"hostname":"jp-one","public_key":"%043d=","ipv4_addr_in":"192.0.2.1"},
      {"hostname":"jp-two","public_key":"%043d=","ipv4_addr_in":"192.0.2.2"},
      {"hostname":"au-one","public_key":"%043d=","ipv4_addr_in":"192.0.2.3"}]}}' 1 2 3 > "$ROOT/relays"
  fi

  # Even a first connection failure after activation must not uninstall.
  touch "$ROOT/fail-up"
  if bash "$script" au > "$ROOT/out" 2>&1; then exit 1; fi
  grep -q 'kill switch stays on' "$ROOT/out"
  [[ -e $ROOT/active && -e $ROOT/enabled && ! -e $ROOT/connected ]]
  rm "$ROOT/fail-up"
  bash "$script" start > "$ROOT/out"
  [[ -e $ROOT/connected && -e $ROOT/watchdog ]]
  sed -i 's/counter drop/counter packets 3 bytes 123 drop/' "$ROOT/active"
  bash "$script" status | grep 'Kill switch:  on (has blocked 6 packets'

  # Reconfiguration reaches provider changes, then fails the routing test.
  if ROUTE=eth0 bash "$script" jp > "$ROOT/out" 2>&1; then exit 1; fi
  grep -q 'routing isn' "$ROOT/out"
  [[ -e $ROOT/active && ! -e $ROOT/connected && ! -e $ROOT/watchdog ]]
  grep -q 'LOCATION=jp' "$conf/vpn.conf"
  bash "$script" status | grep 'blocked by the kill switch'
  bash "$script" start > "$ROOT/out"
  if [[ $provider == mullvad ]]; then
    wg=$ROOT/etc/wireguard/mullvad.conf
    before=$(grep '^Endpoint' "$wg")
    "$helper" switch-server
    [[ $(grep '^Endpoint' "$wg") != "$before" ]]
    touch "$ROOT/fail-up"
    if "$helper" switch-server; then exit 1; fi
    [[ -e $ROOT/active ]]
    rm "$ROOT/fail-up"
    "$helper" up
  else
    grep -q '^nordvpn connect jp$' "$ROOT/log"
  fi

  # Rejected rules update must not bring an existing tunnel down.
  touch "$ROOT/fail-nft"
  if bash "$script" au > "$ROOT/out" 2>&1; then exit 1; fi
  [[ -e $ROOT/connected && -e $ROOT/active ]]
  rm "$ROOT/fail-nft"

  # Run the exact timer command. Late timer and late completion both lose.
  mapfile -t timer < "$ROOT/timer"
  "${timer[@]}"
  [[ -e $ROOT/connected ]]
  "$helper" begin
  "${timer[@]}"
  if "$helper" finish || "$helper" up setup; then exit 1; fi
  [[ -e $ROOT/active && ! -e $ROOT/connected && ! -e $ROOT/watchdog ]]
  bash "$script" start > "$ROOT/out"
  # A missing DNS chain must be repaired before disconnecting.
  sed -i '/chain output/,$d' "$ROOT/active"
  if "$helper" killswitch; then exit 1; fi
  touch "$ROOT/offline" "$ROOT/fail-nft"
  if "$helper" watchdog; then exit 1; fi
  [[ -e $ROOT/connected ]]
  rm "$ROOT/fail-nft"
  echo 4 > "$ROOT/run/pi-privacy/offline-count"
  "$helper" watchdog
  [[ ! -e $ROOT/connected && -e $ROOT/active && -e $ROOT/enabled ]]
  "$helper" killswitch

  # Cold boot and service reload. A failed start must block consumers.
  guard=$unit/pi-privacy-killswitch.service
  grep -q '^After=.*nftables.service' "$guard"
  grep -q '^Before=network-pre.target' "$guard"
  if grep -q '^ExecStop' "$guard"; then exit 1; fi
  for service in tailscaled pihole-FTL unbound; do
    file=$unit/$service.service.d/pi-privacy.conf
    grep -qx 'Requires=pi-privacy-killswitch.service' "$file"
    grep -qx 'After=pi-privacy-killswitch.service' "$file"
  done
  rm "$ROOT/active"
  for action in ExecStart ExecReload; do
    file=$(sed -n "s|^$action=/usr/sbin/nft -f ||p" "$guard")
    nft -f "$file"
    "$helper" killswitch
    grep -Fq 'iifname "tailscale0" oifname "tailscale0" return' "$ROOT/active"
    grep -Fq "iifname \"tailscale0\" meta nfproto ipv4 oifname \"$TUNNEL\" return" "$ROOT/active"
    grep -Fq 'iifname "tailscale0" counter drop' "$ROOT/active"
    grep -Fq 'meta skuid { 65534, 123 } meta l4proto { tcp, udp } th dport { 53, 853 } counter drop' "$ROOT/active"
  done
  grep -qx 'ExecStop=' "$unit/nftables.service.d/pi-privacy.conf"
  grep -q '^ExecReload=.*/nftables.nft' "$unit/nftables.service.d/pi-privacy.conf"
  if [[ ${1:-} == --netns ]]; then
    PATH=$original_path bash tests/netns.sh "$rules" "$TUNNEL"
  fi

  # Only the explicit remove command can delete the table.
  [[ ! -e $ROOT/leak ]]
  touch "$ROOT/removing"
  bash "$script" remove </dev/null > "$ROOT/out"
  [[ ! -e $ROOT/active && ! -e $ROOT/enabled && ! -e $rules && ! -e $guard ]]
  [[ ! -e $unit/tailscaled.service.d/pi-privacy.conf && ! -e $unit/nftables.service.d/pi-privacy.conf ]]
  echo "$provider passed"
done
