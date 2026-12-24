//
//  OnboardingView.swift
//  Relay
//
//  Three steps on one screen: what Relay does, Apple Health, Intervals.icu. The relay line
//  fills along the way.
//

import SwiftUI

struct OnboardingView: View {
    private enum Step: Int { case welcome, health, intervals }

    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var step = Step.welcome
    @State private var isBusy = false
    @State private var errorMessage: String?
    @State private var showingCredentials = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                RelayLine(progress: Double(step.rawValue) / 2)
                    .padding(.top, 48)
                TwoTone(lead: text.lead, rest: text.rest)
                    .id(step)
                    .transition(reduceMotion ? .opacity : .asymmetric(insertion: .offset(x: 24).combined(with: .opacity), removal: .opacity))
                if let errorMessage {
                    Text(errorMessage).font(.footnote).foregroundStyle(Color.problem)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 12) {
                PrimaryButton(title: text.button, isBusy: isBusy, action: next)
                Button("Not now") { step == .health ? go(to: .intervals) : finish() }
                    .frame(minHeight: 44)
                    .opacity(step == .welcome ? 0 : 1)
                    .disabled(step == .welcome || isBusy)
            }
            .padding(20)
            .background(Color.page)
        }
        .background(Color.page)
        .sheet(isPresented: $showingCredentials) {
            IntervalsCredentialsView {
                appState.connect(.intervals)
                finish()
            }
        }
        #if DEBUG
        .onAppear { step = Step(rawValue: UserDefaults.standard.integer(forKey: "relay-step")) ?? .welcome }
        #endif
    }

    private var text: (lead: String, rest: String, button: String) {
        switch step {
        case .welcome:
            ("Your rides, in Apple Health.", "Relay copies them from Intervals.icu with everything your bike computer recorded.", "Get Started")
        case .health:
            ("First, Apple Health.", "Relay saves workouts there, and reads the ones you have so nothing is added twice. Choose all data when asked.", "Allow Access")
        case .intervals:
            ("Then, Intervals.icu.", "Sign in with your athlete ID and API key. They stay on this iPhone.", "Connect")
        }
    }

    private func next() {
        errorMessage = nil
        switch step {
        case .welcome: go(to: .health)
        case .health:
            run {
                try await HealthKitAdapter().authenticate()
                appState.connect(.healthKit)
                go(to: .intervals)
            }
        case .intervals:
            run {
                // Signed in before a reinstall: the Keychain still has it.
                let adapter = IntervalsAdapter()
                if await adapter.isConnected, (try? await adapter.authenticate()) != nil {
                    appState.connect(.intervals)
                    finish()
                } else {
                    showingCredentials = true
                }
            }
        }
    }

    private func run(_ work: @escaping () async throws -> Void) {
        isBusy = true
        Task {
            do { try await work() } catch { errorMessage = error.localizedDescription }
            isBusy = false
        }
    }

    private func go(to next: Step) {
        withAnimation(.spring(duration: 0.4, bounce: 0)) { step = next }
    }

    private func finish() { appState.onboardingCompleted = true }
}
