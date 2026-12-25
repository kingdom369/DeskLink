#!/bin/bash
# Release build for macOS: Developer ID signing + Apple notarization, using the Apple ID already signed in to Xcode.
# No certificate file and no API key are needed: Xcode signs in the cloud ("cloud-managed Developer ID").
#
#   DESKLINK_TEAM_ID=XXXXXXXXXX ./notarize.sh      # → var/notary/DeskLink-mac.zip
#
# How it works: build.sh makes a universal ad-hoc build → re-sign with the hardened runtime → wrap it in a
# minimal .xcarchive → `xcodebuild -exportArchive` (method developer-id, destination upload) signs and uploads it
# for notarization → poll `xcodebuild -exportNotarizedApp` until Apple is done (the first one can take 30+ minutes)
# → zip the stapled app.
# Over SSH the login keychain is locked, so the xcodebuild steps run through gui-run.sh.
set -euo pipefail
cd "$(dirname "$0")"
TEAM="${DESKLINK_TEAM_ID:-${DUOINPUT_TEAM_ID:-}}"
TEAM="${TEAM:?set DESKLINK_TEAM_ID to your Apple developer team ID}"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist)"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' Info.plist)"
W="$(cd .. && pwd)/var/notary"
rm -rf "$W"; mkdir -p "$W/DeskLink.xcarchive/Products/Applications"

DESKLINK_SIGN_IDENTITY=- ./build.sh >/dev/null
APP="$W/DeskLink.xcarchive/Products/Applications/DeskLink.app"
cp -R build/DeskLink.app "$APP"
codesign --force --sign - --options runtime --identifier com.viatree.duoinput "$APP"

cat > "$W/DeskLink.xcarchive/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>ApplicationProperties</key><dict>
<key>ApplicationPath</key><string>Applications/DeskLink.app</string>
<key>Architectures</key><array><string>arm64</string><string>x86_64</string></array>
<key>CFBundleIdentifier</key><string>com.viatree.duoinput</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$BUILD</string>
<key>SigningIdentity</key><string>Apple Development</string>
<key>Team</key><string>$TEAM</string>
</dict>
<key>ArchiveVersion</key><integer>2</integer>
<key>CreationDate</key><date>$(date -u +%Y-%m-%dT%H:%M:%SZ)</date>
<key>Name</key><string>DeskLink</string>
<key>SchemeName</key><string>DeskLink</string>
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
run /usr/bin/xcodebuild -exportArchive -archivePath "$W/DeskLink.xcarchive" -exportOptionsPlist "$W/export.plist" \
    -exportPath "$W/upload" -allowProvisioningUpdates | tail -3

for i in $(seq 1 180); do
  rm -rf "$W/notarized"
  if run /usr/bin/xcodebuild -exportNotarizedApp -archivePath "$W/DeskLink.xcarchive" -exportPath "$W/notarized" >/dev/null 2>&1 \
     && [ -d "$W/notarized/DeskLink.app" ]; then break; fi
  echo "waiting for Apple notarization… ($i)"; sleep 60
done
[ -d "$W/notarized/DeskLink.app" ] || { echo "notarization did not finish in 3 hours"; exit 1; }
xcrun stapler validate "$W/notarized/DeskLink.app"
spctl -a -vvv -t exec "$W/notarized/DeskLink.app"
(cd "$W/notarized" && ditto -c -k --keepParent DeskLink.app "$W/DeskLink-mac.zip")
shasum -a 256 "$W/DeskLink-mac.zip"
