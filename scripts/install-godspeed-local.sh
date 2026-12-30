#!/usr/bin/env bash
# Build Godspeed from this checkout and install it to /Applications/GODSPEED.app, signed with the private
# local identity in ~/Library/Keychains/godspeed-sign.keychain-db (password in ~/.config/godspeed/sign.pw).
# The signature is stable across rebuilds, so macOS keeps Accessibility and Screen Recording once granted.
# No login-keychain password is needed. Never runs `doctor` (it opens onboarding windows).
set -euo pipefail

case "${1:-}" in
  ""|--stage-only|--offer) ;;
  --install-staged) [[ $# == 2 ]] || { echo "Supply the path to a staged GODSPEED.app" >&2; exit 2; } ;;
  *) echo "Usage: $0 [--stage-only | --offer | --install-staged GODSPEED.app]" >&2; exit 2 ;;
esac

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
DEST="${GODSPEED_INSTALL_DIR:-/Applications}/GODSPEED.app" # another folder only for update tests
KC="$HOME/Library/Keychains/godspeed-sign.keychain-db"
IDENT=1F60B31775FF42888E1C427FD237504A8DF87715 # "OCU Fast Local Signing"
ENTITLEMENTS="$HOME/Projects/ocu-src/godspeed-sign/godspeed.entitlements"
OBU_SRC="${OBU_SRC:-$HOME/Projects/godspeed-browser}" # Godspeed fork: relay grants, agent tabs
LOG="${TMPDIR:-/tmp}/godspeed-install.log"

if [[ "${1:-}" == "--install-staged" ]]; then
  app="$2"
  stage="$(dirname "$app")"
  [[ "$(basename "$app")" == GODSPEED.app && -x "$app/Contents/MacOS/OpenComputerUse" ]] || exit 2
else
  security unlock-keychain -p "$(cat "$HOME/.config/godspeed/sign.pw")" "$KC"
  stage="$(mktemp -d "${TMPDIR:-/tmp}/godspeed-install.XXXXXX")"
  # The build is a whole app. Whatever happens, it does not stay behind; only --stage-only hands it over.
  if [[ "${1:-}" != "--stage-only" ]]; then
    trap 'mv "$stage" "$HOME/.Trash/godspeed-build $(date +%Y%m%d-%H%M%S)" 2>/dev/null || true' EXIT
  fi

  OPEN_COMPUTER_USE_APP_VARIANT=dev \
  OPEN_COMPUTER_USE_PACKAGE_VERSION="$(cat "$repo_root/VERSION")" \
  OPEN_COMPUTER_USE_INCLUDE_LOCKED_USE=0 \
  OPEN_COMPUTER_USE_CODESIGN_MODE=identity \
  OPEN_COMPUTER_USE_CODESIGN_IDENTITY="$IDENT" \
  OPEN_COMPUTER_USE_CODESIGN_KEYCHAIN="$KC" \
  OPEN_COMPUTER_USE_APP_OUTPUT_DIR="$stage" \
    nice -n 10 "$repo_root/scripts/build-open-computer-use-app.sh" --configuration release --arch native >"$LOG" 2>&1 \
    || { grep -E "error:" "$LOG" | head -10 || true; echo "build failed; see $LOG" >&2; exit 1; }
  if grep -q "error: " "$LOG"; then grep -E "error: " "$LOG" | head -10; exit 1; fi
  app="$stage/GODSPEED.app"
  test -x "$app/Contents/MacOS/OpenComputerUse"

  # Bundle Open Browser Use's `obu` (Chrome bridge) so the browser tool needs no separate install.
  if [ -d "$OBU_SRC/cmd/open-browser-use" ]; then
    mkdir -p "$app/Contents/Helpers"
    (cd "$OBU_SRC" && nice -n 10 env CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 \
       go build -trimpath -o "$app/Contents/Helpers/obu" ./cmd/open-browser-use) >>"$LOG" 2>&1
    codesign --force --sign "$IDENT" --keychain "$KC" --options runtime "$app/Contents/Helpers/obu"
  fi
  codesign --force --sign "$IDENT" --keychain "$KC" --options runtime,library \
    ${ENTITLEMENTS:+--entitlements "$ENTITLEMENTS"} "$app"
fi
codesign --verify --strict --deep "$app"
codesign --verify --strict -R "=identifier \"com.michael.godspeed\" and certificate leaf = H\"$IDENT\"" "$app"

if [[ "${1:-}" == "--offer" ]]; then
  # The updater installs it when nobody is at the Mac and the task set says it is not worse.
  /usr/bin/python3 "$repo_root/scripts/godspeed_autoupdate.py" offer "$app"
  exit
fi
if [[ "${1:-}" == "--stage-only" ]]; then
  printf 'Staged signed app at %s\n' "$app"
  exit 0
fi

# Copy and check first, beside the installed one. Only then swap, by rename, so there is always a whole app.
new="$(dirname "$DEST")/.GODSPEED.installing"
old="$HOME/.Trash/GODSPEED old $(date +%Y%m%d-%H%M%S).app"
if [ -e "$new" ]; then mv "$new" "$HOME/.Trash/GODSPEED unfinished $(date +%Y%m%d-%H%M%S)"; fi
ditto "$app" "$new"
codesign --verify --strict --deep "$new"
if [ -e "$DEST" ]; then
  $LSR -u "$DEST" 2>/dev/null || true
  mv "$DEST" "$old"
fi
if ! mv "$new" "$DEST"; then
  if [ -e "$old" ]; then mv "$old" "$DEST"; fi
  echo "could not put the new app in place; the old one is back" >&2
  exit 1
fi
# Stop only Godspeed's app agent so the next call picks up the new binary. The `mcp` processes belong to
# connected agents (Claude, Codex, PURE): since 30 Nov 2026 they reconnect to the new agent by themselves,
# so killing them would only cut those agents off.
pkill -f "$DEST/Contents/MacOS/OpenComputerUse __open-computer-use-app-agent" 2>/dev/null || true
# Only one copy may be registered, or System Settings can bind permissions to the wrong one.
$LSR -u "$app" 2>/dev/null || true
if [[ "$DEST" == /Applications/* ]]; then $LSR -f "$DEST"; fi
codesign -d -r- "$DEST" 2>&1 | grep designated
echo "installed $DEST $(cat "$repo_root/VERSION")"
