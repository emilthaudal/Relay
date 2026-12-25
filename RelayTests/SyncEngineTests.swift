//
//  SyncEngineTests.swift
//  RelayTests
//

import Foundation
import HealthKit
import SwiftData
import Testing
@testable import Relay

private actor StubIntervals: WorkoutSource {
    let connectionType: ConnectionType = .intervals
    let isConnected = true
    let lastSkippedFromStrava = 0
    private let workouts: [NormalizedWorkout]
    private var streams: Result<ActivityStreams?, any Error>
    /// Runs inside `fetchStreams`, before it answers.
    private let onFetchStreams: @Sendable () async -> Void

    init(_ workouts: [NormalizedWorkout], streams: Result<ActivityStreams?, any Error>,
         onFetchStreams: @escaping @Sendable () async -> Void = {}) {
        self.workouts = workouts
        self.streams = streams
        self.onFetchStreams = onFetchStreams
    }

    private var listFails = false
    func failList() { listFails = true }
    func answer(_ streams: Result<ActivityStreams?, any Error>) { self.streams = streams }
    func authenticate() {}
    func disconnect() {}
    func fetchWorkouts(since date: Date) throws -> [NormalizedWorkout] {
        if listFails { throw AdapterError.networkError("HTTP 500") }
        return workouts
    }
    func upload(_ workout: NormalizedWorkout) -> String { "" }
    func fetchStreams(activityID: String, startDate: Date) async throws -> ActivityStreams? {
        await onFetchStreams()
        return try streams.get()
    }
}

private actor StubHealth: WorkoutStore {
    enum Write: Equatable { case totals(String), streams(String) }

    let connectionType: ConnectionType = .healthKit
    let isConnected = true
    private(set) var writes: [Write] = []
    private var nearby: Result<[NormalizedWorkout], any Error> = .success([])

    func answerNearby(_ nearby: Result<[NormalizedWorkout], any Error>) { self.nearby = nearby }
    func authenticate() {}
    func disconnect() {}
    func fetchWorkouts(since date: Date) -> [NormalizedWorkout] { [] }
    func earliestReadableWorkoutDate() -> Date? { nil }
    func workouts(startingNear date: Date, tolerance: TimeInterval) throws -> [NormalizedWorkout] { try nearby.get() }
    private(set) var tracesRead: [UUID] = []
    func trace(of workoutID: UUID) -> WorkoutTrace? {
        tracesRead.append(workoutID)
        return tracesRead.count == 1 ? WorkoutTrace(kind: .power, values: [1, 2]) : nil
    }
    func upload(_ workout: NormalizedWorkout) -> String {
        writes.append(.totals(workout.externalID))
        return "hk"
    }
    func uploadWithStreams(_ workout: NormalizedWorkout, streams: ActivityStreams) -> String {
        writes.append(.streams(workout.externalID))
        return "hk"
    }
}

@Suite("SyncEngine")
@MainActor
struct SyncEngineTests {
    private let container: ModelContainer
    private let appState = AppState()
    private let health = StubHealth()
    private let start = Date(timeIntervalSince1970: 1_790_000_000)

    init() throws {
        let schema = Schema([WorkoutRecord.self, SyncRecord.self, AppState.self])
        container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        appState.enabledConnections = [.healthKit, .intervals]
        container.mainContext.insert(appState)
    }

    private func workout(_ sport: SportType = .ride, id: String = "i1", source: ConnectionType = .intervals) -> NormalizedWorkout {
        NormalizedWorkout(externalID: id, source: source, startDate: start, duration: 1800, sportType: sport, name: "Test")
    }

    private var streams: ActivityStreams { ActivityStreams(startDate: start, time: Array(0..<1800)) }

    private func healthState() throws -> SyncState? {
        try container.mainContext.fetch(FetchDescriptor<WorkoutRecord>()).first?
            .syncRecords.first { $0.connection == .healthKit }?.state
    }

    private func sync(_ engine: SyncEngine) async {
        await engine.sync(appState: appState, context: container.mainContext)
    }

    @Test("a workout only Intervals.icu has is written with its streams, also for sports Health outranks", arguments: [SportType.ride, .run, .workout])
    func writesStreams(sport: SportType) async throws {
        await sync(SyncEngine(healthKit: health, intervals: StubIntervals([workout(sport)], streams: .success(streams))))
        #expect(await health.writes == [.streams("i1")])
        #expect(try healthState() == .synced)
    }

    @Test("an activity without streams is written with its totals")
    func writesTotals() async throws {
        await sync(SyncEngine(healthKit: health, intervals: StubIntervals([workout()], streams: .success(nil))))
        #expect(await health.writes == [.totals("i1")])
    }

    @Test("when streams can't be read nothing is written, and the next sync writes them")
    func retriesAfterNetworkFailure() async throws {
        let intervals = StubIntervals([workout()], streams: .failure(AdapterError.networkError("HTTP 500")))
        let engine = SyncEngine(healthKit: health, intervals: intervals)
        await sync(engine)
        #expect(await health.writes.isEmpty)
        #expect(try healthState() == .failed)
        #expect(engine.lastError != nil)

        await intervals.answer(.success(streams))
        await sync(engine)
        #expect(await health.writes == [.streams("i1")])
        #expect(try healthState() == .synced)
    }

    @Test("a failed fetch doesn't count as a sync when nothing is being saved to Health")
    func failedFetchWithoutAutoSync() async throws {
        appState.autoSyncToHealthKit = false
        let intervals = StubIntervals([workout()], streams: .success(nil))
        await intervals.failList()
        let engine = SyncEngine(healthKit: health, intervals: intervals)
        await sync(engine)
        #expect(appState.lastSyncDate == nil)
        #expect(engine.lastError != nil)
    }

