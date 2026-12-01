#!/bin/bash
# Builds SCmapper from the folder this script is in.
# Stops with a clear error if the build fails (and never opens a half-built app).
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$HOME/SCmapper"
LOG="$WORK/build.log"

mkdir -p "$WORK"
# Version: written in the file VERSION (e.g. 1.0). The build number in the file BUILD is counted up after every successful build.
[ -f "$HERE/VERSION" ] || echo "1.0" > "$HERE/VERSION"
[ -f "$HERE/BUILD" ] || echo "0" > "$HERE/BUILD"
SC_VERSION="$(tr -d ' \n' < "$HERE/VERSION")"
SC_BUILD=$(( $(tr -d ' \n' < "$HERE/BUILD") + 1 ))
cp "$HERE/main.mm" "$HERE/CMakeLists.txt" "$HERE/AppIcon.icns" "$WORK/"
cp "$HERE/docs/SCmapper Guide.html" "$WORK/SCmapper Guide.html"
cd "$WORK"

if [ ! -d vst3sdk ]; then
  if [ -d "$HOME/VST3Mapper/vst3sdk" ]; then
    echo "Copying the Steinberg VST3 SDK from ~/VST3Mapper (the old project is not touched)..."
    cp -R "$HOME/VST3Mapper/vst3sdk" vst3sdk
  else
    echo "Downloading the Steinberg VST3 SDK (can take a few minutes)..."
    git clone --recursive --branch v3.8.1_build_84 https://github.com/steinbergmedia/vst3sdk.git
  fi
fi

pkill -9 SCmapper 2>/dev/null || true

rm -rf build/SCmapper.app   # so a failed build can never reuse an old app

if ! cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -DSC_VERSION="$SC_VERSION" -DSC_BUILD="$SC_BUILD" > "$LOG" 2>&1; then
  echo "ERROR: cmake could not set up the build. Last lines:"
  tail -20 "$LOG"
  echo "Full log: $LOG"
  exit 1
fi

if ! cmake --build build --config Release > "$LOG" 2>&1; then
  echo "ERROR: the build failed. The most important lines:"
  grep -E "error|undefined|ld:" -A3 "$LOG" | head -40
  echo ""
  echo "Full log: $LOG"
  echo "The old app in the project folder has not been touched."
  exit 1
fi

if [ ! -x build/SCmapper.app/Contents/MacOS/SCmapper ]; then
  echo "ERROR: the build reported no error, but the program file is missing. Last lines:"
  tail -20 "$LOG"
  echo "Full log: $LOG"
  exit 1
fi

rm -rf "$HERE/SCmapper.app"
cp -R build/SCmapper.app "$HERE/SCmapper.app"
touch "$HERE/SCmapper.app"
echo "$SC_BUILD" > "$HERE/BUILD"
if rm -rf /Applications/SCmapper.app 2>/dev/null && cp -R build/SCmapper.app /Applications/SCmapper.app 2>/dev/null; then
  echo "A copy was put in /Applications/SCmapper.app"
else
  echo "WARNING: could not copy the app to /Applications (missing permissions?)."
fi
echo "Version $SC_VERSION (build $SC_BUILD)"
echo "Build succeeded. The app is in: $HERE/SCmapper.app"
open "$HERE/SCmapper.app"
