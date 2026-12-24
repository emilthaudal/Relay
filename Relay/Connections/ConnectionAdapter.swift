//
//  ConnectionAdapter.swift
//  Relay
//
//  Protocol that every fitness-platform adapter must conform to.
//  All operations are async and actor-isolated to allow safe concurrent access.
//

import Foundation

protocol ConnectionAdapter: Actor {
    /// The platform this adapter represents.
    var connectionType: ConnectionType { get }

    /// Whether the user is currently authenticated / connected.
    var isConnected: Bool { get async }

    /// Authenticate the user (OAuth flow, permission request, etc.).
    /// Throws if auth fails or is cancelled.
    func authenticate() async throws

    /// Disconnect / revoke credentials.
    func disconnect() async

    /// Fetch workouts recorded since the given date.
    /// Returns platform-normalised workouts ready for the engine.
    func fetchWorkouts(since date: Date) async throws -> [NormalizedWorkout]

    /// Upload a workout to this platform and return the platform-assigned ID.
    func upload(_ workout: NormalizedWorkout) async throws -> String
}

/// A platform Relay copies workouts from, with their per-second data.
protocol WorkoutSource: ConnectionAdapter {
    var lastSkippedFromStrava: Int { get async }

    /// Nil when the activity has no per-second data, such as a manual entry. Throws when the
    /// data couldn't be read, so a network failure is never mistaken for "there is none".
    func fetchStreams(activityID: String, startDate: Date) async throws -> ActivityStreams?
}

/// Apple Health, as the sync engine uses it.
protocol WorkoutStore: ConnectionAdapter {
    func earliestReadableWorkoutDate() async -> Date?
    /// Workouts from any app that start within `tolerance` of `date`.
    func workouts(startingNear date: Date, tolerance: TimeInterval) async throws -> [NormalizedWorkout]
    func uploadWithStreams(_ workout: NormalizedWorkout, streams: ActivityStreams) async throws -> String
    /// Nil when the workout has neither power nor heart rate, or is no longer in Health.
    func trace(of workoutID: UUID) async throws -> WorkoutTrace?
}
