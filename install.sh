#!/bin/bash
# First install of Hub on a Mac:
#   curl -fsSL https://raw.githubusercontent.com/matejgerek/hub/main/install.sh | bash
#
# Downloads the latest release, checks its SHA-256 against the manifest and its code signature
# against the signer pinned in the registry, and copies Hub.app to /Applications. curl does not
# set the quarantine flag, so Hub opens without a Gatekeeper detour. After this, Hub updates itself.
set -euo pipefail

MANIFEST_URL="https://github.com/matejgerek/hub/releases/latest/download/manifest.json"
REGISTRY_URL="https://raw.githubusercontent.com/matejgerek/hub-registry/main/registry.json"
ID="com.matejgerek.hub"
DEST="/Applications/Hub.app"

fail() { echo "error: $*" >&2; exit 1; }
[[ "$(uname -s)" == "Darwin" ]] || fail "Hub is a macOS app."

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hub-install.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

echo "› Reading the manifest"
curl -fsSL --proto '=https' --tlsv1.2 "$MANIFEST_URL" -o "$WORK/manifest.json"
curl -fsSL --proto '=https' --tlsv1.2 "$REGISTRY_URL" -o "$WORK/registry.json"
field() { /usr/bin/plutil -extract "$2" raw -o - "$1" 2>/dev/null; }
VERSION="$(field "$WORK/manifest.json" version)" || fail "the manifest has no version"
URL="$(field "$WORK/manifest.json" artifacts.0.url)" || fail "the manifest has no download"
SHA256="$(field "$WORK/manifest.json" artifacts.0.sha256)" || fail "the manifest has no sha256"
MINIMUM="$(field "$WORK/manifest.json" requires.macos || true)"
SIGNER_NAME=""
for i in $(seq 0 200); do
  ENTRY_ID="$(field "$WORK/registry.json" "apps.$i.id")" || break
  if [[ "$ENTRY_ID" == "$ID" ]]; then SIGNER_NAME="$(field "$WORK/registry.json" "apps.$i.signer")"; break; fi
done
[[ -n "$SIGNER_NAME" ]] || fail "the registry does not list Hub"
SIGNER="$(field "$WORK/registry.json" "signers.$SIGNER_NAME")" || fail "the registry names no signer for Hub"
[[ "$URL" == https://* ]] || fail "the download URL is not https"

if [[ -n "$MINIMUM" ]]; then
  CURRENT="$(sw_vers -productVersion)"
  if [[ "$(printf '%s\n%s\n' "$MINIMUM" "$CURRENT" | sort -V | head -n 1)" != "$MINIMUM" ]]; then
    fail "Hub $VERSION needs macOS $MINIMUM or later (this Mac runs $CURRENT)."
  fi
fi

echo "› Downloading Hub $VERSION"
curl -fSL --proto '=https' --tlsv1.2 --progress-bar "$URL" -o "$WORK/Hub.zip"
FOUND="$(shasum -a 256 "$WORK/Hub.zip" | awk '{print $1}')"
[[ "$FOUND" == "$SHA256" ]] || fail "the download does not match the manifest's SHA-256"

echo "› Verifying"
/usr/bin/ditto -x -k "$WORK/Hub.zip" "$WORK/unpacked"
APP="$WORK/unpacked/Hub.app"
[[ -d "$APP" ]] || fail "the download does not contain Hub.app"
/usr/bin/codesign --verify --deep --strict -R="identifier \"$ID\" and ($SIGNER)" "$APP" \
  || fail "the code signature does not match the signer pinned in the registry"

echo "› Installing to $DEST"
if pgrep -xq Hub; then
  osascript -e 'tell application id "com.matejgerek.hub" to quit' >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -xq Hub || break; sleep 0.5; done
fi
if [[ -e "$DEST" ]]; then
  mv "$DEST" "$WORK/old.app" || fail "could not replace $DEST"
fi
if ! mv "$APP" "$DEST"; then
  [[ -e "$WORK/old.app" ]] && mv "$WORK/old.app" "$DEST"
  fail "could not copy Hub to /Applications"
fi

echo "✓ Hub $VERSION installed"
open "$DEST"
