//
//  SettingsView.swift
//  Relay
//

import SwiftUI
import SwiftData

struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    private let engine = SyncEngine.shared
    @State private var showingHistoricalSync = false

    var body: some View {
        @Bindable var bindable = appState
        NavigationStack {
            Form {
                Section("Connections") {
                    ForEach(ConnectionType.allCases.filter(\.isAvailable)) { SettingsConnectionRow(connection: $0) }
                }

                Section {
                    Toggle("Save new workouts", isOn: $bindable.autoSyncToHealthKit)
                        .tint(.accentColor)
                    NavigationLink("Which source wins") { SourcePrioritySettingsView() }
                } footer: {
                    Text("Relay looks for new workouts when you open it, and now and then in the background.")
                }

                Section {
                    Button("Sync now") {
                        dismiss()
                        Task { await engine.sync(appState: appState, context: modelContext) }
                    }
                    Button("Sync older workouts") { showingHistoricalSync = true }
                }
                .disabled(engine.isSyncing)

                #if DEBUG
                Section("Developer") {
                    NavigationLink("Health Inspector") { HealthInspectorView() }
                }
                #endif

                Section {
                    LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .confirmationDialog("Sync older workouts", isPresented: $showingHistoricalSync, titleVisibility: .visible) {
                ForEach([(label: "Last 90 days", days: 90), ("Last 6 months", 180), ("Last year", 365)], id: \.days) { option in
                    Button(option.label) {
                        BackgroundSyncTask.shared.startHistoricalSync(days: option.days, label: option.label,
                                                                      appState: appState, context: modelContext)
                        dismiss()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Saves your Intervals.icu workouts from this period to Apple Health. It keeps going if you leave Relay, with progress on the Lock Screen.")
            }
        }
    }
}
