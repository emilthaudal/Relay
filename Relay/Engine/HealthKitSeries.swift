//
//  HealthKitSeries.swift
//  Relay
//
//  Converts per-second activity streams into the HealthKit samples, lap events and
//  route locations that make up a full-fidelity workout.
//

import CoreLocation
import Foundation
@preconcurrency import HealthKit

nonisolated struct HealthKitSeries {
    let streams: ActivityStreams
    let workout: NormalizedWorkout
    let workoutEnd: Date

    /// Cumulative quantities (distance, energy) are written in buckets of this many stream points.
    static let bucketSize = 10
    /// Bike computers stop recording while paused, which leaves a hole in `time`. Shorter holes
    /// are dropped readings, and so are ones under five times the usual spacing: some devices
    /// record only every few seconds.
    static let shortestPause = 10

    private var count: Int { streams.time.count }

    /// One sample, or several back to back when it lasts longer than Health allows for its type: creating
    /// a longer one raises an exception that ends the app. A total is shared out evenly; an average repeats.
    static func split(_ type: HKQuantityType, unit: HKUnit, value: Double, start: Date, end: Date) -> [HKSample] {
        let duration = end.timeIntervalSince(start)
        let parts = type.isMaximumDurationRestricted && duration > type.maximumAllowedDuration
            ? Int(duration / type.maximumAllowedDuration) + 1 : 1
        // Years long is a broken recording, not a workout.
        guard parts <= 1000 else { return [] }
        let quantity = HKQuantity(unit: unit, doubleValue: type.aggregationStyle == .cumulative ? value / Double(parts) : value)
        func date(_ part: Int) -> Date {
            part == parts ? end : start.addingTimeInterval(duration * Double(part) / Double(parts))
        }
        return (0..<parts).map { HKQuantitySample(type: type, quantity: quantity, start: date($0), end: date($0 + 1)) }
    }

    func samples() -> [HKSample] {
        discreteSamples() + distanceSamples() + energySamples() + stepSamples()
    }

    /// Runs, walks and hikes: Intervals.icu's cadence counts one foot, and Health stores
    /// cadence as steps (the Fitness app derives steps per minute from them).
    private var isOnFoot: Bool {
        [.run, .trailRun, .virtualRun, .walk, .hike].contains(workout.sportType)
    }

    /// Metadata only the streams carry.
    func metadata() -> [String: Any] {
        var meta: [String: Any] = [:]
        // A head unit indoors reads the room, not the weather.
        if !workout.isTrainer, let temps = streams.temperature?.compactMap({ $0 }), !temps.isEmpty {
            let mean = temps.reduce(0, +) / Double(temps.count)
            meta[HKMetadataKeyWeatherTemperature] = HKQuantity(unit: .degreeCelsius(), doubleValue: mean)
        }
        return meta
    }

    // MARK: - Discrete quantities (one sample per stream point)

    private func discreteSamples() -> [HKSample] {
        let isCycling = workout.sportType.isCycling
        let isRunning = [.run, .trailRun, .virtualRun].contains(workout.sportType)
        let bpm = HKUnit.count().unitDivided(by: .minute())
        let metersPerSecond = HKUnit.meter().unitDivided(by: .second())

        var series: [([Double?], HKQuantityTypeIdentifier, HKUnit, ClosedRange<Double>)] = []
        if let hr = streams.heartRate {
            series.append((hr, .heartRate, bpm, 1...300))
        }
        if let watts = streams.watts, isCycling || isRunning {
            series.append((watts, isCycling ? .cyclingPower : .runningPower, .watt(), 0...3000))
        }
        if let cadence = streams.cadence, isCycling {
            // Coasting isn't cadence: Intervals.icu leaves zeros out of its average too.
            series.append((cadence, .cyclingCadence, bpm, 1...300))
        }
        if let velocity = streams.velocity, isCycling || isRunning {
            series.append((velocity, isCycling ? .cyclingSpeed : .runningSpeed, metersPerSecond, 0...50))
        }
        // Running form. Intervals.icu reports oscillation and step length in mm.
        if isRunning {
            if let stance = streams.groundContactTime {
                series.append((stance, .runningGroundContactTime, .secondUnit(with: .milli), 50...1500))
            }
            if let oscillation = streams.verticalOscillation {
                series.append((oscillation, .runningVerticalOscillation, .meterUnit(with: .milli), 10...300))
            }
            if let stepLength = streams.stepLength {
                series.append((stepLength, .runningStrideLength, .meterUnit(with: .milli), 100...3000))
            }
        }

        var samples: [HKSample] = []
        for (values, identifier, unit, validRange) in series {
            let type = HKQuantityType(identifier)
            for i in 0..<min(values.count, count) {
                guard let value = values[i], validRange.contains(value), let interval = pointInterval(i) else { continue }
                samples.append(HKQuantitySample(
                    type: type,
                    quantity: HKQuantity(unit: unit, doubleValue: value),
                    start: interval.start, end: interval.end
                ))
            }
        }
        return samples
    }

    private func pointInterval(_ i: Int) -> DateInterval? {
        let start = date(at: i)
        let end = min(start.addingTimeInterval(1), workoutEnd)
        guard end > start else { return nil }
        return DateInterval(start: start, end: end)
    }

    // MARK: - Cumulative quantities (bucketed)

    private func distanceSamples() -> [HKSample] {
        let type = HKQuantityType(workout.sportType.hkDistanceType)
        guard let distance = streams.distance else {
            guard let total = workout.distance, total > 0 else { return [] }
            return Self.split(type, unit: .meter(), value: total, start: workout.startDate, end: workoutEnd)
        }
        let cumulative = forwardFilled(distance)

        return buckets().flatMap { bucket -> [HKSample] in
            let meters = cumulative[bucket.upperBound] - cumulative[bucket.lowerBound]
            guard meters > 0, let interval = bucketInterval(bucket) else { return [] }
            return Self.split(type, unit: .meter(), value: meters, start: interval.start, end: interval.end)
        }
    }

    /// Spreads the workout's total calories across the ride, weighted by power when available.
    private func energySamples() -> [HKSample] {
        guard let total = workout.calories, total > 0, count > 1 else { return [] }
        let buckets = buckets()
        let powerWeights = streams.watts.map { watts in
            buckets.map { b in b.dropLast().reduce(0.0) { $0 + max((watts[safe: $1] ?? nil) ?? 0, 0) } }
        }
        let durations = buckets.map { Double(streams.time[$0.upperBound] - streams.time[$0.lowerBound]) }
        let weights = powerWeights.flatMap { $0.reduce(0, +) > 0 ? $0 : nil } ?? durations
        let weightSum = weights.reduce(0, +)
        guard weightSum > 0 else { return [] }

        let type = HKQuantityType(.activeEnergyBurned)
        return zip(buckets, weights).flatMap { bucket, weight -> [HKSample] in
            let kcal = Double(total) * weight / weightSum
            guard kcal > 0, let interval = bucketInterval(bucket) else { return [] }
            return Self.split(type, unit: .kilocalorie(), value: kcal, start: interval.start, end: interval.end)
        }
    }

    /// Steps from cadence: each point covers the time until the next one at `2 × cadence`
    /// steps per minute, summed per bucket.
    private func stepSamples() -> [HKSample] {
        guard isOnFoot, let cadence = streams.cadence else { return [] }
        let type = HKQuantityType(.stepCount)
        // Whole steps per bucket, rounded on the running total so rounding doesn't add up.
        var exactTotal = 0.0
        var writtenTotal = 0.0
        return buckets().flatMap { bucket -> [HKSample] in
            exactTotal += bucket.dropLast().reduce(0.0) { total, i in
                guard let spm = cadence[safe: i] ?? nil, (0...150).contains(spm) else { return total }
                let seconds = Double(streams.time[i + 1] - streams.time[i])
                return total + 2 * spm * seconds / 60
            }
            let steps = exactTotal.rounded() - writtenTotal
            guard steps >= 1, let interval = bucketInterval(bucket) else { return [] }
            writtenTotal += steps
            return Self.split(type, unit: .count(), value: steps, start: interval.start, end: interval.end)
        }
    }

    /// Index ranges `[a, b]` covering the stream, where each bucket's end is the next one's start.
    /// None spans a pause.
    private func buckets() -> [ClosedRange<Int>] {
        guard count > 1 else { return [] }
        let starts = [0] + pauses.map { $0 + 1 }
        let ends = pauses + [count - 1]
        return zip(starts, ends).flatMap { first, last in
            stride(from: first, to: last, by: Self.bucketSize).map { a in
                a...min(a + Self.bucketSize, last)
            }
        }
    }

    /// Indices of the last point before each pause.
    private var pauses: [Int] {
        let gaps = zip(streams.time.dropFirst(), streams.time).map { $0 - $1 }
        guard !gaps.isEmpty else { return [] }
        let shortest = max(Self.shortestPause, 5 * gaps.sorted()[gaps.count / 2])
        return gaps.indices.filter { gaps[$0] >= shortest }
    }

    private func bucketInterval(_ bucket: ClosedRange<Int>) -> DateInterval? {
        let start = date(at: bucket.lowerBound)
        let end = min(date(at: bucket.upperBound), workoutEnd)
        guard end > start else { return nil }
        return DateInterval(start: start, end: end)
    }

    private func forwardFilled(_ values: [Double?]) -> [Double] {
        var last = 0.0
        return (0..<count).map { i in
            if let v = values[safe: i] ?? nil { last = v }
            return last
        }
    }

    // MARK: - Pauses

    /// Health leaves the time between pause and resume out of the workout's duration.
    func pauseEvents() -> [HKWorkoutEvent] {
        pauses.filter { date(at: $0 + 1) <= workoutEnd }.flatMap { i in
            [HKWorkoutEvent(type: .pause, dateInterval: DateInterval(start: date(at: i).addingTimeInterval(1), duration: 0), metadata: nil),
             HKWorkoutEvent(type: .resume, dateInterval: DateInterval(start: date(at: i + 1), duration: 0), metadata: nil)]
        }
    }

    // MARK: - Laps

    func lapEvents() -> [HKWorkoutEvent] {
        streams.laps.compactMap { lap in
            let start = streams.startDate.addingTimeInterval(TimeInterval(lap.start))
            let end = min(streams.startDate.addingTimeInterval(TimeInterval(lap.end)), workoutEnd)
            guard end > start else { return nil }
            return HKWorkoutEvent(type: .lap, dateInterval: DateInterval(start: start, end: end), metadata: nil)
        }
    }

    // MARK: - Route

    /// Indoor workouts get no route: virtual worlds report fictional coordinates.
    func locations() -> [CLLocation] {
        guard !workout.isTrainer, let lats = streams.latitude, let lngs = streams.longitude else { return [] }
        return (0..<min(lats.count, lngs.count, count)).compactMap { i in
            guard let lat = lats[i], let lng = lngs[i],
                  (-90...90).contains(lat), (-180...180).contains(lng), lat != 0 || lng != 0
            else { return nil }
            let altitude = streams.altitude?[safe: i] ?? nil
            let speed = streams.velocity?[safe: i] ?? nil
            return CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lng),
                altitude: altitude ?? 0,
                horizontalAccuracy: 5,
                verticalAccuracy: altitude == nil ? -1 : 5,
                course: -1,
                speed: speed ?? -1,
                timestamp: date(at: i)
            )
        }
    }

    private func date(at i: Int) -> Date {
        streams.startDate.addingTimeInterval(TimeInterval(streams.time[i]))
    }
}

private extension Array {
    nonisolated subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
