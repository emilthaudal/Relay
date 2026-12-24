//
//  SyncEngine.swift
//  Relay
//
//  Central orchestrator: fetches workouts from all enabled adapters, clusters/merges them,
//  persists WorkoutRecords + SyncRecords to SwiftData, then uploads to HealthKit.
//  Streams (per-second time-series) are fetched from Intervals.icu and written to
//  HealthKit; activities that have none are written with aggregate stats. A workout whose
//  streams couldn't be read isn't written at all: it stays queued for the next sync.
//

import Foundation
import HealthKit
import Observation
import SwiftData

@Observable
@MainActor
final class SyncEngine {

    /// One engine for the whole app, so the list, Settings and the background task
    /// can't run two syncs at once and write the same workout twice.
    static let shared = SyncEngine()

    /// How far before the last sync each sync looks again. Intervals.icu filters by start
    /// date, so a ride that started before the last sync but was uploaded after it would
    /// otherwise be missed.
    static let lookback: TimeInterval = 2 * 24 * 3600

    private(set) var isSyncing = false
    private(set) var lastError: Error?
    /// Intervals.icu activities skipped in the last sync because they were imported from
    /// Strava, whose data the Intervals.icu API doesn't serve.
    private(set) var skippedFromStrava = 0
    /// Workouts saved to Health so far in the running sync, out of how many need saving.
    /// Nil while fetching, and when no sync is running.
    private(set) var progress: SyncProgress?
    /// The earliest date Health lets Relay read from, when the user limited access by date.
    private(set) var healthReadableFrom: Date?
    /// Workouts not saved because they're older than `healthReadableFrom`.
    private(set) var heldBackBeforeHealthAccess = 0

    struct SyncProgress: Equatable {
        var saved: Int
        var failed = 0
        var total: Int
        var done: Int { saved + failed }
    }

    // MARK: - Adapters

    private let healthKit: any WorkoutStore
    private let intervals: any WorkoutSource

    init(healthKit: any WorkoutStore = HealthKitAdapter(), intervals: any WorkoutSource = IntervalsAdapter()) {
        self.healthKit = healthKit
        self.intervals = intervals
    }

    // MARK: - Public API

    func sync(appState: AppState, context: ModelContext) async {
        guard !isSyncing else { return }
        isSyncing = true
        lastError = nil
        defer { isSyncing = false }

        let since = (appState.lastSyncDate ?? Date().addingTimeInterval(-30 * 24 * 3600))
            .addingTimeInterval(-Self.lookback)
        await run(since: since, appState: appState, context: context)
    }

    /// Exports a single workout to the given destination, re-queueing it if previously synced.
    func exportWorkout(record: WorkoutRecord, to destination: ConnectionType, context: ModelContext) async {
        guard !isSyncing else { return }
        isSyncing = true
        lastError = nil
        defer { isSyncing = false }

        if let existing = record.syncRecords.first(where: { $0.connection == destination }) {
            existing.state = .pending
            existing.errorMessage = nil
        } else {
            let syncRecord = SyncRecord(connection: destination, externalID: "", state: .pending, isPrimarySource: false)
            syncRecord.workout = record
            context.insert(syncRecord)
        }
        try? context.save()

        switch destination {
        case .healthKit:
            do { try await uploadToHealthKit(record: record) } catch { lastError = error }
            try? context.save()
        default:
            record.syncRecords.first(where: { $0.connection == destination })?.markFailed(
                error: AdapterError.networkError("Export to \(destination.displayName) is not yet supported")
            )
            try? context.save()
        }
    }

    /// Syncs historical workouts going back `days` days, regardless of last sync date.
    /// `onProgress` gets each change of `progress`, for the system's progress UI.
    func syncHistorical(appState: AppState, context: ModelContext, days: Int,
                        onProgress: ((SyncProgress) -> Void)? = nil) async {
        guard !isSyncing else { return }
        isSyncing = true
        lastError = nil
        defer { isSyncing = false }

        await run(since: Date().addingTimeInterval(-Double(days) * 24 * 3600), appState: appState, context: context,
                  onProgress: onProgress)
    }

