//
//  IntervalsActivityTests.swift
//  RelayTests
//

import Testing
import Foundation
@testable import Relay

@Suite("IntervalsActivity")
struct IntervalsActivityTests {

    private func decode(_ json: String) throws -> IntervalsActivity {
        try JSONDecoder().decode(IntervalsActivity.self, from: Data(json.utf8))
    }

    @Test("a Strava-imported stub is skipped and counted as one")
    func stravaStub() throws {
        // Shape of what the API returns for an activity Strava imported.
        let activity = try decode("""
        {"id": "i1", "source": "STRAVA", "type": null, "elapsed_time": null,
         "start_date": "2026-10-01T06:00:00Z",
         "_note": "STRAVA activities are not available via the API"}
        """)
        #expect(activity.isStravaStub)
        #expect(activity.toNormalized(athleteTimeZone: nil) == nil)
    }

    @Test("a note alone marks a stub, even without a source")
    func noteOnly() throws {
        let activity = try decode("""
        {"id": "i2", "_note": "not available via the API"}
        """)
        #expect(activity.isStravaStub)
    }

    @Test("a device upload is imported and not counted as a stub")
    func deviceUpload() throws {
        let activity = try decode("""
        {"id": "i3", "source": "GARMIN_CONNECT", "type": "Ride", "elapsed_time": 3600,
         "start_date": "2026-10-01T06:00:00Z", "start_date_local": "2026-10-01T08:00:00",
         "device_name": "Karoo 3", "distance": 30000}
        """)
        #expect(!activity.isStravaStub)
        let workout = try #require(activity.toNormalized(athleteTimeZone: nil))
        #expect(workout.externalID == "i3")
        #expect(workout.duration == 3600)
        #expect(workout.timeZone?.secondsFromGMT() == 7200)
    }

    @Test("a virtual ride is indoor even when the trainer flag says otherwise")
    func virtualRideIsIndoor() throws {
        let activity = try decode("""
        {"id": "i5", "source": "ZWIFT", "type": "VirtualRide", "elapsed_time": 2400, "trainer": false,
         "start_date": "2026-10-01T06:00:00Z"}
        """)
        #expect(try #require(activity.toNormalized(athleteTimeZone: nil)).isTrainer)
    }

    @Test("an activity without a time stream has no streams", arguments: ["[]", #"[{"type": "heartrate", "data": [120, 121]}]"#])
    func noStreams(json: String) throws {
        #expect(try IntervalsAdapter.parseStreams(Data(json.utf8), startDate: .now)?.time == nil)
    }

    @Test("points whose time is missing or goes back are left out, with their readings")
    func unorderedTime() throws {
        let json = #"[{"type": "time", "data": [0, 1, null, 3, 3, 2, 4]}, {"type": "heartrate", "data": [100, 101, 102, 103, 104, 105, 106]}]"#
        let streams = try #require(try IntervalsAdapter.parseStreams(Data(json.utf8), startDate: .now))
        #expect(streams.time == [0, 1, 3, 4])
        #expect(streams.heartRate == [100, 101, 103, 106])
    }

    @Test("a time far out of line doesn't crash or take the rest of the recording with it", arguments: ["1e300", "999999"])
    func strayTime(stray: String) throws {
        let json = #"[{"type": "time", "data": [0, 1, \#(stray), 3, 4]}]"#
        #expect(try IntervalsAdapter.parseStreams(Data(json.utf8), startDate: .now)?.time == [0, 1, 3, 4])
    }

    @Test("several stray times in a row don't take the rest of the recording with them", arguments: [0, 30])
    func strayTimes(before: Int) throws {
        let time = Array(0..<before) + [900_000, 900_001, 900_002] + Array(before..<60)
        let json = #"[{"type": "time", "data": \#(time)}, {"type": "heartrate", "data": \#(time)}]"#
        let streams = try #require(try IntervalsAdapter.parseStreams(Data(json.utf8), startDate: .now))
        #expect(streams.time == Array(0..<60))
        #expect(streams.heartRate == (0..<60).map(Double.init))
    }

    @Test("energy too large to count is left out instead of crashing", arguments: ["calories", "icu_joules"])
    func hugeEnergy(field: String) throws {
        let activity = try decode("""
        {"id": "i6", "type": "Ride", "elapsed_time": 60, "start_date": "2026-10-01T06:00:00Z", "\(field)": 1e300}
        """)
        #expect(try #require(activity.toNormalized(athleteTimeZone: nil)).calories == nil)
    }

    @Test("an Apple Watch recording is skipped because it already lives in Health, but isn't a Strava stub")
    func appleWatch() throws {
        let activity = try decode("""
        {"id": "i4", "source": "OAUTH_CLIENT", "type": "Run", "elapsed_time": 1800,
         "start_date": "2026-10-01T06:00:00Z", "device_name": "Watch7,1"}
        """)
        #expect(!activity.isStravaStub)
        #expect(activity.toNormalized(athleteTimeZone: nil) == nil)
    }
}
