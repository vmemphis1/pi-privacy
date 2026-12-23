#!/usr/bin/env bash
# Optional real kernel test. All network operations run inside unshare.
set -euo pipefail
unshare --user --net --keep-caps bash -seu -- "$1" "$2" "$(readlink /proc/self/ns/net)" <<'EOF'
[[ $(readlink /proc/self/ns/net) != "$3" ]]
rules=$1
vpn=$2
# In an unmapped user namespace the test process is normally uid 65534.
[[ $(id -u) == 65534 ]]
ip link set lo up
for dev in wan "$vpn"; do
  ip link add "$dev" type veth peer name "p-$dev"
  ip link set "$dev" up
  ip link set "p-$dev" up
done
ip address add 192.0.2.1/24 dev wan
ip address add 198.51.100.1/24 dev "$vpn"
ip -6 address add 2001:db8::1/64 dev "$vpn" nodad
ip -6 address add 2001:db8:1::1/64 dev wan nodad

# Load with the tunnel present, then simulate Debian's flush on reload.
nft -c -f "$rules"
nft -f "$rules"
echo 'flush ruleset' > "$ROOT/etc/nftables.conf"
nft -f "$ROOT/etc/pi-privacy/nftables.nft"
# A failed batch after the flush must leave both chains live.
printf 'flush ruleset\nadd rule inet missing no_such_chain drop\n' > "$ROOT/etc/nftables.conf"
if nft -f "$ROOT/etc/pi-privacy/nftables.nft" 2>/dev/null; then exit 1; fi
nft list chain inet pi_privacy forward
python3 -I - <<'PY'
import errno, socket

def probe(host, port, blocked, tcp=False):
    family = socket.AF_INET6 if ":" in host else socket.AF_INET
    with socket.socket(family, socket.SOCK_STREAM if tcp else socket.SOCK_DGRAM) as sock:
        sock.setblocking(False)
        try:
            if tcp:
                sock.connect((host, port))
            else:
                sock.sendto(b"test", (host, port))
        except OSError as exc:
            assert blocked and (exc.errno == errno.EPERM or (tcp and exc.errno == errno.EINPROGRESS)), (host, port, exc)
        else:
            assert not blocked, (host, port)

probe("127.0.0.1", 5335, False)
probe("192.0.2.2", 41641, False)
probe("198.51.100.2", 53, False)
probe("2001:db8::2", 53, True)
probe("2001:db8:1::2", 53, True)
probe("192.0.2.2", 53, True)
probe("192.0.2.2", 853, True, tcp=True)
PY
nft list chain inet pi_privacy output | grep 'counter packets 4 '
ip link del "$vpn"
nft -f "$rules"
if echo test >/dev/udp/192.0.2.2/53 2>/dev/null; then exit 1; fi
nft list chain inet pi_privacy output | grep 'counter packets 1 '
EOF
