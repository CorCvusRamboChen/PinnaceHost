#!/bin/sh
# Builds a Developer ID signed, notarized PinnaceHost DMG into .build/, for Macs that aren't in a development profile.
# The Developer ID profile isn't bound to devices, so iCloud works on any Mac, in CloudKit's Production environment:
# deploy the container's schema to Production first, and pair it with phone builds from TestFlight or the App Store.
# Signing and notarizing go through the team account signed in to Xcode, as Organizer's Direct Distribution does.
# Run from anywhere: scripts/package.sh
set -eu
cd "$(dirname "$0")/.."

# xcode-select may point at the Command Line Tools, which can't build an app.
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
archive="$work/PinnaceHost.xcarchive"

Core/ffi/build-apple.sh
# Apple silicon only: the Rust core is built for aarch64-apple-darwin alone.
xcodebuild -project PinnaceHost.xcodeproj -scheme PinnaceHost -configuration Release \
  -destination 'generic/platform=macOS' -archivePath "$archive" -allowProvisioningUpdates -quiet ARCHS=arm64 archive

cat > "$work/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>developer-id</string>
  <key>destination</key><string>upload</string>
  <key>signingStyle</key><string>automatic</string>
  <key>iCloudContainerEnvironment</key><string>Production</string>
</dict>
</plist>
EOF
xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist "$work/ExportOptions.plist" \
  -exportPath "$work/upload" -allowProvisioningUpdates -quiet

# The notarized app can be exported, stapled, only once Apple has accepted it; until then the export fails. A rejected
# one never succeeds: after 15 minutes, show why, which Organizer's Archives list also does.
tries=0
until xcodebuild -exportNotarizedApp -archivePath "$archive" -exportPath "$work/stage" >"$work/notarized.log" 2>&1; do
  tries=$((tries + 1))
  if [ $tries -ge 60 ]; then grep -v '\[MT\]' "$work/notarized.log" >&2; exit 1; fi
  echo "Waiting for notarization…"
  sleep 15
done

# The app inside carries the stapled ticket Gatekeeper checks, so the image itself isn't signed or notarized.
version=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$work/stage/PinnaceHost.app/Contents/Info.plist")
dmg=".build/PinnaceHost-$version.dmg"
ln -s /Applications "$work/stage/Applications"
mkdir -p .build
rm -f "$dmg"
hdiutil create -volname PinnaceHost -srcfolder "$work/stage" -fs APFS -format UDZO "$dmg" >/dev/null
echo "Built $dmg."
