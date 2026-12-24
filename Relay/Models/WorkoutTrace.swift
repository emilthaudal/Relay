//
//  WorkoutTrace.swift
//  Relay
//
//  The shape of a workout: its power or heart rate in evenly spaced averages.
//

import Foundation

nonisolated struct WorkoutTrace: Equatable, Sendable {
    enum Kind: String { case power, heartRate }

    static let points = 120

    var kind: Kind
    var values: [Double]
}
