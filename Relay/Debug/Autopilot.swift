//
//  Autopilot.swift
//  Relay
//
//  Debug builds only. Runs Relay from launch arguments, so a script can check what ends up
//  in Apple Health without anyone tapping through the app (see scripts/verify-health.sh):
//
//    -relay-health-access         ask for Health access
//    -relay-sync-history <days>   sync that many days
//    -relay-dry-run               with the above: read Health and Intervals.icu for real, but
//                                 only list what would be written
//    -relay-export-health <days>  write what Health holds, from every app, to
//                                 Documents/health-report.json
//
//  INTERVALS_ATHLETE_ID and INTERVALS_API_KEY in the environment sign in to Intervals.icu.
//

#if DEBUG
import Foundation
import SwiftData
import UIKit

enum Autopilot {
    static let reportURL = URL.documentsDirectory.appending(path: "health-report.json")

    /// Turns off Relay's own syncing, so an export never changes what's in Health.
    static let isActive = ProcessInfo.processInfo.arguments.contains { $0.hasPrefix("-relay-") }

    static func run(appState: AppState, context: ModelContext) async {
        let arguments = UserDefaults.standard
        let syncDays = arguments.integer(forKey: "relay-sync-history")
        let exportDays = arguments.integer(forKey: "relay-export-health")
        // Health closes when the phone locks, so keep the screen on.
        if isActive { UIApplication.shared.isIdleTimerDisabled = true }
        let environment = ProcessInfo.processInfo.environment
        if let athleteID = environment["INTERVALS_ATHLETE_ID"], let apiKey = environment["INTERVALS_API_KEY"] {
            await IntervalsAdapter().setCredentials(athleteID: athleteID, apiKey: apiKey)
        }
        do {
            if ProcessInfo.processInfo.arguments.contains("-relay-health-access") {
                try await HealthInspector().requestAccess()
            }
            if syncDays > 0, ProcessInfo.processInfo.arguments.contains("-relay-dry-run") {
                try await dryRun(days: syncDays, like: appState)
            } else if syncDays > 0 {
                appState.enabledConnections = [.healthKit, .intervals]
                await SyncEngine.shared.syncHistorical(appState: appState, context: context, days: syncDays)
                if let error = SyncEngine.shared.lastError { throw error }
            }
            if exportDays > 0 {
                try? FileManager.default.removeItem(at: reportURL)
                try await export(days: exportDays)
            }
            print("[Autopilot] Done")
        } catch {
            print("[Autopilot] Failed: \(error)")
            if exportDays > 0 { exit(1) }
        }
        // The script waits for the app to quit.
        if exportDays > 0 { exit(0) }
    }

    /// A sync into a throwaway database, with a Health that can't be written to.
    private static func dryRun(days: Int, like appState: AppState) async throws {
        let schema = Schema([WorkoutRecord.self, SyncRecord.self, AppState.self])
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        let state = AppState()
        state.sourcePriorityRaw = appState.sourcePriorityRaw
        state.enabledConnections = [.healthKit, .intervals]
        state.autoSyncToHealthKit = true
        container.mainContext.insert(state)

        let health = ReadOnlyHealth()
        let since = Date(timeIntervalSinceNow: -Double(days) * 24 * 3600)
        let clock = ContinuousClock()
        let healthTime = try await clock.measure { _ = try await health.fetchWorkouts(since: since) }
        let intervalsTime = try await clock.measure { _ = try await IntervalsAdapter().fetchWorkouts(since: since) }

        let engine = SyncEngine(healthKit: health)
        let syncTime = await clock.measure {
            await engine.syncHistorical(appState: state, context: container.mainContext, days: days)
        }
        if let error = engine.lastError { throw error }
        let again = await clock.measure {
            await engine.syncHistorical(appState: state, context: container.mainContext, days: days)
        }
        print("[Timing] read Health \(healthTime), read Intervals.icu \(intervalsTime), whole sync \(syncTime), again \(again)")

        for record in try container.mainContext.fetch(FetchDescriptor<WorkoutRecord>(sortBy: [SortDescriptor(\.startDate)])) {
            let sources = record.syncRecords.map { "\($0.connection.rawValue)=\($0.state.rawValue)" }.sorted()
            print("[DryRun] \(record.startDate.ISO8601Format()) \(record.sportType.rawValue) \(sources.joined(separator: " "))")
        }
        let writes = await health.writes
        for write in writes { print("[DryRun] WOULD WRITE \(write)") }
        print("[DryRun] \(writes.count) would be written, \(engine.heldBackBeforeHealthAccess) held back, \(engine.skippedFromStrava) skipped from Strava")
    }

    private static func export(days: Int) async throws {
        let inspector = HealthInspector()
        var reports: [WorkoutReport] = []
        for workout in try await inspector.workouts(since: Date(timeIntervalSinceNow: -Double(days) * 24 * 3600)) {
            reports.append(try await inspector.report(for: workout))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(reports).write(to: reportURL, options: .atomic)
    }
}

/// Reads the real Health and only notes what it's asked to write.
private actor ReadOnlyHealth: WorkoutStore {
    let connectionType: ConnectionType = .healthKit
    private let health = HealthKitAdapter()
    private(set) var writes: [String] = []

    var isConnected: Bool { get async { await health.isConnected } }
    func authenticate() async throws {}
    func disconnect() async {}
    func fetchWorkouts(since date: Date) async throws -> [NormalizedWorkout] { try await health.fetchWorkouts(since: date) }
    func earliestReadableWorkoutDate() async -> Date? { await health.earliestReadableWorkoutDate() }
    func workouts(startingNear date: Date, tolerance: TimeInterval) async throws -> [NormalizedWorkout] {
        try await health.workouts(startingNear: date, tolerance: tolerance)
    }
    func trace(of workoutID: UUID) async throws -> WorkoutTrace? { nil }
    func upload(_ workout: NormalizedWorkout) async throws -> String { note(workout) }
    func uploadWithStreams(_ workout: NormalizedWorkout, streams: ActivityStreams) async throws -> String { note(workout) }

    private func note(_ workout: NormalizedWorkout) -> String {
        writes.append("\(workout.startDate.ISO8601Format()) \(workout.sportType.rawValue) \(workout.externalID)")
        return "dry-run"
    }
}
#endif
