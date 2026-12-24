# Relay

Relay is an iPhone app that copies your Intervals.icu workouts into Apple Health with their full detail: per-second heart rate, power, cadence and speed, distance, active energy, laps and the GPS route. It skips workouts Health already has, whichever app wrote them.

## Connections

| Platform | Auth | Direction |
|---|---|---|
| Intervals.icu | Athlete ID + API key, stored in the Keychain | Read |
| Apple Health | HealthKit permissions | Read (to avoid duplicates) and write |

Karoo and Zwift rides reach Relay through Intervals.icu. Connect them to Intervals.icu directly: activities Intervals.icu imported from Strava are withheld by its API, and Relay skips them and says how many it skipped.

## Requirements

- iPhone on iOS 27+
- Xcode 27+
- An Apple Developer account (the free tier works for device builds; TestFlight needs the paid program)

## Getting Started

```sh
git clone https://github.com/emilthaudal/Relay.git
cd Relay
open Relay.xcodeproj
```

`-relay-demo 40` as a launch argument opens Relay with made-up workouts. [DESIGN.md](DESIGN.md) describes how it should look.

Select any iPhone simulator, press **Cmd+R**. The app opens with its setup.

### Intervals.icu setup

In the app: Settings → Intervals.icu → Connect, then enter your athlete ID and API key (intervals.icu → Settings → Developer).

### Checking what ends up in Health

```sh
cp Config/Secrets.xcconfig.template Config/Secrets.xcconfig   # once, then fill it in
scripts/verify-health.sh 365
```

This syncs a year of your real rides into a new simulator's Apple Health, reads them back, and compares each one with Intervals.icu: points and averages per data type, distance, energy, duration and route. It takes about 5 minutes and opens the simulator to answer the Health permission sheet. The credentials are passed at launch and never built into the app.

### Installing on an iPhone without a paid account

```sh
scripts/install-iphone.sh "My iPhone"
```

With a free account the app stops opening after 7 days. Run the script again before then.

### Comparing with RunGap or another app

Debug builds have Settings → Developer → Health Inspector. Pick a day, select the copies of one activity written by different apps (for example Relay and RunGap), and compare what Health holds for each:
- points, spacing, sum or mean, and min–max per data type,
- laps, route points, metadata and workout statistics.
Values that differ are highlighted. **Export JSON** shares the full report.

Use a test device, or delete one copy between runs: Relay skips a workout that's already in Health.

### Background sync

Relay syncs when opened (if the last sync is more than 15 minutes old) and in the background through `BGAppRefreshTask` (`emtb.Relay.refresh`, declared in `Config/Relay-Info.plist`). iOS decides when background refresh runs. While the phone is locked iOS closes Apple Health, so Relay asks to be woken again 10 minutes later.

A workout whose data couldn't be read, or whose sync was cut short, isn't saved half-finished. It stays queued and the next sync tries again.

**Sync Historical Workouts** runs as a `BGContinuedProcessingTask` (`emtb.Relay.historical.<uuid>`, permitted as `emtb.Relay.historical.*`). It keeps running after you leave the app, and iOS shows its progress as a Live Activity. If iOS won't start the task right away, the sync runs in the app instead. To trigger it from the debugger, pause the app and run:

```
e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateLaunchForTaskWithIdentifier:@"emtb.Relay.refresh"]
```

## Architecture

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for a full technical walkthrough.

**Quick overview:**

```
ConnectionAdapter (protocol)
    ├── HealthKitAdapter — reads Health workouts; writes workouts with HealthKitSeries
    └── IntervalsAdapter — reads activities and per-second streams

SyncEngine
    ├── WorkoutMatcher   — clusters overlapping workouts across sources
    ├── WorkoutMerger    — merges fields using source priority rules
    └── SourcePriority   — per-sport-type priority ordering

SwiftData models
    ├── AppState         — singleton, onboarding flag, source priorities
    ├── WorkoutRecord    — persisted canonical workout
    └── SyncRecord       — sync state per connection per workout
```

## Project Structure

```
Relay/
├── Models/              SwiftData models (AppState, WorkoutRecord, SyncRecord, …)
├── Connections/         ConnectionAdapter protocol + one file per platform
├── Engine/              SyncEngine, WorkoutMatcher, WorkoutMerger, SourcePriority
├── Background/          BGAppRefreshTask registration and handler
├── Debug/               Health Inspector and launch-argument autopilot (Debug builds only)
└── Views/
    ├── Main/            WorkoutListView, WorkoutDetailView
    ├── Onboarding/      OnboardingView, three steps on one screen
    └── Settings/        SettingsView, ConnectionsSettingsView, SourcePrioritySettingsView
```

## CI / CD

A GitHub Actions workflow runs the unit tests on every push and pull request to `main`.

To run tests locally:

```sh
xcodebuild test \
  -project Relay.xcodeproj \
  -scheme Relay \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -only-testing:RelayTests
```

The fuzz tests (`RelayTests/FuzzTests.swift`) use fixed seeds; prefix the command with `TEST_RUNNER_RELAY_FUZZ_ITERATIONS=100000` and add `-only-testing:RelayTests/FuzzTests` for a longer run. `scripts/benchmark.sh` times the hot paths with optimisation on.

`RelayUITests` only answers the Health permission sheet for `scripts/verify-health.sh`, hence `-only-testing`.

## Known Limitations

- Relay writes only to Apple Health. Intervals.icu is read-only.
- Health has no type for elevation over time, torque or pedal smoothness. Altitude goes into the GPS route, and the total climb into the workout's metadata; indoor rides have no route, so only the total climb is kept.
- Swim strokes aren't written yet. Compare with the Health Inspector to see what other apps write.
- With limited Health access (iOS 27), workouts before the user's chosen date stay pending: Relay can't see older Health workouts, so it can't rule out duplicates.

## What Relay writes per workout

| From Intervals.icu | To Apple Health |
|---|---|
| heartrate, watts, velocity_smooth | heart rate, cycling or running power, cycling or running speed (one sample per point) |
| cadence | cycling cadence for rides; steps (2 × cadence) for runs, walks and hikes |
| stance_time, vertical_oscillation, step_length | ground contact time, vertical oscillation, stride length (runs) |
| distance, calories | distance and active energy, in 10-point buckets |
| latlng, altitude | GPS route (outdoor only) |
| temp | weather temperature, the average (outdoor only) |
| laps (`icu_intervals`) | lap events |
| gaps of 10 s or more in `time` | pauses, which Health leaves out of the duration |

## Issue Tracking

Issues are tracked in Linear under the **Relay V1** initiative.
