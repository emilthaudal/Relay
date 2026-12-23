//
//  Autopilot.swift
//  Relay
//
//  Debug builds only. Runs Relay from launch arguments, so a script can check what ends up
//  in Apple Health without anyone tapping through the app (see scripts/verify-health.sh):
//
//    -relay-health-access         ask for Health access
//    -relay-sync-history <days>   sync that many days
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
            if syncDays > 0 {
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
#endif
