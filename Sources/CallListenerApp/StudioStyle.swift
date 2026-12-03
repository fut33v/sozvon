import AppKit
import SwiftUI

enum Studio {
    static let canvas = adaptive(0xFAF9F5, 0x1C1D1B)
    static let rail = adaptive(0xEFEEE8, 0x171816)
    static let well = adaptive(0xF1F0EA, 0x262724)
    static let line = adaptive(0xDDDCD3, 0x363732)
    static let ink = adaptive(0x252621, 0xF4F1E9)
    static let muted = adaptive(0x62625A, 0xB4B3A8)
    static let accent = adaptive(0xAA3521, 0xFF9278)
    static let onAccent = adaptive(0xFFFFFF, 0x271612)
    static let accentWash = adaptive(0xF5E5DC, 0x35231E)
    static let signal = adaptive(0x3D735B, 0x92C5A8)
    static let signalWash = adaptive(0xE2EAE1, 0x24352B)
    static let warning = adaptive(0x875718, 0xECAA63)

    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255,
                alpha: 1
            )
        })
    }
}

struct StudioRule: View {
    var body: some View {
        Rectangle()
            .fill(Studio.line)
            .frame(height: 1)
            .accessibilityHidden(true)
    }
}

struct StudioMark: View {
    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array([6.0, 12, 18, 12, 6].enumerated()), id: \.offset) { _, height in
                Capsule().frame(width: 2, height: height)
            }
        }
        .foregroundStyle(Studio.onAccent)
        .frame(width: 34, height: 34)
        .background(Studio.accent, in: RoundedRectangle(cornerRadius: 9))
        .accessibilityHidden(true)
    }
}

struct StudioRecordButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 12)
            .frame(height: 32)
            .foregroundStyle(isEnabled ? Studio.onAccent : Studio.muted)
            .background(isEnabled ? Studio.accent : Studio.well, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Studio.onAccent.opacity(isHovered && isEnabled ? 0.35 : 0))
            }
            .opacity(configuration.isPressed ? 0.84 : 1)
            .onHover { isHovered = $0 }
    }
}

struct StudioSessionButtonStyle: ButtonStyle {
    let isSelected: Bool
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? Studio.accentWash : isHovered || configuration.isPressed ? Studio.well : .clear)
            }
            .overlay(alignment: .leading) {
                if isSelected {
                    Capsule()
                        .fill(Studio.accent)
                        .frame(width: 2, height: 20)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
    }
}
