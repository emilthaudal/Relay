//
//  DemoData.swift
//  Relay
//
//  Debug builds only. `-relay-demo <count>` opens Relay with made-up workouts in memory, for
//  screenshots and for trying long lists. Nothing is synced or stored.
//

#if DEBUG
import Foundation
import SwiftData

enum DemoData {
    static let count = UserDefaults.standard.integer(forKey: "relay-demo")

    private static let rides: [(name: String, sport: SportType, minutes: Double, km: Double, watts: Double)] = [
        ("Sweet spot 3x12", .virtualRide, 65, 32.4, 214),
        ("Coast and back", .ride, 161, 68.0, 178),
        ("Lunch run", .run, 31, 5.8, 0),
        ("Tempo hour", .virtualRide, 60, 30.2, 226),
        ("Evening loop", .ride, 82, 38.7, 189),
        ("Recovery spin", .virtualRide, 46, 21.5, 131),
        ("Forest gravel", .ride, 124, 47.3, 184),
        ("Short hills", .ride, 71, 26.9, 203),
    ]

    static func fill(_ context: ModelContext) {
        let state = AppState()
        state.onboardingCompleted = true
        state.enabledConnections = [.healthKit, .intervals]
        state.lastSyncDate = Date(timeIntervalSinceNow: -20 * 60)
        context.insert(state)

        for index in 0..<count {
            let ride = rides[index % rides.count]
            let record = WorkoutRecord(startDate: Date(timeIntervalSinceNow: -Double(index) * 2.3 * 86400 - 5 * 3600),
                                       duration: ride.minutes * 60, sportType: ride.sport, name: ride.name)
            record.distance = ride.km * 1000
            record.avgSpeed = ride.km * 1000 / (ride.minutes * 60)
            record.avgHeartRate = 148
            record.maxHeartRate = 176
            record.calories = Int(ride.minutes * 11)
            record.elevationGain = ride.km * 8.5
            if ride.watts > 0 {
                record.avgPower = ride.watts
                record.normalizedPower = ride.watts * 1.06
                record.avgCadence = 87
                record.deviceName = ride.sport == .virtualRide ? "Zwift" : "Karoo"
            }
            record.traceKindRaw = (ride.watts > 0 ? WorkoutTrace.Kind.power : .heartRate).rawValue
            record.traceValues = curve(index % rides.count)
            context.insert(record)
            let connections: [ConnectionType] = ride.watts > 0 ? [.healthKit, .intervals] : [.healthKit]
            for connection in connections {
                let sync = SyncRecord(connection: connection, externalID: UUID().uuidString,
                                      state: connection == .healthKit && ride.watts > 0 ? .synced : .source)
                sync.workout = record
                context.insert(sync)
            }
        }
        try? context.save()
    }

    /// Intervals, long climbs or a steady effort, with the same noise every time.
    private static func curve(_ ride: Int) -> [Double] {
        var seed = UInt64(ride * 7919 + 17)
        return (0..<WorkoutTrace.points).map { point in
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let noise = Double(seed >> 40) / Double(1 << 24) - 0.5
            let t = Double(point) / Double(WorkoutTrace.points)
            let ends = min(1, t * 9, (1 - t) * 9)
            let base: Double = switch ride {
            case 0: Int(t * 7).isMultiple(of: 2) ? 130 : 262
            case 3: t > 0.15 && t < 0.88 ? 246 : 140
            case 2: 128 + 34 * t
            case 5: 134
            default: 185 + 62 * sin(t * Double(8 + ride * 2)) + 24 * sin(t * 31)
            }
            return base * (0.55 + 0.45 * ends) + noise * (ride == 2 ? 6 : 26)
        }
    }
}
#endif
