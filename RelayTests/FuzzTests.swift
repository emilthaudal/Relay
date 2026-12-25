//
//  FuzzTests.swift
//  RelayTests
//
//  Seeded property tests. A failure names its seed. For a longer run:
//  TEST_RUNNER_RELAY_FUZZ_ITERATIONS=100000 xcodebuild test ... -only-testing:RelayTests/FuzzTests
//

import CoreLocation
import Foundation
import HealthKit
import SwiftData
import Testing
@testable import Relay

/// SplitMix64: the same numbers for the same seed on every run.
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64

    init(_ seed: Int) { state = UInt64(seed) }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &self) }
    mutating func chance(_ percent: Int) -> Bool { int(1...100) <= percent }
    mutating func pick<T>(_ values: [T]) -> T { values[int(0...values.count - 1)] }
}

@Suite("Fuzz", .serialized)
struct FuzzTests {

    private static let iterations = ProcessInfo.processInfo.environment["RELAY_FUZZ_ITERATIONS"].flatMap(Int.init)
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    // MARK: - Streams

    private static func number(_ r: inout SeededRandom) -> String {
        if r.chance(10) { return "null" }
        if r.chance(3) { return r.pick(["1e300", "-1e300", "9.3e18", "-1", "0", "1e-300", "2147483648"]) }
        return r.chance(50) ? String(r.int(-20...400)) : String(Double(r.int(-200_000...2_000_000)) / 1000)
    }

    private static func timeAxis(_ r: inout SeededRandom) -> [String] {
        // Health refuses a sample longer than four days and raises, so the axis stays shorter than that.
        var now = r.chance(90) ? 0 : r.int(-5...50)
        let spacing = r.pick([1, 1, 1, 2, 10])
        return (0..<r.int(0...120)).map { _ in
            if r.chance(2) { return r.pick(["null", "1e300", "-1e300", "9.3e18", "-7", "0", "86400"]) }
            if r.chance(3) { now -= r.int(1...30) }
            else if r.chance(3) { now += r.int(10...2000) }
            else if !r.chance(3) { now += spacing }
            return String(now)
        }
    }

