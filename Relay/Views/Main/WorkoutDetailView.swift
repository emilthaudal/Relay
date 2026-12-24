//
//  WorkoutDetailView.swift
//  Relay
//
//  One workout: its curve, its numbers and whether it's in Apple Health.
//

import SwiftUI
import SwiftData

struct WorkoutDetailView: View {
    let workout: WorkoutRecord

    @Environment(\.modelContext) private var modelContext
    private let engine = SyncEngine.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                TwoTone(lead: workout.name.last?.isPunctuation == true ? workout.name : workout.name + ".", rest: subtitle)
                if let trace = workout.trace { curve(trace) }
                Text("\(Text(headline.value).font(.system(size: 56, weight: .semibold)).tracking(-2)) \(Text(headline.unit).font(.title3).foregroundStyle(Color.quiet))")
                numbers
                status
            }
            .monospacedDigit()
            .foregroundStyle(Color.ink)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        }
        .background(Color.page)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var subtitle: String {
        let day = workout.startDate.formatted(.dateTime.weekday(.wide).day().month(.wide))
        return workout.deviceName.map { "\(day), on \($0.capitalizedIfShouting)." } ?? "\(day)."
    }

    private var headline: (value: String, unit: String) {
        if let distance = workout.distance, distance > 0 {
            return ((distance / 1000).formatted(.number.precision(.fractionLength(1))), "km")
        }
        return ((workout.duration / 60).formatted(.number.precision(.fractionLength(0))), "min")
    }

    // MARK: - Curve

    private func curve(_ trace: WorkoutTrace) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            let gradient = LinearGradient(colors: [.accentSoft, .accentColor], startPoint: .leading, endPoint: .trailing)
            ZStack {
                TraceShape(values: trace.values, closed: true).fill(gradient).opacity(0.18)
                TraceShape(values: trace.values).stroke(gradient, style: StrokeStyle(lineWidth: 2.5, lineJoin: .round))
            }
            .frame(height: 176)
            .padding(.horizontal, -20)
            Text(trace.kind == .power ? "Power from start to finish" : "Heart rate from start to finish")
                .font(.footnote)
                .foregroundStyle(Color.quiet)
        }
        .accessibilityHidden(true)
    }

    // MARK: - Numbers

    private var numbers: some View {
        LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                  alignment: .leading, spacing: 20) {
            ForEach(metrics, id: \.label) { metric in
                VStack(alignment: .leading, spacing: 2) {
                    Text(metric.label).font(.footnote).foregroundStyle(Color.quiet)
                    Text(metric.value).font(.title3)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private var metrics: [(label: String, value: String)] {
        func whole(_ value: Double?, _ unit: String) -> String? {
            value.flatMap { $0 > 0 ? "\($0.formatted(.number.precision(.fractionLength(0)))) \(unit)" : nil }
        }
        let isRide = workout.sportType.isCycling
        let all: [(String, String?)] = [
            ("Time", workout.duration.shortDuration),
            (isRide ? "Average speed" : "Average pace", workout.avgSpeed.flatMap { isRide ? speed($0) : pace($0) }),
            ("Average power", whole(workout.avgPower, "W")),
            ("Normalized power", whole(workout.normalizedPower, "W")),
            ("Average heart rate", whole(workout.avgHeartRate, "bpm")),
            ("Highest heart rate", whole(workout.maxHeartRate, "bpm")),
            ("Average cadence", whole(workout.avgCadence, isRide ? "rpm" : "spm")),
            ("Climb", whole(workout.elevationGain, "m")),
            ("Energy", whole(workout.calories.map(Double.init), "kcal")),
        ]
        return all.compactMap { label, value in value.map { (label, $0) } }
    }

    private func speed(_ metersPerSecond: Double) -> String {
        "\((metersPerSecond * 3.6).formatted(.number.precision(.fractionLength(1)))) km/h"
    }

    private func pace(_ metersPerSecond: Double) -> String? {
        guard metersPerSecond > 0 else { return nil }
        return "\(Duration.seconds(1000 / metersPerSecond).formatted(.time(pattern: .minuteSecond))) /km"
    }

    // MARK: - Status

    private var healthSync: SyncRecord? { workout.syncRecords.first { $0.connection == .healthKit } }

    @ViewBuilder
    private var status: some View {
        let comesFromIntervals = workout.uploadSource != nil
        VStack(alignment: .leading, spacing: 20) {
            Divider().overlay(Color.hairline)
            switch healthSync?.state {
            case .source:
                line("In Apple Health.", comesFromIntervals ? "Another app saved it, so Relay left it alone." : "It was recorded there.")
            case .synced:
                line("In Apple Health.", "It came from Intervals.icu.")
            case .failed:
                line("Not saved.", healthSync?.errorMessage ?? "Relay tries again at the next sync.")
                save
            case .pending, .uploading, nil:
                line("Not in Apple Health yet.", "Relay saves it at the next sync.")
                save
            }
        }
        .padding(.top, 8)
    }

    private func line(_ lead: String, _ rest: String) -> some View {
        Text("\(Text(lead).foregroundStyle(Color.ink)) \(Text(rest).foregroundStyle(Color.quiet))")
    }

    private var save: some View {
        PrimaryButton(title: "Save now", isBusy: engine.isSyncing) {
            Task { await engine.exportWorkout(record: workout, to: .healthKit, context: modelContext) }
        }
    }
}

private extension String {
    /// Intervals.icu reports some devices in capitals: "ZWIFT", "HAMMERHEAD Karoo".
    var capitalizedIfShouting: String {
        split(separator: " ").map { $0.count > 3 && $0.allSatisfy { $0.isUppercase } ? $0.capitalized : String($0) }.joined(separator: " ")
    }
}
