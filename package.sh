#!/bin/bash
# Makes dist/SCmapper-<version>.zip from the app that rebuild.sh built (Apple Silicon, signed ad-hoc, not notarized).
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
APP="$HERE/SCmapper.app"
VER="$(tr -d ' \n' < "$HERE/VERSION")"
[ -d "$APP" ] || { echo "ERROR: $APP does not exist. Run ./rebuild.sh first."; exit 1; }
ARCHS="$(lipo -archs "$APP/Contents/MacOS/SCmapper")"
[ "$ARCHS" = "arm64" ] || echo "WARNING: the app is built for '$ARCHS' (expected arm64)."

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/SCmapper"
cp -R "$APP" "$STAGE/SCmapper/SCmapper.app"
xattr -cr "$STAGE/SCmapper/SCmapper.app"
codesign --force --deep --sign - "$STAGE/SCmapper/SCmapper.app"
codesign --verify --deep --strict "$STAGE/SCmapper/SCmapper.app"

cp "$HERE/LICENSE" "$HERE/THIRD_PARTY_NOTICES.txt" "$STAGE/SCmapper/"
cat > "$STAGE/SCmapper/READ ME FIRST.txt" <<TXT
SCmapper $VER - maps for Softube Console 1, made from VST3 plugins
SCmapper is not made by or affiliated with Softube.

Needs a Mac with Apple Silicon (M1 or newer) and macOS 11 or later.

1. Drag SCmapper.app to your Applications folder.
2. The app is not signed with a paid Apple developer account, so macOS blocks it the first time.
   Double-click it once, then open System Settings > Privacy & Security, scroll down and press "Open Anyway"
   next to the message about SCmapper, and confirm. You only do this once.
   (If it does not work, open Terminal and run:  xattr -dr com.apple.quarantine /Applications/SCmapper.app )
3. Open the guide from the Help menu in the app.

Maps are saved in ~/Library/Application Support/Softube/SCMaps. Nothing else is added there.

SCmapper is free software under the MIT License (see LICENSE and THIRD_PARTY_NOTICES.txt).
TXT

mkdir -p "$HERE/dist"
OUT="$HERE/dist/SCmapper-$VER.zip"
rm -f "$OUT"
( cd "$STAGE" && ditto -c -k --norsrc --noextattr --noqtn --noacl --keepParent SCmapper "$OUT" )   # no hidden ._ files in the zip
grep -qx 'dist/' "$HERE/.gitignore" || echo 'dist/' >> "$HERE/.gitignore"
echo "Done: $OUT"
open -R "$OUT"
