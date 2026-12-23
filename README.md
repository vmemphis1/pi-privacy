# Pi Privacy

Ad blocking, private DNS lookups and a home exit node for a Raspberry Pi, all reached through Tailscale. Nothing needs port forwarding and nothing is opened to the local network, so it works on shared networks such as apartment wifi.

It sets up three things:

- **Pi-hole** blocks ads and trackers for every device that has Tailscale switched on. It only answers devices on your tailnet.
- **Unbound** looks up websites for Pi-hole. It asks the internet's root DNS servers directly, so no single company sees every site you visit. If the network blocks that, it uses Quad9 over encrypted DNS instead. If encrypted DNS is blocked too, it uses Quad9 unencrypted, and ad blocking still works.
- **A Tailscale exit node**, so your phone or laptop can send all its internet traffic through the Pi when you're on public wifi.

You can also send the exit node's traffic through **NordVPN or Mullvad**, so the apartment network can't see it either. See [Hide your traffic with a VPN](#hide-your-traffic-with-a-vpn-optional).

## Install

On the Pi, run:

```bash
git clone https://github.com/vmemphis1/pi-privacy.git
```

```bash
cd pi-privacy
```

```bash
bash install.sh
```

Run it as your normal user, not with `sudo`. It asks for your password when it needs it, and near the end it asks you to choose a password for the Pi-hole admin page. It takes about five to ten minutes.

## Finish in the Tailscale admin console

At [login.tailscale.com/admin](https://login.tailscale.com/admin):

1. **Approve the exit node.** Machines → your Pi → the ... menu → Edit route settings → turn on "Use as exit node".
2. **Point your devices at Pi-hole.** DNS → Nameservers → Add nameserver → Custom → enter the Pi's Tailscale address (the installer prints it, and it starts with 100.). Then turn on "Override DNS servers".
3. **Optional:** Machines → your Pi → ... → Disable key expiry, so the Pi stays on your tailnet.

## Using it

- Ad blocking works on any device with Tailscale switched on.
- To send all your traffic through the Pi, choose the Pi as the exit node in the Tailscale app.
- The Pi-hole admin page is at `http://<pi-name>:8081/admin`, for example http://pi400:8081/admin.
- To change the admin password later, run `sudo pihole setpassword` on the Pi.

If the Pi is switched off, devices with Tailscale on can't look up websites. Switch Tailscale off on that device, or remove the nameserver from step 2.

## Update

```bash
cd ~/pi-privacy && git pull && bash install.sh
```

Running the installer again is safe. It keeps your Pi-hole settings, blocklists and password, and just checks and repairs the setup. To update Pi-hole itself, run `sudo pihole -up`.

If you set up a VPN below, run its script again after updating too, for example `bash nordvpn.sh start` or `bash mullvad.sh start`. The `start` command reuses the saved location. A bare script name selects Australia.

## Hide your traffic with a VPN (optional)

On its own, the exit node sends your traffic out through the apartment's internet, so the building's network and your internet provider can still see which sites you visit. Adding a VPN on the Pi hides that from them:

```
your device → Tailscale → this Pi → VPN → internet
```

There's a script for NordVPN and one for Mullvad. Use one or the other, not both. Run `install.sh` first.

### NordVPN

You need an access token from your Nord Account:

1. On any device, go to [my.nordaccount.com](https://my.nordaccount.com) and sign in.
2. Choose NordVPN, then "Set up NordVPN manually".
3. Choose "Generate new token" and copy it.

Then on the Pi, run:

```bash
bash nordvpn.sh
```

Paste the token when it asks. It stays hidden while you paste. The script installs NordVPN's app and connects to a server in Australia. To use another location, add a country, city or server, with underscores instead of spaces:

```bash
bash nordvpn.sh Japan
```

### Mullvad

You need your 16-digit Mullvad account number. On the Pi, run:

```bash
bash mullvad.sh
```

Type or paste the account number when it asks. It stays hidden and isn't saved on the Pi. The script adds the Pi to your account as a new device (it uses one of your 5 device slots) and connects to a server in Australia. To use another location, add a country code, a city or a server:

```bash
bash mullvad.sh jp
```

Other examples are `au-syd`, `Sydney` and `au-syd-wg-001`. Mullvad's own app would block Tailscale, so the script uses WireGuard directly instead.

### How the VPN setup keeps things safe

- **Exit traffic.** The Pi only forwards internet traffic arriving on `tailscale0` through the chosen VPN interface and only over IPv4. Other public routes, including IPv6, are blocked even while changing servers. Traffic back to the tailnet is allowed.
- **DNS.** Pi-hole can still answer locally and use Unbound on the Pi. The kill switch separately blocks upstream DNS outside the IPv4 tunnel for the `pihole` and `unbound` accounts (TCP and UDP ports 53 and 853). When the VPN is down, cached answers and local blocking can still work. New lookups may fail for **every device using Pi-hole**, including those without the exit node.
- **Management.** Tailscale's own connection and the Pi's normal system resolver can use the local network so the Pi can reconnect. Keep the Pi's `--accept-dns=false` setting from the installer.
- **Failed setup.** Once protection is installed, a failed check or the 10-minute safety timer stops the VPN and leaves the kill switch in place. The last attempted location is saved for a retry. A failed refresh of existing rules stops setup before disconnecting the working VPN. On first install, wait for successful setup before selecting the exit node.
- **Watchdog.** Every 2 minutes the Pi checks the VPN and Tailscale. If the VPN is keeping Tailscale offline, it stops the VPN and leaves a login notice. With Mullvad it also tries another matching server if the current one stops answering.

See [Check one client and recover after a failure](#check-one-client-and-recover-after-a-failure) before relying on the exit node.

### Everyday commands

Check how it's going:

```bash
bash nordvpn.sh status
```

Move to another location:

```bash
bash nordvpn.sh Japan
```

Switch the VPN off and remove it:

```bash
bash nordvpn.sh remove
```

**Only use `remove` if you want direct internet access through the Pi again.** It deliberately removes both protections. For Mullvad, use `mullvad.sh` in the same way. Removing NordVPN signs the Pi out and uninstalls the app. Removing Mullvad offers to take the Pi off your Mullvad account, which frees the device slot.

### Check one client and recover after a failure

Use a maintenance window with just one test client. Keep local access to the Pi in case a service fails at boot. The outage test interrupts uncached lookups for everyone using this DNS server. Examples use Mullvad. Substitute `nordvpn.sh` for NordVPN.

1. On the Pi run `bash mullvad.sh status`, `tailscale ip -4` and `sudo nft list table inet pi_privacy`. Check the provider, Tailscale, routing and both firewall chains. On the client choose the Pi as exit node, use Tailscale DNS, and disable other proxies and browser DNS overrides for the test. Replace the sample address below with the Pi's Tailscale IP.

   ```bash
   PI=100.64.0.1
   tailscale ping "$PI"
   dig @"$PI" example.com A +time=4 +tries=1
   curl --noproxy '*' -4 --max-time 8 https://1.1.1.1/cdn-cgi/trace
   curl --noproxy '*' -6 --max-time 8 'https://[2606:4700:4700::1111]/cdn-cgi/trace'
   ```

   Expect a DNS answer and a VPN IPv4 address in the `ip=` line. Verify the client at [Mullvad's check](https://mullvad.net/check) or [NordVPN's IP check](https://nordvpn.com/what-is-my-ip/). The IPv6 connection must fail. The two numeric URLs test connectivity independently of DNS.

2. Keep the exit node selected. On the Pi run `sudo pi-privacy-vpn rollback` to simulate an interrupted setup. This stops the VPN and disables its automatic restart. Restart the DNS services with `sudo systemctl restart unbound pihole-FTL` to clear caches. Repeat the client probes. Tailscale ping and SSH to the Pi's Tailscale IP should still work. **Neither numeric URL should connect** and a fresh lookup should time out or fail. Compare `sudo nft list table inet pi_privacy` before and after the probes. Expect drops in both `forward` and `output`. If in doubt, capture on the Pi's physical uplink with `sudo tcpdump -ni wlan0 'port 53 or port 853 or host 1.1.1.1 or host 2606:4700:4700::1111'` (change `wlan0` as needed). Look for the test queries or direct connections. Unrelated Pi system lookups can still appear.
3. With the VPN still down, run `sudo systemctl reload pi-privacy-killswitch` and repeat the probes. Reboot the Pi during the maintenance window and repeat when Tailscale returns. Check `sudo journalctl -b -u pi-privacy-killswitch -u tailscaled -u unbound -u pihole-FTL`. The firewall must start before those services, even without a tunnel.
4. Recover with `bash mullvad.sh start` or specify a known working location, for example `bash mullvad.sh jp` or `bash nordvpn.sh Japan`. Repeat step 1. During a server change repeat the IPv4 probe. Stop immediately if you see an ISP address. If a probe leaks, stop using the Pi for exit traffic and DNS until repaired. Do not use `remove` as a recovery step.

If the firewall fails at boot, Tailscale, Pi-hole and Unbound are intentionally held back. From the Pi's console check `sudo journalctl -b -u pi-privacy-killswitch`, fix the reported error, then run `sudo pi-privacy-vpn killswitch on` and `sudo systemctl start tailscaled unbound pihole-FTL`. Retry step 4.

### Firewall and test notes

- The installer adds systemd drop-ins for the three dependent services and Debian's `nftables.service`. The latter loads `/etc/nftables.conf` and the Pi Privacy table together on start and reload, and skips the global stop-time flush. It does not enable that service. Review any custom firewall units before installing. Direct ruleset flushes or loading `/etc/nftables.conf` by hand can bypass these protections.
- These rules cover the installer's DNS configuration. Rerun the provider script after changes to service account IDs. A custom DNS proxy, a different upstream port, or traffic outside this exit node needs separate verification.
- Run `bash tests/vpn.sh` as a normal user for both providers with mock commands and temporary files. On Linux with nftables, iproute2, veth and unprivileged user namespaces, `bash tests/vpn.sh --netns` also loads the generated rules and probes DNS in isolated network namespaces. Neither test needs VPN credentials.
