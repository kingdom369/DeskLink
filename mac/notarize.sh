#!/bin/bash
# Release build for macOS: Developer ID signing + Apple notarization, using the Apple ID already signed in to Xcode.
# No certificate file and no API key are needed: Xcode signs in the cloud ("cloud-managed Developer ID").
#
#   DUOINPUT_TEAM_ID=XXXXXXXXXX ./notarize.sh      # → var/notary/DuoInput-mac.zip
#
# How it works: build.sh makes a universal ad-hoc build → re-sign with the hardened runtime → wrap it in a
# minimal .xcarchive → `xcodebuild -exportArchive` (method developer-id, destination upload) signs and uploads it
# for notarization → poll `xcodebuild -exportNotarizedApp` until Apple is done (the first one can take 30+ minutes)
# → zip the stapled app.
# Over SSH the login keychain is locked, so the xcodebuild steps run through gui-run.sh.
set -euo pipefail
cd "$(dirname "$0")"
TEAM="${DUOINPUT_TEAM_ID:?set DUOINPUT_TEAM_ID to your Apple developer team ID}"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist)"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' Info.plist)"
W="$(cd .. && pwd)/var/notary"
rm -rf "$W"; mkdir -p "$W/DuoInput.xcarchive/Products/Applications"

DUOINPUT_SIGN_IDENTITY=- ./build.sh >/dev/null
APP="$W/DuoInput.xcarchive/Products/Applications/DuoInput.app"
cp -R build/DuoInput.app "$APP"
codesign --force --sign - --options runtime --identifier com.viatree.duoinput "$APP"

cat > "$W/DuoInput.xcarchive/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>ApplicationProperties</key><dict>
<key>ApplicationPath</key><string>Applications/DuoInput.app</string>
<key>Architectures</key><array><string>arm64</string><string>x86_64</string></array>
<key>CFBundleIdentifier</key><string>com.viatree.duoinput</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$BUILD</string>
<key>SigningIdentity</key><string>Apple Development</string>
<key>Team</key><string>$TEAM</string>
</dict>
<key>ArchiveVersion</key><integer>2</integer>
<key>CreationDate</key><date>$(date -u +%Y-%m-%dT%H:%M:%SZ)</date>
<key>Name</key><string>DuoInput</string>
<key>SchemeName</key><string>DuoInput</string>
</dict></plist>
EOF
cat > "$W/export.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>method</key><string>developer-id</string>
<key>destination</key><string>upload</string>
<key>teamID</key><string>$TEAM</string>
<key>signingStyle</key><string>automatic</string>
</dict></plist>
EOF

run() { if [[ -n "${SSH_CONNECTION:-}" ]]; then ./gui-run.sh "$@"; else "$@"; fi; }
run /usr/bin/xcodebuild -exportArchive -archivePath "$W/DuoInput.xcarchive" -exportOptionsPlist "$W/export.plist" \
    -exportPath "$W/upload" -allowProvisioningUpdates | tail -3

for i in $(seq 1 180); do
  rm -rf "$W/notarized"
  if run /usr/bin/xcodebuild -exportNotarizedApp -archivePath "$W/DuoInput.xcarchive" -exportPath "$W/notarized" >/dev/null 2>&1 \
     && [ -d "$W/notarized/DuoInput.app" ]; then break; fi
  echo "waiting for Apple notarization… ($i)"; sleep 60
done
[ -d "$W/notarized/DuoInput.app" ] || { echo "notarization did not finish in 3 hours"; exit 1; }
xcrun stapler validate "$W/notarized/DuoInput.app"
spctl -a -vvv -t exec "$W/notarized/DuoInput.app"
(cd "$W/notarized" && ditto -c -k --keepParent DuoInput.app "$W/DuoInput-mac.zip")
shasum -a 256 "$W/DuoInput-mac.zip"
