#!/bin/bash
# Builds Relay and installs it on a paired iPhone over Wi-Fi or USB. With a free Apple account the
# app stops opening 7 days after it was signed; run this again before then. Data and Health access stay.
#
# usage: scripts/install-iphone.sh <device name or identifier>   (see: xcrun devicectl list devices)
set -euo pipefail
cd "$(dirname "$0")/.."
device=${1:?usage: scripts/install-iphone.sh <device name or identifier>}
build=${DERIVED_DATA:-build/iphone}
xcodebuild build -quiet -project Relay.xcodeproj -scheme Relay -configuration Debug \
  -destination "generic/platform=iOS" -derivedDataPath "$build" -allowProvisioningUpdates
app="$build/Build/Products/Debug-iphoneos/Relay.app"
security cms -D -i "$app/embedded.mobileprovision" 2>/dev/null | plutil -extract ExpirationDate raw - | sed 's/^/Signed until /'
xcrun devicectl device install app --device "$device" "$app"
