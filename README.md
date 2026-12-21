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

If you set up a VPN below, run its script again after updating too, for example `bash nordvpn.sh`. It keeps your sign in and location.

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

- **Kill switch.** If the VPN drops, traffic from devices using the Pi as their exit node is blocked until it's back. Nothing goes out through the apartment network in the meantime.
- **Tailscale keeps working.** Tailscale's own connection stays outside the VPN, so you can always reach the Pi.
- **Safety timer.** The script checks that everything works before it finishes. If a check fails, or your connection to the Pi drops halfway, the Pi undoes the change by itself within 10 minutes and goes back to how it was.
- **Watchdog.** Every 2 minutes the Pi checks that the VPN and Tailscale get along. If the VPN ever stops Tailscale from connecting, it switches the VPN off, keeps the kill switch on, and leaves a note you see the next time you log in. With Mullvad, it also moves to another server if the current one stops answering.
- **Ad blocking keeps working** on every device, whether it uses the exit node or not, and whether the VPN is up or not.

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

For Mullvad, use `mullvad.sh` in the same way. Removing NordVPN signs the Pi out and uninstalls the app. Removing Mullvad offers to take the Pi off your Mullvad account, which frees the device slot.

### Good to know

- Only IPv4 goes through the VPN. Apps fall back to IPv4 by themselves, so you shouldn't notice.
- Some websites block VPN addresses. If one won't load, turn off the exit node on that device for a moment.
- The Pi's own updates may still look up website names through the apartment network. Your devices' lookups always go through Pi-hole and Unbound, which use the VPN.