    @Test("connecting Health after a sync saves the workouts found before it, however old")
    func connectsHealthLater() async throws {
        appState.enabledConnections = [.intervals]
        await sync(SyncEngine(healthKit: health, intervals: StubIntervals([workout()], streams: .success(streams))))
        #expect(appState.lastSyncDate != nil)
        #expect(await health.writes.isEmpty)

        appState.connect(.healthKit)
        #expect(appState.lastSyncDate == nil)
        // The ride is too old for this sync to fetch it again.
        await sync(SyncEngine(healthKit: health, intervals: StubIntervals([], streams: .success(streams))))
        #expect(await health.writes == [.streams("i1")])
    }

    @Test("a sync during which the connections changed doesn't count as the last one")
    func connectionsChangeDuringSync() async throws {
        let appState = appState
        let intervals = StubIntervals([workout()], streams: .success(nil)) {
            await MainActor.run { _ = appState.enabledConnections.remove(.intervals) }
        }
        await sync(SyncEngine(healthKit: health, intervals: intervals))
        #expect(appState.lastSyncDate == nil)
    }

    @Test("Save now doesn't write a workout another app has saved")
    func saveNowSkipsWhenInHealth() async throws {
        appState.autoSyncToHealthKit = false
        let engine = SyncEngine(healthKit: health, intervals: StubIntervals([workout()], streams: .success(streams)))
        await sync(engine)
        await health.answerNearby(.success([workout(id: "rungap", source: .healthKit)]))
        let record = try #require(try container.mainContext.fetch(FetchDescriptor<WorkoutRecord>()).first)
        await engine.exportWorkout(record: record, to: .healthKit, context: container.mainContext)
        #expect(await health.writes.isEmpty)
        #expect(try healthState() == .synced)
    }

    @Test("progress doesn't count a failed workout as saved")
    func progressCountsFailures() async throws {
        let intervals = StubIntervals([workout()], streams: .failure(AdapterError.networkError("HTTP 500")))
        var last: SyncEngine.SyncProgress?
        await SyncEngine(healthKit: health, intervals: intervals)
            .syncHistorical(appState: appState, context: container.mainContext, days: 30) { last = $0 }
        #expect(last == .init(saved: 0, failed: 1, total: 1))
    }

    @Test("curves are read once, newest first, and only for workouts in Health")
    func traces() async throws {
        let context = container.mainContext
        let ids = [UUID(), UUID()]
        for (day, id) in [ids[0].uuidString, ids[1].uuidString, ""].enumerated() {
            let record = WorkoutRecord(startDate: start.addingTimeInterval(Double(day) * 86400), duration: 60, sportType: .ride, name: "Test")
            context.insert(record)
            let sync = SyncRecord(connection: .healthKit, externalID: id, state: id.isEmpty ? .pending : .source)
            sync.workout = record
            context.insert(sync)
        }
        let engine = SyncEngine(healthKit: health, intervals: StubIntervals([], streams: .success(nil)))
        await engine.loadTraces(context: context)
        await engine.loadTraces(context: context)
        #expect(await health.tracesRead == [ids[1], ids[0]])
        let records = try context.fetch(FetchDescriptor<WorkoutRecord>(sortBy: [SortDescriptor(\.startDate)]))
        #expect(records.map(\.trace?.values) == [nil, [1, 2], nil])
    }

    @Test("a workout left uploading when iOS ended the app is picked up again")
    func resumesInterruptedUpload() async throws {
        let engine = SyncEngine(healthKit: health, intervals: StubIntervals([workout()], streams: .success(streams)))
        var known: [String: WorkoutRecord] = [:]
        engine.upsert(cluster: [workout()], appState: appState, into: container.mainContext, known: &known)
        let record = try #require(try container.mainContext.fetch(FetchDescriptor<WorkoutRecord>()).first)
        record.syncRecords.first { $0.connection == .healthKit }?.state = .uploading
        await sync(engine)
        #expect(await health.writes == [.streams("i1")])
    }

    @Test("a sync cancelled while reading streams writes nothing and leaves the workout pending")
    func cancelledMidFetch() async throws {
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let intervals = StubIntervals([workout()], streams: .success(nil)) {
            startedContinuation.yield()
            try? await Task.sleep(for: .seconds(30))
        }
        let engine = SyncEngine(healthKit: health, intervals: intervals)
        let task = Task { await sync(engine) }
        for await _ in started { break }
        task.cancel()
        await task.value
        #expect(await health.writes.isEmpty)
        #expect(try healthState() == .pending)
        #expect(engine.lastError == nil)
    }

    @Test("a phone locked mid-sync leaves the workout pending and doesn't count as a finished sync")
    func lockedMidSync() async throws {
        await health.answerNearby(.failure(HKError(.errorDatabaseInaccessible)))
        await sync(SyncEngine(healthKit: health, intervals: StubIntervals([workout()], streams: .success(streams))))
        #expect(await health.writes.isEmpty)
        #expect(try healthState() == .pending)
        #expect(appState.lastSyncDate == nil)
    }

    @Test("a workout another app saved while it was queued isn't written twice")
    func skipsWhenAlreadyInHealth() async throws {
        await health.answerNearby(.success([workout(id: "rungap", source: .healthKit)]))
        await sync(SyncEngine(healthKit: health, intervals: StubIntervals([workout()], streams: .success(streams))))
        #expect(await health.writes.isEmpty)
        #expect(try healthState() == .synced)
    }
}
