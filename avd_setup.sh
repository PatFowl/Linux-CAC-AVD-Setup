#!/usr/bin/env bash
# avd_setup.sh - Install FreeRDP and the avd-connect wrapper for Azure Virtual Desktop
# with CAC (smart card) redirection. Run cac_setup.sh first (reader middleware + pcscd).
#
# Run as your NORMAL user; it calls sudo only to install packages.
#   ./avd_setup.sh

set -uo pipefail

info() { printf '\033[0;33m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[0;35m[WARN]\033[0m %s\n' "$*"; }
err()  { printf '\033[0;31m[ERROR]\033[0m %s\n' "$*" >&2; }

if [ "${EUID:-$(id -u)}" -eq 0 ]; then
  err "Run as your normal user, not root."
  exit 86
fi
SUDO=sudo
command -v sudo >/dev/null || { err "sudo is required."; exit 1; }
command -v curl >/dev/null || [ -f "${BASH_SOURCE[0]:-}" ] || { err "curl is required for one-liner use."; exit 1; }

# avd-connect comes from the repo checkout next to this script. When this script is run
# as a one-liner (bash -c "$(wget ...)"), there is no checkout, so download it instead.
AVD_CONNECT_URL="${AVD_CONNECT_URL:-https://raw.githubusercontent.com/PatFowl/Linux-CAC-AVD-Setup/main/avd-connect}"
WRAPPER=""
src="${BASH_SOURCE[0]:-}"
if [ -f "$src" ] && [ -f "$(dirname "$src")/avd-connect" ]; then
  WRAPPER="$(cd "$(dirname "$src")" && pwd)/avd-connect"
else
  WORK="$(mktemp -d)"
  trap 'rm -rf "$WORK"' EXIT
  info "Downloading avd-connect..."
  if curl -fsSL --retry 3 -o "$WORK/avd-connect" "$AVD_CONNECT_URL" && [ -s "$WORK/avd-connect" ]; then
    WRAPPER="$WORK/avd-connect"
  else
    err "Could not find or download avd-connect ($AVD_CONNECT_URL)."
    exit 1
  fi
fi

command -v pcscd >/dev/null || [ -x /usr/sbin/pcscd ] || \
  warn "pcscd not found. Run ./cac_setup.sh first or the card won't be visible."

install_freerdp() {
  info "Installing FreeRDP..."
  if command -v apt-get >/dev/null; then
    local pkg=freerdp2-x11   # FreeRDP 3 is needed for AVD; fall back only so something installs
    apt-get -s install freerdp3-x11 >/dev/null 2>&1 && pkg=freerdp3-x11
    $SUDO apt-get update
    $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y "$pkg"
  elif command -v dnf >/dev/null; then
    $SUDO dnf install -y freerdp
    # Stable Fedora 43/44 shipped FreeRDP 3.33.x, which predates the Azure Government (.us) fix.
    info "Trying FreeRDP from updates-testing (3.34+ has the Azure Government fix)..."
    $SUDO dnf upgrade -y --refresh --enablerepo=updates-testing freerdp \
      || warn "Could not upgrade FreeRDP from updates-testing; avd-connect --gov will use manual overrides."
  elif command -v pacman >/dev/null; then
    $SUDO pacman -S --needed --noconfirm freerdp
  elif command -v zypper >/dev/null; then
    $SUDO zypper --non-interactive install freerdp
  else
    err "No supported package manager. Install FreeRDP 3.x manually, then re-run to install avd-connect."
    return 1
  fi
}

install_freerdp || warn "FreeRDP install failed; installing the wrapper anyway."

bin="$HOME/.local/bin"
mkdir -p "$bin"
install -m 0755 "$WRAPPER" "$bin/avd-connect"
info "Installed $bin/avd-connect"
case ":$PATH:" in *":$bin:"*) ;; *) warn "$bin is not on your PATH." ;; esac

cat <<'EOF'

Done. Usage:
  avd-connect workspace.rdpw            # commercial Azure
  avd-connect --gov workspace.rdpw      # Azure Government / DoD
Sign-in opens a browser; pick your CAC cert there.
If CAC certs don't appear inside the remote session, run `certutil -scinfo` there.
EOF
