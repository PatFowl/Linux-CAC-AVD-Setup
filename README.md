# Linux-CAC-AVD-Setup

Get a Common Access Card (CAC) working on Linux: reader drivers, DoD certificates, browser configuration, and optionally a remote desktop client for Azure Virtual Desktop (AVD). 

This is still early in development. I am creating this because I have not found a project that automates the setup of the Army's Azure Virtual Desktop on Linux. Used this script on my personal Fedora machine to get AVD with CAC pass through working and hoping to help others out, but Distro support is going to be mixed for the AVD portion because FreeRDP 3.34+ has an Azure Gov fix which hasn't been pushed to many distros yet.

## Quick start

Run as your normal user, not root. The scripts call `sudo` only where needed.

```bash
# CAC setup
bash -c "$(wget -qO- https://raw.githubusercontent.com/PatFowl/Linux-CAC-AVD-Setup/main/cac_setup.sh)"

# AVD remote desktop (optional)
bash -c "$(wget -qO- https://raw.githubusercontent.com/PatFowl/Linux-CAC-AVD-Setup/main/avd_setup.sh)"
```

Or use **Code > Download ZIP** on the [GitHub page](https://github.com/PatFowl/Linux-CAC-AVD-Setup), unzip it, and grant execute permisions. If you prefer `git`, `git clone https://github.com/PatFowl/Linux-CAC-AVD-Setup.git` works too.

Validate you CAC works by:
1. Plug in your reader and card, and run `pcsc_scan`. You should see the card's ATR.
2. Restart your browser. In Firefox, check Settings > Privacy & Security > Security Devices for **CAC Module**.
3. Visit a CAC-protected site and choose your certificate.

For Army Azure Virtual Desktop access:
1. You will need to sign in and pull a .rdpw file from the Remote Desktop Web Client here: https://client.wvd.azure.us/arm/webclient/index.html
2. After signing in, click the gear icon in the top right corner, and swap from "open resources in the browser" to "Download the rdp file"
3. Running avd-connect should have pull the most recent .rdpw file from your Downloads, and it should redirect you to a web browser sign in before launching
4. The .rdpw files expire periodically and will need to be pulled routinely

## `cac_setup.sh`

Supports apt, dnf, pacman and zypper.

1. Installs `pcscd`, the CCID driver, OpenSC, NSS tools, `openssl`, `unzip` and `curl`.
2. Enables and starts `pcscd` (socket-activated, so the service may show as inactive until something uses the reader).
3. Downloads the DoD PKI bundle from militarycac.com, checks the fingerprints, and splits it into individual certificates.
4. Prints the root CA fingerprints before importing anything.
5. Imports the CAs and registers OpenSC's PKCS#11 module as "CAC Module" in:
   - Firefox (native and snap)
   - Chrome, Chromium and Edge (shared `~/.pki/nssdb`)

Options:

| Option | Meaning |
|--------|---------|
| `--skip-browsers` | Only install the middleware and enable `pcscd`. |
| `--cert-zip FILE` | Use a bundle you downloaded yourself instead of fetching one. |
| `--cert-url URL` | Download the bundle from a different URL. |

Close your browser before running it. Open browsers can lock their certificate databases.

**Not supported:** Flatpak browsers. Their sandbox can't reach `pcscd` or OpenSC. Use a native or snap build.

## `avd_setup.sh` and `avd-connect`

`avd_setup.sh` installs FreeRDP and copies `bin/avd-connect` to `~/.local/bin`.

```bash
avd-connect                        Finds the newest .rdpw/.rdp in Downloads each run.
avd-connect FILE.rdpw              Use this file instead.
avd-connect --gov | --commercial   Override cloud detection (normally read from the .rdpw)
```

Anything extra you pass is handed straight to FreeRDP.

Things to know:

- **You need the workspace's `.rdpw` or `.rdp` file.** Unlike the Microsoft client, FreeRDP can't subscribe to a workspace feed URL. You should be able to get it from the Remote Desktop Web Client.
- **Sign-in opens a browser.** Pick your CAC certificate there, which is why `cac_setup.sh` comes first.
- **FreeRDP before 3.34 defaults to commercial endpoints
- **FreeRDP 3.x is required** for AVD sign-in. Fedora 43/44 stable ships 3.33.x, so `avd_setup.sh` pulls 3.34.x from `updates-testing`. Other distros may ship older versions.
- **Inside the remote session**, if your CAC certificates don't appear, run `certutil -scinfo` there.

## Why two scripts?

Browser-only CAC use and AVD are separate problems, and not everyone needs both.

| Script | Who needs it | What it does |
|--------|--------------|--------------|
| `cac_setup.sh` | All CAC Users | Installs the smart card stack, imports DoD CAs into your browsers, registers the CAC with them. |
| `avd_setup.sh` | AVD users | Installs FreeRDP and an `avd-connect` wrapper that passes your CAC through to the remote session. |

The AVD web client can't redirect smart cards, so NIPR-only sites opened from inside a browser-based AVD session fail. A native RDP client with smart card redirection fixes that.
## Troubleshooting

| Symptom | Try |
|---------|-----|
| `pcsc_scan` sees no reader | Replug the reader. Check `systemctl status pcscd.socket`. Check `lsusb`. |
| Reader found, no card | Reseat the card and check the reader is supported by CCID. |
| No "CAC Module" in Firefox | Quit Firefox fully and re-run `cac_setup.sh`. Launch Firefox once first if it has no profile. |
| Snap Firefox can't see the card | `sudo snap connect firefox:pcscd`, then `sudo snap refresh`. |
| avd-connect fails after working prior | Pull a new .rpdw cert from the Remote Desktop Web Client|

## License

MIT. See `LICENSE`.
