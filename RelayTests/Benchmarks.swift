//
//  Benchmarks.swift
//  RelayTests
//
//  Times the hot paths on made-up data. Skipped in a normal test run; run with scripts/benchmark.sh.
//

import Foundation
import SwiftData
import Testing
@testable import Relay

@Suite("Benchmarks", .serialized, .enabled(if: ProcessInfo.processInfo.environment["RELAY_BENCH"] != nil))
@MainActor
struct Benchmarks {
    private let start = Date(timeIntervalSince1970: 1_790_000_000)

    /// Prints the median, fastest and slowest of 15 runs, after one to warm up.
    private func measure(_ name: String, _ body: () async throws -> Void) async rethrows {
        var times: [Double] = []
        for run in 0...15 {
            let began = ContinuousClock.now
            try await body()
            if run > 0 { times.append((ContinuousClock.now - began) / .milliseconds(1)) }
        }
        times.sort()
        print(String(format: "BENCH %@: median %.2f ms (min %.2f, max %.2f)", name, times[times.count / 2], times[0], times[times.count - 1]))
    }

    /// A five-hour ride at 1 Hz with every channel and two pauses, as Intervals.icu sends it.
    private var rideJSON: Data {
        let time = (0..<18_000).map { $0 < 6000 ? $0 : $0 < 12_000 ? $0 + 300 : $0 + 900 }
        func stream(_ type: String, _ value: (Int) -> Double) -> String {
            #"{"type":"\#(type)","data":[\#(time.indices.map { String(value($0)) }.joined(separator: ","))]}"#
        }
        let latlng = #"{"type":"latlng","data":[\#(time.indices.map { String(55 + Double($0) / 1e5) }.joined(separator: ","))],"#
            + #""data2":[\#(time.indices.map { String(12 + Double($0) / 1e5) }.joined(separator: ","))]}"#
        let items = [
            #"{"type":"time","data":[\#(time.map(String.init).joined(separator: ","))]}"#,
            stream("heartrate") { Double(130 + $0 % 40) }, stream("watts") { Double(180 + $0 % 90) },
            stream("cadence") { Double(80 + $0 % 15) }, stream("velocity_smooth") { 8 + Double($0 % 30) / 10 },
            stream("altitude") { 20 + Double($0 % 500) / 10 }, stream("distance") { Double($0) * 8.3 },
            stream("temp") { Double(12 + $0 % 5) }, latlng,
        ]
        return Data("[\(items.joined(separator: ","))]".utf8)
    }

    @Test("streams to samples")
    func streams() async throws {
        let data = rideJSON
        try await measure("parse streams, 5 h") { _ = try IntervalsAdapter.parseStreams(data, startDate: start) }
        let streams = try #require(try IntervalsAdapter.parseStreams(data, startDate: start))
        let workout = NormalizedWorkout(externalID: "i1", source: .intervals, startDate: start, duration: 18_900,
                                        sportType: .ride, name: "Test", calories: 3000)
        let series = HealthKitSeries(streams: streams, workout: workout, workoutEnd: start.addingTimeInterval(18_900))
        await measure("samples, events and route, 5 h") {
            _ = (series.samples(), series.pauseEvents(), series.locations(), series.metadata())
        }
    }

    @Test("activity list")
    func activities() async throws {
        let one = #"{"id":"i%d","name":"Ride","type":"Ride","source":"GARMIN_CONNECT","elapsed_time":3600,"distance":30000,"#
            + #""start_date":"2026-10-01T06:00:00Z","start_date_local":"2026-10-01T08:00:00","average_heartrate":140,"calories":700}"#
        let data = Data("[\((0..<2000).map { String(format: one, $0) }.joined(separator: ","))]".utf8)
        let zone = TimeZone(identifier: "Europe/Copenhagen")
        try await measure("decode and convert 2000 activities") {
            _ = try JSONDecoder().decode([IntervalsActivity].self, from: data).compactMap { $0.toNormalized(athleteTimeZone: zone) }
        }
    }

    /// `count` rides, each seen by both Health and Intervals.icu, a day apart.
    private func pairs(_ count: Int) -> [NormalizedWorkout] {
        [ConnectionType.healthKit, .intervals].flatMap { source in
            (0..<count).map {
                NormalizedWorkout(externalID: "\(source.rawValue)-\($0)", source: source,
                                  startDate: start.addingTimeInterval(Double(-$0) * 86_400), duration: 3600,
                                  sportType: source == .intervals && $0.isMultiple(of: 2) ? .virtualRide : .ride, name: "Ride")
            }
        }
    }

    @Test("matching")
    func matching() async {
        for count in [50, 1000] {
            let workouts = pairs(count)
            await measure("cluster \(2 * count) workouts") { _ = WorkoutMatcher.cluster(workouts) }
        }
    }

    @Test("a sync with nothing new")
    func resync() async throws {
        let schema = Schema([WorkoutRecord.self, SyncRecord.self, AppState.self])
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        let appState = AppState()
        appState.enabledConnections = [.healthKit, .intervals]
        appState.autoSyncToHealthKit = false
        container.mainContext.insert(appState)
        let all = pairs(1000)
        let health = BenchHealth(), intervals = BenchIntervals()
        let engine = SyncEngine(healthKit: health, intervals: intervals)
        await health.set(all.filter { $0.source == .healthKit })
        await intervals.set(all.filter { $0.source == .intervals })
        await engine.sync(appState: appState, context: container.mainContext)
        // The app-open sync: the last few days again, over a long history.
        await health.set(Array(all.filter { $0.source == .healthKit }.prefix(3)))
        await intervals.set(Array(all.filter { $0.source == .intervals }.prefix(3)))
        await measure("sync 3 known workouts into 1000 records") {
            await engine.sync(appState: appState, context: container.mainContext)
        }
    }
}

private actor BenchIntervals: WorkoutSource {
    let connectionType: ConnectionType = .intervals
    let isConnected = true
    let lastSkippedFromStrava = 0
    private var workouts: [NormalizedWorkout] = []
    func set(_ workouts: [NormalizedWorkout]) { self.workouts = workouts }
    func authenticate() {}
    func disconnect() {}
    func upload(_ workout: NormalizedWorkout) -> String { "" }
    func fetchWorkouts(since date: Date) -> [NormalizedWorkout] { workouts }
    func fetchStreams(activityID: String, startDate: Date) -> ActivityStreams? { nil }
}

private actor BenchHealth: WorkoutStore {
    let connectionType: ConnectionType = .healthKit
    let isConnected = true
    private var workouts: [NormalizedWorkout] = []
    func set(_ workouts: [NormalizedWorkout]) { self.workouts = workouts }
    func authenticate() {}
    func disconnect() {}
    func upload(_ workout: NormalizedWorkout) -> String { "" }
    func fetchWorkouts(since date: Date) -> [NormalizedWorkout] { workouts }
    func earliestReadableWorkoutDate() -> Date? { nil }
    func workouts(startingNear date: Date, tolerance: TimeInterval) -> [NormalizedWorkout] { [] }
    func uploadWithStreams(_ workout: NormalizedWorkout, streams: ActivityStreams) -> String { "" }
    func trace(of workoutID: UUID) -> WorkoutTrace? { nil }
}
