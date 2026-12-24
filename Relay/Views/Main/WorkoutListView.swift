//
//  WorkoutListView.swift
//  Relay
//
//  Home: whether everything is in Apple Health, then every workout with a total per month.
//

import SwiftUI
import SwiftData

struct WorkoutListView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \WorkoutRecord.startDate, order: .reverse, sectionBy: \WorkoutRecord.monthKey)
    private var months: SectionedResults<WorkoutRecord, String>

    private let engine = SyncEngine.shared
    @State private var path: [WorkoutRecord] = []
    @State private var showingSettings = false

    var body: some View {
        NavigationStack(path: $path) {
            List {
                SyncStatusView(engine: engine, isEmpty: months.isEmpty, connect: { showingSettings = true })
                    .plainRow()
                    .padding(.top, 8)
                    .padding(.bottom, 16)
                // SwiftData sorts the sections by key, oldest first, whatever the query's order.
                ForEach(months.reversed()) { month in
                    Section {
                        ForEach(month) { workout in
                            // A button, because a NavigationLink adds a chevron to every row.
                            Button { path.append(workout) } label: { WorkoutRow(workout: workout) }
                                .buttonStyle(RowButtonStyle())
                                .plainRow()
                        }
                    } header: {
                        MonthHeader(key: month.title, workouts: Array(month))
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Color.page)
            .refreshable { await engine.sync(appState: appState, context: modelContext) }
            .navigationTitle("Relay")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Settings", systemImage: "gearshape") { showingSettings = true }
                }
            }
            .navigationDestination(for: WorkoutRecord.self) { WorkoutDetailView(workout: $0) }
            .sheet(isPresented: $showingSettings) { SettingsView() }
        }
        .task(id: engine.isSyncing) {
            if !engine.isSyncing { await engine.loadTraces(context: modelContext) }
        }
        #if DEBUG
        .task {
            switch UserDefaults.standard.string(forKey: "relay-screen") {
            case "settings": showingSettings = true
            case "workout": if let first = months.last?.first { path = [first] }
            case "syncing": engine.pretend(.init(saved: 8, total: 13))
            case "checking": engine.pretend(.init(saved: 0, total: 0))
            case "problem": engine.pretend(nil, error: AdapterError.networkError("The Internet connection appears to be offline."))
            default: break
            }
        }
        #endif
    }
}

private extension View {
    func plainRow() -> some View {
        listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
            .listRowBackground(Color.page)
            .listRowSeparator(.hidden)
    }
}

/// Answers on touch-down, without moving anything.
private struct RowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.5 : 1)
            .animation(.easeOut(duration: configuration.isPressed ? 0 : 0.2), value: configuration.isPressed)
    }
}

// MARK: - Status

