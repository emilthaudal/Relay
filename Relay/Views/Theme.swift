//
//  Theme.swift
//  Relay
//
//  Colours and the few shapes every screen shares. See DESIGN.md.
//

import SwiftUI

extension Color {
    static let page = dynamic(light: 0xFFFFFF, dark: 0x131118)
    static let ink = dynamic(light: 0x1B1823, dark: 0xF3F1F7)
    static let quiet = dynamic(light: 0x6F6A7C, dark: 0x9690A4)
    static let hairline = dynamic(light: 0xECEAF1, dark: 0x2A2633)
    static let accentSoft = dynamic(light: 0xC3B2F2, dark: 0x5A4896)
    static let problem = dynamic(light: 0xC2540A, dark: 0xFF9F5A)

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

/// A sentence in ink, followed by more in grey at the same size.
struct TwoTone: View {
    let lead: String
    let rest: String

    var body: some View {
        Text("\(Text(lead).foregroundStyle(Color.ink)) \(Text(rest).foregroundStyle(Color.quiet))")
            .font(.title.weight(.semibold))
            .tracking(-0.5)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The app icon's two circles and the line between them.
struct RelayLine: View {
    /// How much has arrived, 0 to 1. Nil while that isn't known yet.
    let progress: Double?
    var hasProblem = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            circle(progress == 0 || progress == nil ? .accentColor : .accentSoft)
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.hairline)
                if let progress {
                    Rectangle()
                        .fill(LinearGradient(colors: [.accentSoft, .accentColor], startPoint: .leading, endPoint: .trailing))
                        .scaleEffect(x: min(max(progress, 0), 1), anchor: .leading)
                } else if !reduceMotion {
                    travelling
                }
            }
            .frame(height: 4)
            .clipped()
            circle(hasProblem ? .problem : (progress ?? 0) >= 1 ? .accentColor : .hairline)
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.5, bounce: 0), value: progress)
        .accessibilityHidden(true)
    }

    private func circle(_ color: Color) -> some View {
        Circle().strokeBorder(color, lineWidth: 5).frame(width: 18, height: 18)
    }

    private var travelling: some View {
        GeometryReader { proxy in
            Rectangle()
                .fill(LinearGradient(colors: [.accentColor.opacity(0), .accentColor], startPoint: .leading, endPoint: .trailing))
                .frame(width: proxy.size.width * 0.4)
                .phaseAnimator([false, true]) { view, across in
                    view.offset(x: across ? proxy.size.width : -proxy.size.width * 0.4)
                } animation: { across in
                    across ? .easeInOut(duration: 1.1) : nil
                }
        }
    }
}

/// A workout's power or heart rate from start to end, scaled to fill the height.
struct TraceShape: Shape {
    let values: [Double]
    var closed = false

    nonisolated func path(in rect: CGRect) -> Path {
        guard values.count > 1, let low = values.min(), let high = values.max(), high > low else { return Path() }
        var path = Path()
        path.addLines(values.enumerated().map { index, value in
            CGPoint(x: rect.minX + rect.width * Double(index) / Double(values.count - 1),
                    y: rect.maxY - rect.height * (value - low) / (high - low))
        })
        if closed {
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.closeSubpath()
        }
        return path
    }
}

struct PrimaryButton: View {
    let title: String
    var isBusy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if isBusy { ProgressView() } else { Text(title).font(.body.weight(.semibold)) }
            }
            .foregroundStyle(Color.page)
            .frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(isBusy)
    }
}

extension TimeInterval {
    /// "1h 5m"
    var shortDuration: String {
        Duration.seconds(self < 60 ? 60 : self).formatted(.units(allowed: [.hours, .minutes], width: .narrow))
    }
}

extension Double {
    /// Metres as "32.4 km"
    var kilometers: String {
        "\((self / 1000).formatted(.number.precision(.fractionLength(1)))) km"
    }
}
