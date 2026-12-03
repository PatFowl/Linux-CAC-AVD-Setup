#!/usr/bin/env bash
# cac_setup.sh - Generic Linux CAC setup: reader middleware, DoD CAs, browser import.
#
# Run as your NORMAL user (not with sudo); it calls sudo only for system steps.
#   ./cac_setup.sh [--skip-browsers] [--cert-zip FILE] [--cert-url URL]
#
# What it does
#   1. Installs pcscd + CCID driver + OpenSC + NSS tools (apt/dnf/pacman/zypper)
#   2. Enables and starts pcscd (socket-activated)
#   3. Downloads the DoD PKI CA bundle from DISA (or uses --cert-zip), shows root fingerprints
#   4. Imports CAs into Firefox (native/snap) and Chrome/Chromium/Edge NSS DBs,
#      and registers the OpenSC PKCS#11 module as "CAC Module"
#
# For Azure Virtual Desktop (smart card redirection), see avd_setup.sh.

set -uo pipefail

# DISA's PKI/PKE library. Override with --cert-url if DISA moves it:
#   https://public.cyber.mil/pki-pke/pkipke-document-library/
CERT_URL="https://dl.dod.mil/wp-content/uploads/pki-pke/zip/unclass-certificates_pkcs7_DoD.zip"
CERT_ZIP=""
DO_BROWSERS=true

info() { printf '\033[0;33m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[0;35m[WARN]\033[0m %s\n' "$*"; }
err()  { printf '\033[0;31m[ERROR]\033[0m %s\n' "$*" >&2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --skip-browsers) DO_BROWSERS=false ;;
    --cert-zip)      CERT_ZIP="${2:?}"; shift ;;
    --cert-url)      CERT_URL="${2:?}"; shift ;;
    -h|--help)       sed -n '2,15p' "$0"; exit 0 ;;
    *) err "Unknown option $1"; exit 2 ;;
  esac
  shift
done

if [ "${EUID:-$(id -u)}" -eq 0 ]; then
  err "Run as your normal user, not root (browser profiles live in your home directory)."
  exit 86
fi

SUDO=sudo
command -v sudo >/dev/null || { err "sudo is required."; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------- packages
install_packages() {
  info "Installing packages..."
  if command -v apt-get >/dev/null; then
    $SUDO apt-get update
    $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y \
      pcscd libccid opensc opensc-pkcs11 pcsc-tools libnss3-tools openssl unzip curl
  elif command -v dnf >/dev/null; then
    $SUDO dnf install -y pcsc-lite pcsc-lite-ccid opensc pcsc-tools nss-tools openssl unzip curl
  elif command -v pacman >/dev/null; then
    $SUDO pacman -S --needed --noconfirm pcsclite ccid opensc nss openssl unzip curl
  elif command -v zypper >/dev/null; then
    $SUDO zypper --non-interactive install pcsc-lite pcsc-ccid opensc mozilla-nss-tools openssl unzip curl
  else
    err "No supported package manager (apt/dnf/pacman/zypper). Install pcscd, ccid, opensc, nss-tools, openssl, unzip, curl manually and re-run."
    exit 1
  fi
}

enable_pcscd() {
  info "Enabling and starting pcscd (socket-activated)..."
  if command -v systemctl >/dev/null; then
    $SUDO systemctl enable --now pcscd.socket 2>/dev/null || $SUDO systemctl enable --now pcscd.service
  else
    warn "No systemd found; start pcscd manually."
  fi
}

find_pkcs11() {
  local p
  for p in /usr/lib/x86_64-linux-gnu/opensc-pkcs11.so /usr/lib64/opensc-pkcs11.so \
           /usr/lib/opensc-pkcs11.so /usr/lib/pkcs11/opensc-pkcs11.so \
           /usr/lib/aarch64-linux-gnu/opensc-pkcs11.so; do
    [ -e "$p" ] && { echo "$p"; return; }
  done
  find /usr/lib /usr/lib64 -name opensc-pkcs11.so 2>/dev/null | head -n1
}

# ---------------------------------------------------------------- certs
get_certs() {
  local zip="$CERT_ZIP"
  if [ -z "$zip" ]; then
    info "Downloading DoD PKI bundle from DISA..."
    zip="$WORK/dod.zip"
    if ! curl -fsSL --retry 3 -o "$zip" "$CERT_URL"; then
      err "Download failed. Get the 'PKCS#7 DoD' zip from https://public.cyber.mil/pki-pke/pkipke-document-library/ and re-run with --cert-zip FILE."
      exit 1
    fi
  fi
  mkdir -p "$WORK/unz" "$WORK/certs"
  unzip -q -o "$zip" -d "$WORK/unz" || { err "Could not unzip $zip"; exit 1; }

  # Prefer PEM-encoded p7b, then any p7b
  local p7b
  p7b="$(find "$WORK/unz" -iname '*.pem.p7b' | head -n1)"
  [ -z "$p7b" ] && p7b="$(find "$WORK/unz" -iname '*.p7b' | head -n1)"
  [ -z "$p7b" ] && { err "No .p7b file found in bundle."; exit 1; }

  openssl pkcs7 -inform PEM -in "$p7b" -print_certs -out "$WORK/all.pem" 2>/dev/null \
    || openssl pkcs7 -inform DER -in "$p7b" -print_certs -out "$WORK/all.pem" \
    || { err "Failed to parse $p7b"; exit 1; }

  awk -v d="$WORK/certs" '
    /-----BEGIN CERTIFICATE-----/ {n++; f=sprintf("%s/c%03d.pem", d, n)}
    f {print > f}
    /-----END CERTIFICATE-----/  {close(f); f=""}' "$WORK/all.pem"

  local count; count="$(find "$WORK/certs" -name '*.pem' | wc -l)"
  info "Extracted $count certificates."

  info "Root CAs being trusted (verify against DISA's published hashes if you care):"
  local c
  for c in "$WORK"/certs/*.pem; do
    if openssl x509 -in "$c" -noout -subject -issuer 2>/dev/null | awk '
         /^subject=/{s=$0} /^issuer=/{i=$0} END{sub(/^subject= */,"",s); sub(/^issuer= */,"",i); exit !(s==i)}'; then
      printf '  %s\n    %s\n' \
        "$(openssl x509 -in "$c" -noout -subject | sed 's/^subject= *//')" \
        "$(openssl x509 -in "$c" -noout -fingerprint -sha256)"
    fi
  done
}

