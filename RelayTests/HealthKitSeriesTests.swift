//
//  HealthKitSeriesTests.swift
//  RelayTests
//

import Testing
import Foundation
import HealthKit
@testable import Relay

@Suite("HealthKitSeries")
struct HealthKitSeriesTests {

    private let start = Date(timeIntervalSinceReferenceDate: 0)

    private func series(sport: SportType, isTrainer: Bool = false, seconds: Int = 60,
                        configure: (inout ActivityStreams) -> Void) -> HealthKitSeries {
        var streams = ActivityStreams(startDate: start, time: Array(0..<seconds))
        configure(&streams)
        let workout = NormalizedWorkout(externalID: "i1", source: .intervals, startDate: start,
                                        duration: TimeInterval(seconds), sportType: sport, name: "Test",
                                        isTrainer: isTrainer)
        return HealthKitSeries(streams: streams, workout: workout,
                               workoutEnd: start.addingTimeInterval(TimeInterval(seconds)))
    }

    private func quantities(_ samples: [HKSample], _ id: HKQuantityTypeIdentifier, unit: HKUnit) -> [Double] {
        samples.compactMap { $0 as? HKQuantitySample }
            .filter { $0.quantityType == HKQuantityType(id) }
            .map { $0.quantity.doubleValue(for: unit) }
    }

    @Test("run cadence counts one foot, so a minute at 80 is 160 steps")
    func runSteps() {
        let s = series(sport: .run, seconds: 61) { $0.cadence = Array(repeating: 80, count: 61) }
        let steps = quantities(s.samples(), .stepCount, unit: .count())
        #expect(steps.reduce(0, +) == 160)
    }

    @Test("ride cadence writes no steps")
    func rideNoSteps() {
        let s = series(sport: .ride) { $0.cadence = Array(repeating: 90, count: 60) }
        #expect(quantities(s.samples(), .stepCount, unit: .count()).isEmpty)
        #expect(!quantities(s.samples(), .cyclingCadence, unit: .count().unitDivided(by: .minute())).isEmpty)
    }

    @Test("running form converts from Intervals.icu units and drops readings out of range")
    func runningForm() {
        let s = series(sport: .run, seconds: 3) {
            $0.groundContactTime = [258.2, nil, 9999]     // ms
            $0.verticalOscillation = [87.1, 106.9, nil]   // mm
            $0.stepLength = [911.2, 1240, 5]              // mm
        }
        let samples = s.samples()
        #expect(quantities(samples, .runningGroundContactTime, unit: .secondUnit(with: .milli)) == [258.2])
        #expect(quantities(samples, .runningVerticalOscillation, unit: .meterUnit(with: .centi)).map { ($0 * 100).rounded() / 100 } == [8.71, 10.69])
        #expect(quantities(samples, .runningStrideLength, unit: .meter()).map { ($0 * 1000).rounded() / 1000 } == [0.911, 1.24])
    }

    @Test("running form is never written for rides")
    func noRunningFormOnRides() {
        let s = series(sport: .ride, seconds: 2) { $0.groundContactTime = [250, 250] }
        #expect(quantities(s.samples(), .runningGroundContactTime, unit: .secondUnit(with: .milli)).isEmpty)
    }

    @Test("outdoor temperature becomes the weather temperature")
    func outdoorTemperature() throws {
        let s = series(sport: .ride, seconds: 3) { $0.temperature = [14, nil, 16] }
        let quantity = try #require(s.metadata()[HKMetadataKeyWeatherTemperature] as? HKQuantity)
        #expect(quantity.doubleValue(for: .degreeCelsius()) == 15)
    }

    @Test("indoor temperature is the room, not the weather")
    func indoorTemperature() {
        let s = series(sport: .virtualRide, isTrainer: true, seconds: 3) { $0.temperature = [20, 21, 22] }
        #expect(s.metadata()[HKMetadataKeyWeatherTemperature] == nil)
    }

    @Test("a hole in the recording is a pause, and no sample spans it")
    func pause() {
        let streams = ActivityStreams(startDate: start, time: Array(0..<30) + Array(630..<660),
                                      distance: (0..<60).map { Double($0) * 5 })
        let workout = NormalizedWorkout(externalID: "i1", source: .intervals, startDate: start, duration: 660,
                                        sportType: .ride, name: "Test", calories: 100)
        let series = HealthKitSeries(streams: streams, workout: workout, workoutEnd: start.addingTimeInterval(660))
        let events = series.pauseEvents()
        #expect(events.map(\.type) == [.pause, .resume])
        #expect(events.map { $0.dateInterval.start.timeIntervalSince(start) } == [30, 630])
        let samples = series.samples()
        #expect(samples.allSatisfy { $0.endDate.timeIntervalSince($0.startDate) <= 10 })
        #expect(abs(quantities(samples, .activeEnergyBurned, unit: .kilocalorie()).reduce(0, +) - 100) < 0.001)
    }

    @Test("a few dropped readings aren't a pause")
    func droppedReadings() {
        let streams = ActivityStreams(startDate: start, time: [0, 1, 7, 8])
        let workout = NormalizedWorkout(externalID: "i1", source: .intervals, startDate: start, duration: 8,
                                        sportType: .ride, name: "Test")
        #expect(HealthKitSeries(streams: streams, workout: workout, workoutEnd: start.addingTimeInterval(8)).pauseEvents().isEmpty)
    }

    @Test("a device that records every ten seconds isn't paused all the time")
    func sparseRecording() {
        let times = Array(stride(from: 0, to: 600, by: 10)) + Array(stride(from: 1200, through: 1800, by: 10))
        let streams = ActivityStreams(startDate: start, time: times, distance: times.map(Double.init))
        let workout = NormalizedWorkout(externalID: "i1", source: .intervals, startDate: start, duration: 1800,
                                        sportType: .ride, name: "Test")
        let series = HealthKitSeries(streams: streams, workout: workout, workoutEnd: start.addingTimeInterval(1800))
        #expect(series.pauseEvents().map { $0.dateInterval.start.timeIntervalSince(start) } == [591, 1200])
        #expect(quantities(series.samples(), .distanceCycling, unit: .meter()).reduce(0, +) == 590 + 600)
    }

    @Test("coasting is left out of cadence")
    func coasting() {
        let s = series(sport: .ride, seconds: 3) { $0.cadence = [90, 0, 80] }
        #expect(quantities(s.samples(), .cyclingCadence, unit: .count().unitDivided(by: .minute())) == [90, 80])
    }

    @Test("total distance is kept when there's no distance stream")
    func distanceWithoutStream() {
        let streams = ActivityStreams(startDate: start, time: Array(0..<60), heartRate: Array(repeating: 120, count: 60))
        let workout = NormalizedWorkout(externalID: "i1", source: .intervals, startDate: start, duration: 60,
                                        sportType: .ride, name: "Test", distance: 500)
        let samples = HealthKitSeries(streams: streams, workout: workout, workoutEnd: start.addingTimeInterval(60)).samples()
        #expect(quantities(samples, .distanceCycling, unit: .meter()) == [500])
    }

    @Test("indoor rides get no route, even with coordinates")
    func indoorNoRoute() {
        let s = series(sport: .virtualRide, isTrainer: true, seconds: 2) {
            $0.latitude = [-11.6, -11.6]
            $0.longitude = [166.9, 166.9]
        }
        #expect(s.locations().isEmpty)
    }
}
