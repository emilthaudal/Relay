//
//  RelayApp.swift
//  Relay
//
//  App entry point. Sets up SwiftData container and routes to onboarding or main UI.
//

import SwiftUI
import SwiftData

@main
struct RelayApp: App {

    let container: ModelContainer

    init() {
        let schema = Schema([WorkoutRecord.self, SyncRecord.self, AppState.self])
        #if DEBUG
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: DemoData.count > 0)
        #else
        let config = ModelConfiguration(schema: schema)
        #endif
        do {
            container = try ModelContainer(for: schema, configurations: config)
        } catch {
            // Schema migration failed (e.g. new non-optional attribute on existing store).
            // Delete the store and recreate — all data can be re-synced from connected services.
            let storeURL = config.url
            try? FileManager.default.removeItem(at: storeURL)
            // Also remove SQLite WAL/SHM sidecars (named "default.store-wal", etc.)
            let dir = storeURL.deletingLastPathComponent()
            let base = storeURL.lastPathComponent
            for suffix in ["-wal", "-shm"] {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(base + suffix))
            }
            do {
                container = try ModelContainer(for: schema, configurations: config)
            } catch {
                fatalError("Failed to create ModelContainer: \(error)")
            }
        }

        #if DEBUG
        if DemoData.count > 0 { DemoData.fill(container.mainContext) }
        #endif
        KeychainHelper.allowReadingWhileLocked()

        #if os(iOS)
        BackgroundSyncTask.shared.registerHandlers(container: container)
        BackgroundSyncTask.shared.scheduleNextRefresh()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .modelContainer(container)
        }
    }
}

// MARK: - Root routing view

private struct RootView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Query private var appStates: [AppState]

    private var appState: AppState? { appStates.first }

    /// Opening the app syncs when the last sync is older than this.
    private let foregroundSyncInterval: TimeInterval = 15 * 60

    var body: some View {
        Group {
            if let appState {
                if appState.onboardingCompleted, !showsOnboarding {
                    WorkoutListView()
                        .environment(appState)
                } else {
                    OnboardingView()
                        .environment(appState)
                }
            } else {
                Color.page
                    .onAppear { ensureAppState() }
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .active:
                syncIfStale()
            case .background:
                #if os(iOS)
                BackgroundSyncTask.shared.scheduleNextRefresh()
                #endif
            default:
                break
            }
        }
        #if DEBUG
        .task(id: appState == nil) {
            if let appState { await Autopilot.run(appState: appState, context: modelContext) }
        }
        #endif
        .onChange(of: appState?.onboardingCompleted) { _, completed in
            if completed == true { syncIfStale() }
        }
        .onChange(of: appState?.enabledConnectionsRaw) { syncIfStale() }
    }

    /// For screenshots: `-relay-screen onboarding`.
    private var showsOnboarding: Bool {
        #if DEBUG
        UserDefaults.standard.string(forKey: "relay-screen") == "onboarding"
        #else
        false
        #endif
    }

    private func syncIfStale() {
        #if DEBUG
        if Autopilot.isActive { return }
        #endif
        guard let appState, appState.onboardingCompleted else { return }
        if let last = appState.lastSyncDate, Date().timeIntervalSince(last) < foregroundSyncInterval { return }
        Task {
            // After an update adds Health types, ask for them before syncing. Shows nothing
            // when every type has been answered already.
            if appState.enabledConnections.contains(.healthKit) {
                try? await HealthKitAdapter().authenticate()
            }
            await SyncEngine.shared.sync(appState: appState, context: modelContext)
        }
    }

    /// Insert an AppState row on first launch so RootView can route correctly.
    private func ensureAppState() {
        let descriptor = FetchDescriptor<AppState>()
        let count = (try? modelContext.fetchCount(descriptor)) ?? 0
        if count == 0 {
            modelContext.insert(AppState())
        }
    }
}
