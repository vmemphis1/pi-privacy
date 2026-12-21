# Pi Privacy

Ad blocking, private DNS lookups and a home exit node for a Raspberry Pi, all reached through Tailscale. Nothing needs port forwarding and nothing is opened to the local network, so it works on shared networks such as apartment wifi.

It sets up three things:

- **Pi-hole** blocks ads and trackers for every device that has Tailscale switched on. It only answers devices on your tailnet.
- **Unbound** looks up websites for Pi-hole. It asks the internet's root DNS servers directly, so no single company sees every site you visit. If the network blocks that, it uses Quad9 over encrypted DNS instead. If encrypted DNS is blocked too, it uses Quad9 unencrypted, and ad blocking still works.
- **A Tailscale exit node**, so your phone or laptop can send all its internet traffic through the Pi when you're on public wifi.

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
