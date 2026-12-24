#!/bin/sh
# Times the hot paths (RelayTests/Benchmarks.swift) with optimisation on.
# Usage: scripts/benchmark.sh [destination]
cd "$(dirname "$0")/.." || exit 1
TEST_RUNNER_RELAY_BENCH=1 xcodebuild test -project Relay.xcodeproj -scheme Relay \
  -destination "${1:-platform=iOS Simulator,name=iPhone 18 Pro}" -derivedDataPath build/benchmark \
  -only-testing:RelayTests/Benchmarks -parallel-testing-enabled NO SWIFT_OPTIMIZATION_LEVEL=-O ENABLE_TESTABILITY=YES \
  | grep -E "^BENCH|error:|TEST FAILED"
