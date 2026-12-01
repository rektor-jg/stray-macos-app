#!/usr/bin/env bash
# Assembles the .app from the SwiftPM binary. MenuBarExtra needs a full bundle
# (Info.plist with LSUIElement), otherwise there is no app identity and no menu bar icon.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
swift build -c "$CONFIG"

BIN=".build/$CONFIG/Stray"
APP="build/Stray.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Stray"
cp App/Info.plist "$APP/Contents/Info.plist"

# Resources (translations) MUST ship inside the bundle, same as in release.sh.
#
# The old SwiftPM build system baked an absolute path to .build/…/Stray_Stray.bundle
# into the binary, and the app from this script only worked because the .build
# folder sat next to it. Swift Build (the default in the Swift 6.4 toolchain,
# .build/.buildSystem_* = swiftbuild) no longer writes that path and looks for
# resources in Contents/Resources. Without this copy the app crashes on its first
# string: "unable to find bundle named Stray_Stray".
RES=".build/$CONFIG/Stray_Stray.bundle"
if [ -d "$RES" ]; then
    cp -R "$RES" "$APP/Contents/Resources/"
else
    echo "missing $RES: the app would not find its translations" >&2
    exit 1
fi

# Sign with a STABLE identity when one is available.
#
# An ad-hoc signature derives its identity from the binary's checksum, so it changes
# on EVERY build, and macOS ties permissions (notifications, access to Documents and
# Desktop) to that identity. The result: the app asks for everything again on every
# launch. A development certificate gives an identity that stays the same across
# builds, so a permission granted once stays granted.
IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | grep -E "Developer ID Application|Apple Development" | head -1 \
    | sed -E 's/.*"(.*)"/\1/')"

if [ -n "${IDENTITY:-}" ]; then
    codesign --force --sign "$IDENTITY" "$APP" 2>/dev/null \
        && echo "signed: $IDENTITY" \
        || codesign --force --sign - "$APP" 2>/dev/null
else
    echo "no certificate: ad-hoc signature (macOS will ask for permissions again after every build)"
    codesign --force --sign - "$APP" 2>/dev/null || true
fi

echo "done: $APP"
echo "run:      open $APP"
echo "CLI scan: $APP/Contents/MacOS/Stray --scan"