private struct SyncStatusView: View {
    let engine: SyncEngine
    let isEmpty: Bool
    let connect: () -> Void
    @Environment(AppState.self) private var appState
    @Query(filter: #Predicate<SyncRecord> { $0.stateRaw == "failed" }) private var failed: [SyncRecord]
    // An upload that was cut off stays "uploading" until the next sync.
    @Query(filter: #Predicate<SyncRecord> { $0.stateRaw == "pending" || $0.stateRaw == "uploading" }) private var waiting: [SyncRecord]

    private var isConnected: Bool { appState.enabledConnections.isSuperset(of: [.healthKit, .intervals]) }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            TimelineView(.everyMinute) { context in
                let sentence = sentence(now: context.date)
                TwoTone(lead: sentence.lead, rest: sentence.rest)
                    .monospacedDigit()
                    .contentTransition(.opacity)
            }
            RelayLine(progress: lineProgress, hasProblem: !engine.isSyncing && hasProblem)
            if !isConnected, !engine.isSyncing {
                PrimaryButton(title: "Finish connecting", action: connect)
            }
            ForEach(notices, id: \.self) { notice in
                Text(notice).font(.footnote).foregroundStyle(Color.quiet)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var hasProblem: Bool { engine.lastError != nil || !failed.isEmpty }

    private var lineProgress: Double? {
        if engine.isSyncing {
            guard let progress = engine.progress, progress.total > 0 else { return nil }
            return Double(progress.done) / Double(progress.total)
        }
        return !hasProblem && waiting.isEmpty && isConnected && appState.lastSyncDate != nil ? 1 : 0
    }

    private func sentence(now: Date) -> (lead: String, rest: String) {
        if engine.isSyncing {
            guard let progress = engine.progress, progress.total > 0 else {
                return ("Checking.", "Looking for workouts that aren't in Apple Health yet.")
            }
            return ("Moving \(min(progress.done + 1, progress.total)) of \(progress.total).", "They're on their way to Apple Health.")
        }
        if !isConnected { return ("Almost ready.", "Relay needs both Intervals.icu and Apple Health.") }
        if !failed.isEmpty {
            return ("\(failed.count) \(failed.count == 1 ? "workout" : "workouts") didn't arrive.", "Relay tries again at the next sync.")
        }
        if engine.lastError != nil { return ("Couldn't check.", "Relay tries again at the next sync.") }
        guard let last = appState.lastSyncDate else { return ("Ready.", "Pull down to look for workouts.") }
        let ago = now.timeIntervalSince(last) < 60 ? "just now" : last.formatted(.relative(presentation: .named))
        if isEmpty { return ("No workouts yet.", "Relay checked \(ago).") }
        if !appState.autoSyncToHealthKit { return ("Saving is off.", "Relay checked \(ago), but doesn't save to Apple Health.") }
        if !waiting.isEmpty { return ("\(waiting.count) not in Apple Health yet.", "Relay checked \(ago).") }
        return ("All in Apple Health.", "Relay checked \(ago).")
    }

    private var notices: [String] {
        var notices: [String] = []
        if failed.isEmpty, !engine.isSyncing, let error = engine.lastError { notices.append(error.localizedDescription) }
        if engine.skippedFromStrava > 0 {
            notices.append("Skipped \(engine.skippedFromStrava) from Strava, which doesn't let Intervals.icu share them. Connect your bike computer or Zwift to Intervals.icu directly to include them.")
        }
        if engine.heldBackBeforeHealthAccess > 0, let from = engine.healthReadableFrom {
            notices.append("\(engine.heldBackBeforeHealthAccess) from before \(from.formatted(date: .abbreviated, time: .omitted)) weren't saved, because Relay can't see that far back in Apple Health. To include them, allow all data in Settings → Health → Data Access & Devices → Relay.")
        }
        return notices
    }
}

// MARK: - Months and rows

private struct MonthHeader: View {
    let key: String
    let workouts: [WorkoutRecord]

    var body: some View {
        let distance = workouts.reduce(0) { $0 + ($1.distance ?? 0) }
        let duration = workouts.reduce(0) { $0 + $1.duration }
        let title = Text(WorkoutRecord.monthTitle(for: key)).foregroundStyle(Color.quiet)
        let total = Text(distance > 0 ? distance.kilometers : duration.shortDuration).foregroundStyle(Color.ink)
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                title
                Spacer()
                total
            }
            VStack(alignment: .leading) {
                title
                total
            }
        }
        .font(.title3.weight(.semibold))
        .monospacedDigit()
        .textCase(nil)
        .padding(.top, 24)
        .padding(.bottom, 8)
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

private struct WorkoutRow: View {
    let workout: WorkoutRecord
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(workout.name)
                    .foregroundStyle(Color.ink)
                    .lineLimit(textSize.isAccessibilitySize ? 3 : 1)
                Text(details)
                    .font(.footnote)
                    .foregroundStyle(Color.quiet)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
            switch workout.syncState {
            case .failed: Text("Not saved").font(.footnote).foregroundStyle(Color.problem)
            case .pending: Text("Waiting").font(.footnote).foregroundStyle(Color.quiet)
            case .uploading: Text("Saving").font(.footnote).foregroundStyle(Color.accentColor)
            case .synced, .source:
                if let trace = workout.trace {
                    TraceShape(values: trace.values)
                        .stroke(Color.accentSoft, style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
                        .frame(width: 72, height: 28)
                        .accessibilityHidden(true)
                }
            }
        }
        .padding(.vertical, 12)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    private var details: String {
        var parts = [workout.startDate.formatted(.dateTime.weekday(.abbreviated).day()), workout.duration.shortDuration]
        if let distance = workout.distance, distance > 0 { parts.append(distance.kilometers) }
        return parts.joined(separator: " · ")
    }
}
