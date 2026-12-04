#!/usr/bin/env bash
# cac_setup.sh - Generic Linux CAC setup: reader middleware, DoD CAs, browser import.
#
# Run as your NORMAL user (not with sudo); it calls sudo only for system steps.
#   ./cac_setup.sh [--skip-browsers] [--cert-zip FILE] [--cert-url URL] [--no-pin-check]
#
# What it does
#   1. Installs pcscd + CCID driver + OpenSC + NSS tools (apt/dnf/pacman/zypper)
#   2. Enables and starts pcscd (socket-activated)
#   3. Gets the DoD CA bundle (DISA's own download needs a CAC, so a community mirror is the
#      default; or give your own with --cert-zip) and trusts only certs chaining to pinned DoD roots
#   4. Imports CAs into Firefox (native/snap) and Chrome/Chromium/Edge NSS DBs,
#      and registers the OpenSC PKCS#11 module as "CAC Module"
#
# For Azure Virtual Desktop (smart card redirection), see avd_setup.sh.

set -uo pipefail

# Community mirror of the DoD CA certs (DISA's own library requires a CAC to download).
# Override with --cert-url, or pass an official bundle you downloaded with --cert-zip.
CERT_URL="https://militarycac.com/maccerts/AllCerts.zip"
CERT_ZIP=""
DO_BROWSERS=true
TRUST_UNPINNED=false

info() { printf '\033[0;33m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[0;35m[WARN]\033[0m %s\n' "$*"; }
err()  { printf '\033[0;31m[ERROR]\033[0m %s\n' "$*" >&2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --skip-browsers) DO_BROWSERS=false ;;
    --cert-zip)      CERT_ZIP="${2:?}"; shift ;;
    --cert-url)      CERT_URL="${2:?}"; shift ;;
    --no-pin-check)  TRUST_UNPINNED=true ;;   # let you confirm unrecognised roots by hand
    -h|--help)       awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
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
# DISA's own download requires a CAC, which is a chicken-and-egg problem on a fresh linux machine.
# So by default we fetch a community mirror and only trust certificates that chain to these
# pinned DoD roots (SHA-256 of the self-signed root CAs), so the mirror itself isn't trusted.

DOD_ROOT_SHA256=(
  "B107B33F453E5510F68E513110C6F6944BACC263DF0137F821C1B3C2F8F863D2 DoD Root CA 3"
  "559A5189452B13F8233F0022363C06F26E3C517C1D4B77445035959DF3244F74 DoD Root CA 4"
  "1F4EDE9DC2A241F6521BF518424ACD49EBE84420E69DAF5BAC57AF1F8EE294A9 DoD Root CA 5"
  "2A5E41ACA93DF7CC496D2369B7A0A037045D502F1ABAAF76975FC07C6660CF93 DoD Root CA 6"
)

fp_of()          { openssl x509 -in "$1" -noout -fingerprint -sha256 | sed 's/.*=//; s/://g' | tr 'a-f' 'A-F'; }
is_self_signed() { [ "$(openssl x509 -in "$1" -noout -subject_hash)" = "$(openssl x509 -in "$1" -noout -issuer_hash)" ]; }
pin_label()      { local p; for p in "${DOD_ROOT_SHA256[@]}"; do [ "${p%% *}" = "$1" ] && { echo "${p#* }"; return 0; }; done; return 1; }

# Split any cert file (DER/PEM cert, PEM/DER PKCS#7, or a PEM bundle) into one PEM per cert in $WORK/all.
SEQ=0
add_certs_from() {
  local f="$1" tmp="$WORK/tmp.pem"
  SEQ=$((SEQ + 1))
  if   openssl x509  -inform DER -in "$f" -out "$tmp" 2>/dev/null; then :
  elif openssl pkcs7 -inform DER -in "$f" -print_certs -out "$tmp" 2>/dev/null; then :
  elif openssl pkcs7 -inform PEM -in "$f" -print_certs -out "$tmp" 2>/dev/null; then :
  else cp "$f" "$tmp"; fi
  awk -v d="$WORK/all" -v s="$SEQ" '
    /-----BEGIN CERTIFICATE-----/ {k++; out=sprintf("%s/%03d_%03d.pem", d, s, k)}
    out {print > out}
    /-----END CERTIFICATE-----/   {close(out); out=""}' "$tmp"
}