    /// Reads the curve of every workout that has none yet, newest first. Stops when Health can't be
    /// read, such as when the phone locks; the next call goes on from there.
    func loadTraces(context: ModelContext) async {
        var descriptor = FetchDescriptor<WorkoutRecord>(predicate: #Predicate { $0.traceValues == nil },
                                                        sortBy: [SortDescriptor(\.startDate, order: .reverse)])
        descriptor.relationshipKeyPathsForPrefetching = [\.syncRecords]
        defer { try? context.save() }
        for record in (try? context.fetch(descriptor)) ?? [] {
            guard let id = record.healthID else { continue }
            if Task.isCancelled { return }
            do {
                let trace = try await healthKit.trace(of: id)
                record.traceKindRaw = trace?.kind.rawValue
                record.traceValues = trace?.values ?? []
            } catch {
                return
            }
        }
    }

    #if DEBUG
    /// Shows a sync in progress, for screenshots.
    func pretend(_ progress: SyncProgress?, error: Error? = nil) {
        isSyncing = progress != nil
        self.progress = progress
        lastError = error
    }
    #endif

    // MARK: - Core logic

    private func run(since: Date, appState: AppState, context: ModelContext,
                     onProgress: ((SyncProgress) -> Void)? = nil) async {
        defer { progress = nil }
        let connections = appState.enabledConnections
        do {
            try await performSync(since: since, appState: appState, context: context) { [weak self] update in
                self?.progress = update
                onProgress?(update)
            }
            // A service connected while this ran wasn't looked at.
            if appState.enabledConnections == connections { appState.lastSyncDate = Date() }
            try? context.save()
        } catch {
            // A cancelled sync is the background task running out of time, not a failure;
            // the next sync picks up where this one stopped.
            if !Task.isCancelled { lastError = error }
        }
    }

