#!/bin/bash
# Syncs real Intervals.icu rides into a simulator's Apple Health and checks what landed there
# against Intervals.icu. Needs Config/Secrets.xcconfig. Opens the simulator on the first run,
# to answer iOS's Health permission sheet.
#
# usage: scripts/verify-health.sh [days, default 90]
set -euo pipefail
cd "$(dirname "$0")/.."
days=${1:-90}
sim=relay-verify
app=emtb.Relay
secrets=Config/Secrets.xcconfig
build=${DERIVED_DATA:-build/verify}
secret() { sed -n "s/^$1 *= *//p" "$secrets"; }

# A fresh simulator every time, so nothing is "already in Health".
xcrun simctl delete "$sim" >/dev/null 2>&1 || true
udid=$(xcrun simctl create "$sim" "iPhone 18 Pro")
trap 'xcrun simctl delete "$udid"' EXIT
xcrun simctl bootstatus "$udid" -b >/dev/null

xcodebuild test -quiet -project Relay.xcodeproj -scheme Relay -destination "platform=iOS Simulator,id=$udid" \
  -derivedDataPath "$build" -parallel-testing-enabled NO -collect-test-diagnostics never \
  -only-testing:RelayUITests/HealthAccessTests

SIMCTL_CHILD_INTERVALS_ATHLETE_ID=$(secret INTERVALS_ATHLETE_ID) SIMCTL_CHILD_INTERVALS_API_KEY=$(secret INTERVALS_API_KEY) \
  xcrun simctl launch --console-pty --terminate-running-process "$udid" "$app" \
  -relay-sync-history "$days" -relay-export-health "$((days + 1))"

report="$(xcrun simctl get_app_container "$udid" "$app" data)/Documents/health-report.json"
[ -f "$report" ] || { echo "Relay wrote no report" >&2; exit 1; }
cp "$report" "$build/health-report.json"
python3 scripts/compare_health.py "$build/health-report.json" "$secrets" "$days"
