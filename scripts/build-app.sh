#!/bin/bash
# Builds RohaXterm.app into ./dist (no Xcode needed, just the Command Line Tools).
#   scripts/build-app.sh            release build
#   scripts/build-app.sh --install  also copy to /Applications
set -euo pipefail
cd "$(dirname "$0")/.."

# FreeRDP 3 (embedded RDP) comes from Homebrew (brew install freerdp), or from
# TERMDECK_RDP_PREFIX as filled by scripts/build-rdp-deps.sh (no GPL codecs).
RDP_PREFIX="${TERMDECK_RDP_PREFIX:-/opt/homebrew}"
if [ ! -f "$RDP_PREFIX/include/freerdp3/freerdp/freerdp.h" ]; then
  echo "FreeRDP headers not found in $RDP_PREFIX. Run: brew install freerdp" >&2
  exit 1
fi
SCRATCH="${TERMDECK_SCRATCH:-.build}"
swift build -c release --scratch-path "$SCRATCH"
BIN="$(swift build -c release --scratch-path "$SCRATCH" --show-bin-path)/TermDeck"

APP=dist/RohaXterm.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/TermDeck"
# Only search our own Frameworks folder (and the OS Swift runtime) for libraries: drop
# @loader_path (= Contents/MacOS) and the Command Line Tools path baked in by the toolchain.
for rp in "@loader_path" "/Library/Developer/CommandLineTools/usr/lib/swift-6.2/macosx" "/Library/Developer/CommandLineTools/usr/lib/swift-5.5/macosx"; do
  install_name_tool -delete_rpath "$rp" "$APP/Contents/MacOS/TermDeck" 2>/dev/null || true
done
# Make the app self-contained: bundle FreeRDP/WinPR, OpenSSL & co. into Contents/Frameworks.
# (This Homebrew FreeRDP has its channels built in, so there are no plugin dylibs to copy.)
python3 scripts/bundle-dylibs.py "$APP" TermDeck
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"

# Licences: TermDeck's own, SwiftTerm's, and one folder per Homebrew formula whose
# libraries were bundled above (found from each dylib's real path in the Cellar).
LIC="$APP/Contents/Resources/Licenses"
rm -rf "$LIC"; mkdir -p "$LIC/TermDeck" "$LIC/SwiftTerm"
cp LICENSE NOTICE "$LIC/TermDeck/"
cp .build/checkouts/SwiftTerm/LICENSE* "$LIC/SwiftTerm/" 2>/dev/null || true
# A source-built prefix carries its own licence folders.
if [ -d "$RDP_PREFIX/licenses" ]; then
  cp -R "$RDP_PREFIX"/licenses/* "$LIC/"
fi
for lib in "$APP"/Contents/Frameworks/*.dylib; do
  [ -d "$RDP_PREFIX/licenses" ] && break
  src=$(realpath "/opt/homebrew/lib/$(basename "$lib")" 2>/dev/null) || continue
  case "$src" in /opt/homebrew/Cellar/*) ;; *) continue ;; esac
  keg=$(echo "$src" | cut -d/ -f1-6)            # /opt/homebrew/Cellar/<formula>/<version>
  formula=$(basename "$(dirname "$keg")")
  [ -d "$LIC/$formula" ] && continue
  mkdir -p "$LIC/$formula"
  find "$keg" -maxdepth 1 -type f \( -iname 'LICENSE*' -o -iname 'LICENCE*' -o -iname 'COPYING*' -o -iname 'NOTICE*' \) \
    -exec cp {} "$LIC/$formula/" \;
  [ -n "$(ls -A "$LIC/$formula")" ] || echo "warning: no licence text found for $formula" >&2
done

VERSION=$(cat VERSION 2>/dev/null || echo 0.1.0)
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>RohaXterm</string>
  <key>CFBundleDisplayName</key><string>RohaXterm</string>
  <key>CFBundleIdentifier</key><string>app.termdeck.TermDeck</string>
  <key>CFBundleExecutable</key><string>TermDeck</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>CFBundleURLTypes</key><array><dict>
    <key>CFBundleURLName</key><string>app.termdeck.TermDeck</string>
    <key>CFBundleURLSchemes</key><array><string>termdeck</string></array>
  </dict></array>
</dict></plist>
PLIST

# Sign with a stable identity if one exists (keeps Keychain "Always Allow"
# working across rebuilds); otherwise ad-hoc.
IDENTITY="${TERMDECK_SIGN_IDENTITY:-}"
# A self-signed "TermDeck Local" identity (see README) is untrusted, so it is
# missing from `find-identity -v`; look it up without -v and sign by its hash.
# A stable identity keeps macOS privacy (Documents access) and Keychain
# approvals across rebuilds; ad-hoc signatures change every build.
if [ -z "$IDENTITY" ]; then
  IDENTITY=$(security find-identity -p codesigning 2>/dev/null | awk '/"TermDeck Local"/ {print $2; exit}')
fi
for lib in "$APP"/Contents/Frameworks/*.dylib; do
  codesign --force --options runtime --sign "${IDENTITY:--}" "$lib"
done
# Hardened runtime: blocks DYLD_INSERT_LIBRARIES and similar code injection.
codesign --force --options runtime --entitlements Resources/TermDeck.entitlements --sign "${IDENTITY:--}" "$APP"
codesign --verify --strict "$APP"
echo "Built $APP (signed: ${IDENTITY:-ad-hoc})"

if [ "${1:-}" = "--install" ]; then
  rm -rf /Applications/RohaXterm.app
  cp -R "$APP" /Applications/
  # Formerly TermDeck.app: replace it with a link so MCP client configs and shortcuts
  # that point at /Applications/TermDeck.app/Contents/MacOS/TermDeck keep working.
  if [ -e /Applications/TermDeck.app ] && [ ! -L /Applications/TermDeck.app ]; then rm -rf /Applications/TermDeck.app; fi
  [ -e /Applications/TermDeck.app ] || ln -s RohaXterm.app /Applications/TermDeck.app
  echo "Installed /Applications/RohaXterm.app"
fi