get_certs() {
  local zip="$CERT_ZIP" f
  if [ -z "$zip" ]; then
    info "Downloading DoD CA bundle from $CERT_URL"
    info "(DISA's own download needs a CAC, so this is a community mirror. Certificates should be checked against pinned DoD roots.)"
    zip="$WORK/dod.zip"
    if ! curl -fsSL --retry 3 -o "$zip" "$CERT_URL"; then
      err "Download failed. If you have the official DoD bundle (zip), re-run with --cert-zip FILE."
      exit 1
    fi
  fi
  mkdir -p "$WORK/unz" "$WORK/all" "$WORK/certs"
  unzip -q -o "$zip" -d "$WORK/unz" || { err "Could not unzip $zip"; exit 1; }

  while IFS= read -r -d '' f; do add_certs_from "$f"; done < <(
    find "$WORK/unz" -type f \( -iname '*.cer' -o -iname '*.crt' -o -iname '*.pem' -o -iname '*.der' \
                                -o -iname '*.p7b' -o -iname '*.p7c' \) -print0)
  compgen -G "$WORK/all/*.pem" >/dev/null || { err "No certificates found in $zip."; exit 1; }
  cat "$WORK"/all/*.pem > "$WORK/all.pem"
  info "Found $(find "$WORK/all" -name '*.pem' | wc -l) certificates in the bundle."

  verify_certs
}

# Keep only certificates that are a pinned root, or that chain to one.
verify_certs() {
  local roots="$WORK/roots.pem" c fp label n=0 skipped=0 ans
  local -a skipped_names=() seen=()
  : > "$roots"

  for c in "$WORK"/all/*.pem; do
    is_self_signed "$c" || continue
    fp="$(fp_of "$c")"
    if label="$(pin_label "$fp")"; then
      cat "$c" >> "$roots"; seen+=("$fp")
      info "  trusted root: $label"
      info "    SHA-256 $fp"
    else
      warn "  self-signed cert NOT in the pinned list: $(cn_of "$c")"
      warn "    SHA-256 $fp"
      if $TRUST_UNPINNED && [ -t 0 ]; then
        read -r -p "    Trust this root anyway? [y/N] " ans
        case "$ans" in [yY]*) cat "$c" >> "$roots"; seen+=("$fp") ;; esac
      fi
    fi
  done

  [ -s "$roots" ] || { err "None of the pinned DoD roots are in this bundle, so nothing was trusted. (--no-pin-check lets you confirm roots by hand.)"; exit 1; }
  local p
  for p in "${DOD_ROOT_SHA256[@]}"; do
    printf '%s\n' "${seen[@]}" | grep -qx "${p%% *}" || warn "  pinned root not in bundle: ${p#* }"
  done

  for c in "$WORK"/all/*.pem; do
    fp="$(fp_of "$c")"
    if is_self_signed "$c"; then
      printf '%s\n' "${seen[@]}" | grep -qx "$fp" || { skipped=$((skipped + 1)); skipped_names+=("$(cn_of "$c")"); continue; }
    elif ! openssl verify -no_check_time -CAfile "$roots" -untrusted "$WORK/all.pem" "$c" >/dev/null 2>&1; then
      skipped=$((skipped + 1)); skipped_names+=("$(cn_of "$c")"); continue
    fi
    n=$((n + 1)); cp "$c" "$WORK/certs/$(printf '%03d' "$n").pem"
  done

  info "Will import $n certificates; skipped $skipped that don't chain to a pinned DoD root."
  if [ "$skipped" -gt 0 ]; then
    local s; for s in "${skipped_names[@]:0:15}"; do info "    skipped: ${s:-?}"; done
    [ "$skipped" -gt 15 ] && info "    ... and $((skipped - 15)) more"
  fi
  [ "$n" -gt 0 ] || { err "No certificates passed verification."; exit 1; }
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
