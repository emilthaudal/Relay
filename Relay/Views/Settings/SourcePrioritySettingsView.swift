//
//  SourcePrioritySettingsView.swift
//  Relay
//
//  Re-accessible from Settings. Reuses SourcePriorityContent; persists immediately.
//

import SwiftUI

struct SourcePrioritySettingsView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        SourcePriorityContent()
            .environment(appState)
            .navigationTitle("Which source wins")
            .navigationBarTitleDisplayMode(.inline)
    }
}

struct SourcePriorityContent: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        List {
            ForEach(SportType.allCases) { sport in
                Section(sport.displayName) {
                    let sources = appState.sourcePriority(for: sport)
                    ForEach(sources.indices, id: \.self) { index in
                        HStack {
                            Text("\(index + 1)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 20)
                            Text(sources[index].displayName)
                        }
                    }
                    .onMove { from, to in
                        var updated = sources
                        updated.move(fromOffsets: from, toOffset: to)
                        appState.setSourcePriority(updated, for: sport)
                    }
                }
            }
        }
        .environment(\.editMode, .constant(.active))
    }
}