    private static func streamsJSON(_ r: inout SeededRandom) -> String {
        let time = timeAxis(&r)
        var items = [#"{"type":"time","data":[\#(time.joined(separator: ","))]}"#]
        let channels = ["heartrate", "watts", "cadence", "velocity_smooth", "altitude", "distance", "latlng",
                        "temp", "stance_time", "vertical_oscillation", "step_length"]
        for channel in channels where r.chance(60) {
            let length = r.chance(80) ? time.count : r.int(0...150)
            func values() -> String { (0..<length).map { _ in number(&r) }.joined(separator: ",") }
            var item = #"{"type":"\#(channel)","data":[\#(values())]"#
            if channel == "latlng", r.chance(90) { item += #","data2":[\#(values())]"# }
            if r.chance(5) { item += #","allNull":true"# }
            items.append(item + "}")
        }
        items.shuffle(using: &r)
        return "[\(items.joined(separator: ","))]"
    }

    @Test("any stream response parses and converts to ordered samples inside the workout")
    func streams() throws {
        for seed in 0..<(Self.iterations ?? 400) {
            var r = SeededRandom(seed)
            let json = Self.streamsJSON(&r)
            guard var streams = try IntervalsAdapter.parseStreams(Data(json.utf8), startDate: start) else { continue }
            try #require(zip(streams.time, streams.time.dropFirst()).allSatisfy(<), "time goes backwards, seed \(seed)")
            try #require(streams.time.first ?? 0 >= 0, "sample before the start, seed \(seed)")

            streams.laps = (0..<r.int(0...4)).map { _ in
                let lapStart = r.int(0...3000)
                return ActivityStreams.Lap(start: lapStart, end: lapStart + r.int(-10...600))
            }
            let duration = r.chance(80) ? (streams.time.last ?? 0) + r.int(0...5) : r.int(0...4000)
            let calories = r.chance(70) ? r.int(0...5000) : nil
            let workout = NormalizedWorkout(externalID: "i1", source: .intervals, startDate: start,
                                            duration: TimeInterval(duration), sportType: r.pick(SportType.allCases),
                                            name: "Fuzz", isTrainer: r.chance(30),
                                            distance: r.chance(50) ? Double(r.int(-10...100_000)) : nil, calories: calories)
            let end = start.addingTimeInterval(TimeInterval(duration))
            let series = HealthKitSeries(streams: streams, workout: workout, workoutEnd: end)

            var lastEnd: [HKQuantityType: Date] = [:]
            var energy = 0.0
            for case let sample as HKQuantitySample in series.samples() {
                // A workout that lasted no time keeps its total distance, in a sample that lasts none either.
                try #require(sample.startDate >= start && sample.endDate <= end && (sample.endDate > sample.startDate || duration == 0),
                             "sample outside the workout, seed \(seed)")
                try #require(sample.startDate >= lastEnd[sample.quantityType] ?? start, "samples overlap, seed \(seed)")
                lastEnd[sample.quantityType] = sample.endDate
                if sample.quantityType == HKQuantityType(.activeEnergyBurned) {
                    energy += sample.quantity.doubleValue(for: .kilocalorie())
                }
            }
            try #require(energy <= Double(calories ?? 0) + 0.001, "more energy than the total, seed \(seed)")

            let pauses = series.pauseEvents()
            try #require(pauses.map(\.type) == pauses.indices.map { $0.isMultiple(of: 2) ? .pause : .resume }, "seed \(seed)")
            let pauseDates = pauses.map(\.dateInterval.start)
            try #require(pauseDates == pauseDates.sorted(), "pauses out of order, seed \(seed)")
            try #require(series.lapEvents().allSatisfy { $0.dateInterval.end <= end }, "seed \(seed)")
            let route = series.locations().map(\.timestamp)
            try #require(zip(route, route.dropFirst()).allSatisfy(<), "route goes back in time, seed \(seed)")
            _ = series.metadata()
        }
    }

    // MARK: - Activities

    private static func activityJSON(_ r: inout SeededRandom) -> String {
        var fields = [#""id":"i\#(r.int(0...999))""#]
        func add(_ name: String, _ values: [String]) {
            if r.chance(70) { fields.append("\"\(name)\":\(r.pick(values))") }
        }
        add("name", [#""Ride""#, #""""#, #""Løbetur 🏃""#, "null"])
        add("type", [#""Ride""#, #""VirtualRun""#, #""GravelRide""#, #""Kitesurf""#, #""""#, "null"])
        add("source", [#""STRAVA""#, #""ZWIFT""#, "null"])
        add("device_name", [#""Watch7,1""#, #""Karoo""#, #""""#])
        add("_note", [#""withheld""#, "null"])
        let dates = [#""2026-10-25T00:30:00Z""#, #""2026-03-29T01:00:00+01:00""#, #""2026-01-01T10:00:00.5Z""#,
                     #""0000-00-00T00:00:00Z""#, #""yesterday""#, #""""#, "null"]
        add("start_date", dates)
        add("start_date_local", dates + [#""2026-10-25T02:30:00""#, #""9999-12-31T23:59:59""#])
        add("elapsed_time", ["0", "-5", "3600", "9223372036854775807", "null"])
        add("trainer", ["true", "false", "null"])
        for name in ["distance", "total_elevation_gain", "average_heartrate", "max_heartrate", "icu_average_watts",
                     "max_watts", "icu_weighted_avg_watts", "average_cadence", "average_speed", "max_speed",
                     "calories", "icu_joules"] {
            add(name, ["0", "-1", "250.5", "1e300", "-1e300", "9.3e18", "null"])
        }
        return "{\(fields.joined(separator: ","))}"
    }

    @Test("any activity list decodes and converts")
    func activities() throws {
        let zones = [nil, TimeZone(identifier: "Europe/Copenhagen"), TimeZone(identifier: "Australia/Lord_Howe")]
        for seed in 0..<(Self.iterations ?? 1000) {
            var r = SeededRandom(seed)
            let json = "[\(Self.activityJSON(&r))]"
            let activity = try #require(try JSONDecoder().decode([IntervalsActivity].self, from: Data(json.utf8)).first)
            let workout = activity.toNormalized(athleteTimeZone: r.pick(zones))
            if activity.isStravaStub { #expect(workout == nil, "seed \(seed)") }
            // The adapter reuses its date formatters; a new one must read the same start.
            if let workout {
                #expect(workout.startDate == activity.start_date.flatMap(ISO8601DateFormatter().date), "seed \(seed)")
            }
        }
    }

    // MARK: - Matching and merging

    private func randomWorkouts(_ r: inout SeededRandom) -> [NormalizedWorkout] {
        let spread = r.pick([600, 4000, 100_000])
        return (0..<r.int(0...60)).map { index in
            NormalizedWorkout(externalID: "\(index)", source: r.pick([.healthKit, .intervals]),
                              startDate: start.addingTimeInterval(TimeInterval(r.int(0...spread) / 10 * 10)),
                              duration: TimeInterval(r.pick([0, 60, 600, 3600, 20_000])),
                              sportType: r.pick([.ride, .virtualRide, .mountainBike, .run, .trailRun, .swim, .walk, .other]),
                              name: "", distance: r.chance(50) ? Double(index) : nil)
        }
    }

    /// The definition of clustering: each workout not yet taken seeds a cluster of those that match it.
    private func referenceClusters(_ workouts: [NormalizedWorkout]) -> [[String]] {
        var remaining = workouts
        var clusters: [[String]] = []
        while !remaining.isEmpty {
            let seed = remaining.removeFirst()
            clusters.append([seed.externalID] + remaining.filter { WorkoutMatcher.matches(seed, $0) }.map(\.externalID))
            remaining.removeAll { WorkoutMatcher.matches(seed, $0) }
        }
        return clusters
    }

    @Test("clusters hold every workout once, in seed order, and merging keeps every metric")
    func matching() {
        for seed in 0..<(Self.iterations ?? 500) {
            var r = SeededRandom(seed)
            let workouts = randomWorkouts(&r)
            let clusters = WorkoutMatcher.cluster(workouts)
            #expect(clusters.map { $0.map(\.externalID) } == referenceClusters(workouts), "seed \(seed)")
            for cluster in clusters {
                let merged = WorkoutMerger.merge(cluster, orderedSources: [.intervals, .healthKit])
                #expect((merged.distance != nil) == cluster.contains { $0.distance != nil }, "seed \(seed)")
            }
        }
    }

    // MARK: - Sync

    @Test("through failures, lock-outs and reorderings no workout is written twice or lost")
    @MainActor
    func syncing() async throws {
        let schema = Schema([WorkoutRecord.self, SyncRecord.self, AppState.self])
        for seed in 0..<(Self.iterations.map { $0 / 100 } ?? 30) {
            var r = SeededRandom(seed)
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
            let appState = AppState()
            appState.enabledConnections = [.healthKit, .intervals]
            container.mainContext.insert(appState)

            // Workouts an hour or more apart, some recorded twice (a head unit and a trainer app).
            var all: [NormalizedWorkout] = []
            for slot in 0..<r.int(1...6) {
                let begin = Date().addingTimeInterval(TimeInterval(-(slot + 1) * 7200))
                let sport = r.pick([SportType.ride, .run, .walk])
                for copy in 0..<(r.chance(25) ? 2 : 1) {
                    all.append(NormalizedWorkout(externalID: "i\(slot)-\(copy)", source: .intervals,
                                                 startDate: begin.addingTimeInterval(TimeInterval(copy * 30)),
                                                 duration: 1800, sportType: sport, name: "Fuzz"))
                }
            }

            let health = FakeHealth()
            let intervals = FakeIntervals()
            var engine = SyncEngine(healthKit: health, intervals: intervals)
            for step in 0..<r.int(1...8) {
                let listFails = r.chance(20)
                await intervals.set(all.filter { _ in r.chance(70) }.shuffled(using: &r), listFails: listFails,
                                    streamsFail: r.chance(20))
                await health.set(locked: r.chance(10), listFails: r.chance(10))
                appState.autoSyncToHealthKit = r.chance(80)
                if r.chance(20) { engine = SyncEngine(healthKit: health, intervals: intervals) }
                let before = appState.lastSyncDate
                await engine.sync(appState: appState, context: container.mainContext)
                if listFails {
                    #expect(appState.lastSyncDate == before && engine.lastError != nil,
                            "a failed fetch counted as a sync, seed \(seed) step \(step)")
                }
            }

            await intervals.set(all, listFails: false, streamsFail: false)
            await health.set(locked: false, listFails: false)
            appState.autoSyncToHealthKit = true
            await engine.sync(appState: appState, context: container.mainContext)

            let written = await health.written
            #expect(Set(written.map(\.externalID)).count == written.count, "written twice, seed \(seed)")
            for (index, workout) in written.enumerated() {
                #expect(!written.dropFirst(index + 1).contains { WorkoutMatcher.matches(workout, $0) },
                        "two copies in Health, seed \(seed)")
            }
            for workout in all {
                #expect(written.contains { WorkoutMatcher.matches(workout, $0) }, "\(workout.externalID) lost, seed \(seed)")
            }
        }
    }
}

private actor FakeIntervals: WorkoutSource {
    let connectionType: ConnectionType = .intervals
    let isConnected = true
    let lastSkippedFromStrava = 0
    private var workouts: [NormalizedWorkout] = []
    private var listFails = false
    private var streamsFail = false

    func set(_ workouts: [NormalizedWorkout], listFails: Bool, streamsFail: Bool) {
        (self.workouts, self.listFails, self.streamsFail) = (workouts, listFails, streamsFail)
    }
    func authenticate() {}
    func disconnect() {}
    func upload(_ workout: NormalizedWorkout) -> String { "" }
    func fetchWorkouts(since date: Date) throws -> [NormalizedWorkout] {
        if listFails { throw AdapterError.networkError("HTTP 500") }
        return workouts.filter { $0.startDate >= date }
    }
    func fetchStreams(activityID: String, startDate: Date) throws -> ActivityStreams? {
        if streamsFail { throw AdapterError.networkError("HTTP 500") }
        return nil
    }
}

private actor FakeHealth: WorkoutStore {
    let connectionType: ConnectionType = .healthKit
    let isConnected = true
    private(set) var written: [NormalizedWorkout] = []
    private var locked = false
    private var listFails = false

    func set(locked: Bool, listFails: Bool) { (self.locked, self.listFails) = (locked, listFails) }
    func authenticate() {}
    func disconnect() {}
    func earliestReadableWorkoutDate() -> Date? { nil }
    func trace(of workoutID: UUID) -> WorkoutTrace? { nil }
    func fetchWorkouts(since date: Date) throws -> [NormalizedWorkout] {
        if listFails { throw AdapterError.networkError("no Health") }
        return written.filter { $0.startDate >= date }.map {
            NormalizedWorkout(externalID: "hk-\($0.externalID)", source: .healthKit, startDate: $0.startDate,
                              duration: $0.duration, sportType: $0.sportType, name: $0.name)
        }
    }
    func workouts(startingNear date: Date, tolerance: TimeInterval) throws -> [NormalizedWorkout] {
        if locked { throw HKError(.errorDatabaseInaccessible) }
        return written.filter { abs($0.startDate.timeIntervalSince(date)) <= tolerance }
    }
    func upload(_ workout: NormalizedWorkout) -> String {
        written.append(workout)
        return "hk-\(workout.externalID)"
    }
    func uploadWithStreams(_ workout: NormalizedWorkout, streams: ActivityStreams) -> String { upload(workout) }
}