    private func performSync(since: Date, appState: AppState, context: ModelContext,
                             report: (SyncProgress) -> Void) async throws {
        // 1. Fetch from all enabled adapters
        var allWorkouts: [NormalizedWorkout] = []
        var fetchErrors: [String] = []
        for connection in appState.enabledConnections {
            let adapter: (any ConnectionAdapter)? = switch connection {
            case .healthKit:  healthKit
            case .intervals:  intervals
            case .hammerhead: nil
            }
            guard let adapter else { continue }
            do {
                let fetched = try await adapter.fetchWorkouts(since: since)
                allWorkouts.append(contentsOf: fetched)
                if connection == .intervals {
                    skippedFromStrava = await intervals.lastSkippedFromStrava
                }
            } catch {
                print("[SyncEngine] fetch failed for \(connection.displayName): \(error)")
                fetchErrors.append("\(connection.displayName): \(error.localizedDescription)")
                // Without Health's workouts, matching can't see what's already there, and
                // uploading could write duplicates. Stop before persisting anything.
                if connection == .healthKit {
                    throw AdapterError.fetchFailed(fetchErrors.joined(separator: "\n"))
                }
            }
        }

        // 2. Cluster into matched groups and persist
        let clusters = WorkoutMatcher.cluster(allWorkouts)
        var known: [String: WorkoutRecord] = [:]
        // The sync records come with each fetch, not one query per workout.
        var everyRecord = FetchDescriptor<WorkoutRecord>()
        everyRecord.relationshipKeyPathsForPrefetching = [\.syncRecords]
        for record in try context.fetch(everyRecord) {
            for sync in record.syncRecords { known[Self.key(sync.connection, sync.externalID)] = record }
        }
        for cluster in clusters {
            upsert(cluster: cluster, appState: appState, into: context, known: &known)
        }
        // Workouts from before Health was connected, which this sync may not have fetched again.
        for record in try context.fetch(everyRecord) {
            queueForHealth(record, appState: appState, context: context)
        }
        // Records saved before the list was sectioned by month have no key yet.
        for record in (try? context.fetch(FetchDescriptor<WorkoutRecord>(predicate: #Predicate { $0.monthKey == nil }))) ?? [] {
            record.monthKey = WorkoutRecord.monthKey(for: record.startDate)
        }
        try context.save()

        // 3. Upload to HealthKit every workout that isn't there yet. Failed ones are tried again,
        // and so are ones left "uploading" when iOS ended the app: only one sync runs at a time.
        // A failed fetch is still thrown, so the sync doesn't count as done.
        let fetchFailure = fetchErrors.isEmpty ? nil : AdapterError.fetchFailed(fetchErrors.joined(separator: "\n"))
        guard appState.enabledConnections.contains(.healthKit),
              appState.autoSyncToHealthKit else {
            if let fetchFailure { throw fetchFailure }
            return
        }

        let allRecords = (try? context.fetch(everyRecord)) ?? []
        let pending = allRecords.filter { record in
            record.syncRecords.contains { $0.connection == .healthKit && [.pending, .failed, .uploading].contains($0.state) }
        }

        // With limited Health access (iOS 27), Relay can't see workouts before the user's
        // chosen date, so it can't tell whether an older one is already there. Leave those
        // pending; they go once the user widens access.
        healthReadableFrom = await healthKit.earliestReadableWorkoutDate()
        let pendingForHK = pending.filter { record in
            healthReadableFrom.map { record.startDate >= $0 } ?? true
        }
        heldBackBeforeHealthAccess = pending.count - pendingForHK.count

        var progress = SyncProgress(saved: 0, total: pendingForHK.count)
        report(progress)
        for record in pendingForHK {
            try Task.checkCancellation()
            defer { try? context.save() }
            try await uploadToHealthKit(record: record)
            if record.syncState == .failed { progress.failed += 1 } else { progress.saved += 1 }
            report(progress)
        }
        if progress.failed > 0 {
            lastError = AdapterError.uploadFailed("\(progress.failed) of \(progress.total) workouts weren't saved to Apple Health. Relay tries again at the next sync.")
        }

        if let fetchFailure { throw fetchFailure }
    }

    // MARK: - HealthKit upload

    /// Throws only when the whole sync should stop: it was cancelled, or the phone was locked and
    /// Health closed with it. The workout then stays pending. Any other failure is kept on the record.
    ///
    /// Leaves out a workout another app has saved since it was queued.
    private func uploadToHealthKit(record: WorkoutRecord) async throws {
        let workout = record.toNormalized()
        guard let hkSync = record.syncRecords.first(where: { $0.connection == .healthKit }) else { return }

        hkSync.state = .uploading

        do {
            if let existing = try await healthKit.workouts(startingNear: workout.startDate,
                                                           tolerance: WorkoutMatcher.startToleranceSeconds)
                   .first(where: { WorkoutMatcher.matches($0, workout) }) {
                hkSync.externalID = existing.externalID
                hkSync.markSynced()
                return
            }

            let streams: ActivityStreams? = if let source = record.uploadSource, source.connection == .intervals {
                try await intervals.fetchStreams(activityID: source.externalID, startDate: workout.startDate)
            } else {
                nil
            }
            try Task.checkCancellation()

            let hkID: String
            if let streams {
                print("[SyncEngine] Uploading \"\(record.name)\" to HealthKit with \(streams.time.count) stream samples")
                hkID = try await healthKit.uploadWithStreams(workout, streams: streams)
            } else {
                print("[SyncEngine] Uploading \"\(record.name)\" to HealthKit with aggregate stats (it has no streams)")
                hkID = try await healthKit.upload(workout)
            }

            hkSync.externalID = hkID
            hkSync.markSynced()
        } catch {
            if Task.isCancelled || (error as? HKError)?.code == .errorDatabaseInaccessible {
                hkSync.state = .pending
                throw error
            }
            hkSync.markFailed(error: error)
            print("[SyncEngine] HealthKit upload failed for \"\(record.name)\": \(error)")
        }
    }

    // MARK: - Persistence

    private static func key(_ source: ConnectionType, _ externalID: String) -> String {
        "\(source.rawValue):\(externalID)"
    }

    /// `known` finds the record of a workout seen in an earlier sync, by `key`.
    func upsert(cluster: [NormalizedWorkout],
                appState: AppState,
                into context: ModelContext,
                known: inout [String: WorkoutRecord]) {
        let orderedSources = SourcePriorityResolver.orderedSources(
            for: cluster.first!.sportType,
            appState: appState
        )
        let merged = WorkoutMerger.merge(cluster, orderedSources: orderedSources)

        // Look up by matching any external ID in the cluster (stable across fetches)
        let keys = cluster.map { Self.key($0.source, $0.externalID) }
        let existing = keys.compactMap { known[$0] }.first
        let record = existing ?? {
            let r = WorkoutRecord(
                id: merged.id,
                startDate: merged.startDate,
                duration: merged.duration,
                sportType: merged.sportType,
                name: merged.name,
                isTrainer: merged.isTrainer
            )
            context.insert(r)
            return r
        }()

        for key in keys { known[key] = record }

        // Update all metrics (higher-priority source may have richer data now)
        record.name            = merged.name
        record.timeZoneID      = merged.timeZone?.identifier
        record.deviceName      = merged.deviceName
        record.distance        = merged.distance
        record.calories        = merged.calories
        record.avgHeartRate    = merged.avgHeartRate
        record.maxHeartRate    = merged.maxHeartRate
        record.avgPower        = merged.avgPower
        record.maxPower        = merged.maxPower
        record.normalizedPower = merged.normalizedPower
        record.avgCadence      = merged.avgCadence
        record.avgSpeed        = merged.avgSpeed
        record.maxSpeed        = merged.maxSpeed
        record.elevationGain   = merged.elevationGain

        // Upsert SyncRecords for each source in the cluster
        for workout in cluster {
            if !record.syncRecords.contains(where: { $0.connection == workout.source }) {
                let isPrimary = workout.source == orderedSources.first
                let syncRecord = SyncRecord(
                    connection: workout.source,
                    externalID: workout.externalID,
                    state: .source,
                    isPrimarySource: isPrimary
                )
                syncRecord.workout = record
                context.insert(syncRecord)
            }
        }

        queueForHealth(record, appState: appState, context: context)
    }

    /// Adds a pending SyncRecord for Health if the workout has none.
    private func queueForHealth(_ record: WorkoutRecord, appState: AppState, context: ModelContext) {
        guard appState.enabledConnections.contains(.healthKit),
              !record.syncRecords.contains(where: { $0.connection == .healthKit }) else { return }
        let syncRecord = SyncRecord(connection: .healthKit, externalID: "", state: .pending, isPrimarySource: false)
        syncRecord.workout = record
        context.insert(syncRecord)
    }
}

// MARK: - WorkoutRecord convenience

extension WorkoutRecord {
    func toNormalized() -> NormalizedWorkout {
        NormalizedWorkout(
            id: id,
            externalID: uploadSource?.externalID ?? id.uuidString,
            source: uploadSource?.connection ?? .healthKit,
            startDate: startDate,
            duration: duration,
            sportType: sportType,
            name: name,
            isTrainer: isTrainer,
            timeZone: timeZoneID.flatMap(TimeZone.init(identifier:)),
            deviceName: deviceName,
            distance: distance,
            calories: calories,
            avgHeartRate: avgHeartRate,
            maxHeartRate: maxHeartRate,
            avgPower: avgPower,
            maxPower: maxPower,
            normalizedPower: normalizedPower,
            avgCadence: avgCadence,
            avgSpeed: avgSpeed,
            maxSpeed: maxSpeed,
            elevationGain: elevationGain
        )
    }
}
