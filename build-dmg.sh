#!/bin/bash
# Builds "build/Lid Agent.app" and "build/Lid Agent.dmg" with Apple tools only.
# Optional: LIDAGENT_SIGN_IDENTITY, LIDAGENT_NOTARY_PROFILE.
set -euo pipefail
cd "$(dirname "$0")"
SDK=$(xcrun --sdk macosx --show-sdk-path); SDKV=$(xcrun --sdk macosx --show-sdk-version); MINOS=13.0
# Assembled outside the project: iCloud tags bundles in Documents with attributes that codesign rejects.
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
APP="$W/stage/Lid Agent.app"; DMG="$W/Lid Agent.dmg"; RES=build/resources
rm -rf build; mkdir -p "$RES" "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "== Icons"
swiftc -O Tools/icons.swift -o "$W/icons"
first() { local f; for f in "$@"; do if [ -f "$f" ]; then echo "$f"; return; fi; done; }
A=assets; [ -d "$A" ] || A=Assets
icon=$(first "$A/app-icon.png" "$A/official_app_icon.png")
"$W/icons" appicon "$W/icon.png" ${icon:+"$icon"}
mkdir "$W/AppIcon.iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s "$W/icon.png" --out "$W/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$W/icon.png" --out "$W/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$W/AppIcon.iconset" -o "$RES/AppIcon.icns"
for n in main:Main chatgpt:Chatgpt gemini:Gemini; do
  src=$(first "$A/icon-${n%%:*}.png" "$A/Menu_bar_${n##*:}.png")
  if [ -n "$src" ]; then "$W/icons" template "$src" "$RES/menu-${n%%:*}"
  else echo "menu-${n%%:*}: no artwork, the app will use an SF Symbol"; fi
done

echo "== Compile"
BIN="$APP/Contents/MacOS/lidagent"
swiftc -target arm64-apple-macos$MINOS -sdk "$SDK" -default-isolation MainActor -Osize -whole-module-optimization \
  -warnings-as-errors -Xlinker -dead_strip Sources/*.swift -o "$BIN"
if ! vtool -show-build "$BIN" | grep -Eq "sdk $SDKV\$"; then
  vtool -set-build-version macos $MINOS "$SDKV" -replace -output "$W/fixed" "$BIN" && mv "$W/fixed" "$BIN" && chmod +x "$BIN"
fi
vtool -show-build "$BIN" | grep -Eq "minos $MINOS\$"
strip -x "$BIN"
cp "$RES"/* "$APP/Contents/Resources/"
cp Tools/Info.plist "$APP/Contents/Info.plist"
plutil -lint -s "$APP/Contents/Info.plist"

echo "== Sign"
ID="${LIDAGENT_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application[^"]*\)".*/\1/p' | head -1)}"
if [ -n "$ID" ]; then
  codesign --force --options runtime --timestamp --sign "$ID" "$BIN"
  codesign --force --options runtime --timestamp --sign "$ID" "$APP"
else
  codesign --force --sign - "$BIN"
  codesign --force --sign - "$APP"
  echo "Ad-hoc signed. Other Macs will show a Gatekeeper warning unless this is built with a Developer ID certificate and notarized."
fi
codesign --verify --deep --strict "$APP"

echo "== Disk image"
ln -s /Applications "$W/stage/Applications"
if diskutil image create from --help >/dev/null 2>&1; then
  diskutil image create from --format ULFO --volumeName "Lid Agent" "$W/stage" "$DMG" >/dev/null
else
  hdiutil create -quiet -ov -fs APFS -format ULFO -volname "Lid Agent" -srcfolder "$W/stage" "$DMG"
fi
if [ -n "$ID" ]; then codesign --force --timestamp --sign "$ID" "$DMG"; fi
if [ -n "${LIDAGENT_NOTARY_PROFILE:-}" ]; then
  xcrun notarytool submit "$DMG" --keychain-profile "$LIDAGENT_NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
  spctl -a -t open --context context:primary-signature -v "$DMG"
fi
ditto "$APP" "build/Lid Agent.app"; cp "$DMG" build/
ls -l "build/Lid Agent.app/Contents/MacOS/lidagent" "build/Lid Agent.dmg"