# ---------------------------------------------------------------- browsers
cn_of() { openssl x509 -in "$1" -noout -subject -nameopt RFC2253 | sed -n 's/.*CN=\([^,]*\).*/\1/p'; }

import_into_db() {
  local dir="$1" mod="$2" label="$3"
  info "[$label] $dir"
  local c cn fp
  for c in "$WORK"/certs/*.pem; do
    cn="$(cn_of "$c")"; fp="$(openssl x509 -in "$c" -noout -fingerprint -sha1 | tr -d ':' | sed 's/.*=//' | cut -c1-8)"
    certutil -d "sql:$dir" -A -t "CT,," -n "DoD: ${cn:-cert} ($fp)" -i "$c" 2>/dev/null \
      || warn "  could not import ${cn:-$c}"
  done
  if modutil -dbdir "sql:$dir" -list 2>/dev/null | grep -q "CAC Module"; then
    info "  CAC module already registered"
  else
    modutil -dbdir "sql:$dir" -add "CAC Module" -libfile "$mod" -force >/dev/null 2>&1 \
      && info "  registered CAC Module" || warn "  failed to register PKCS#11 module"
  fi
}

setup_browsers() {
  local mod; mod="$(find_pkcs11)"
  [ -z "$mod" ] && { err "opensc-pkcs11.so not found; is opensc installed?"; exit 1; }
  info "Using PKCS#11 module: $mod"

  if pgrep -x firefox >/dev/null || pgrep -x chrome >/dev/null || pgrep -x chromium >/dev/null; then
    warn "A browser is running. Close it first or changes may not take effect/DB may lock."
  fi

  local found=0 db dir root
  # Firefox profiles: native, snap (flatpak is detected but not supported)
  for root in "$HOME/.mozilla/firefox" "$HOME/snap/firefox/common/.mozilla/firefox" \
              "$HOME/.config/mozilla/firefox"; do
    [ -d "$root" ] || continue
    while IFS= read -r db; do
      import_into_db "$(dirname "$db")" "$mod" "Firefox"; found=1
    done < <(find "$root" -maxdepth 2 -name cert9.db 2>/dev/null)
  done
  [ -d "$HOME/.var/app/org.mozilla.firefox" ] && \
    warn "Flatpak Firefox detected: it can't reach pcscd/OpenSC in its sandbox. Use a native/deb/snap Firefox or Chrome."

  # Chrome / Chromium / Edge share ~/.pki/nssdb (create it if one of them exists)
  if command -v google-chrome >/dev/null || command -v google-chrome-stable >/dev/null \
     || command -v chromium >/dev/null || command -v chromium-browser >/dev/null \
     || command -v microsoft-edge >/dev/null || command -v microsoft-edge-stable >/dev/null \
     || [ -d "$HOME/.pki/nssdb" ]; then
    dir="$HOME/.pki/nssdb"
    if [ ! -f "$dir/cert9.db" ]; then
      mkdir -p "$dir"; certutil -d "sql:$dir" -N --empty-password
    fi
    import_into_db "$dir" "$mod" "Chrome/Chromium/Edge"; found=1
  fi

  if command -v snap >/dev/null && snap list firefox >/dev/null 2>&1; then
    info "Snap Firefox: connecting pcscd interface..."
    $SUDO snap connect firefox:pcscd || warn "snap connect failed; try 'sudo snap refresh' and retry."
  fi

  [ "$found" -eq 0 ] && warn "No browser NSS databases found. Launch Firefox/Chrome once, close it, then re-run."
}

# ---------------------------------------------------------------- main
install_packages
enable_pcscd
if $DO_BROWSERS; then get_certs; setup_browsers; fi

cat <<'EOF'

Done. Next steps:
  1. Plug in the reader + CAC and check it:   pcsc_scan     (Ctrl-C to quit)
  2. Restart your browser. Firefox: Settings > Privacy & Security > Security Devices
     should list "CAC Module". Visit a NIPR site and pick your cert.
  3. For Azure Virtual Desktop, run ./avd_setup.sh
EOF
