import SwiftUI
import AppKit

/// Shared chrome for floating palettes and modals: themed surface, crisp hairline
/// border, native Dark top highlight, and clean shadow (no muddy Paper smudge).
private struct PaletteSurface: ViewModifier {
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let isPaperLight = settings.theme == .paper && colorScheme == .light
        let borderColor: Color = colorScheme == .dark
            ? Color.white.opacity(0.10)
            : (isPaperLight ? Color(red: 110/255, green: 85/255, blue: 45/255).opacity(0.18) : Color.black.opacity(0.10))
        let shadowColor: Color = isPaperLight
            ? Color(red: 60/255, green: 40/255, blue: 10/255).opacity(0.15)
            : Color.black.opacity(colorScheme == .dark ? 0.45 : 0.18)

        return content
            .background(settings.surfaceStyle, in: shape)
            .overlay(shape.strokeBorder(borderColor, lineWidth: 0.75))
            .clipShape(shape)
            .shadow(color: shadowColor, radius: 18, y: 8)
    }
}

/// Shared keycap badge used across Shortcuts and Command Palette.
struct PaletteKeycap: View {
    let text: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(text)
            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
            .foregroundStyle(.primary.opacity(0.84))
            .padding(.horizontal, text.count == 1 ? 6 : 7)
            .frame(minWidth: 22, minHeight: 21)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.055))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.11), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.22 : 0.06), radius: 0, y: 0.75)
    }
}

/// Unified, legible footer hint strip shared by every floating palette.
struct PaletteFooter: View {
    let hints: [(keys: String, label: String)]
    var trailing: String? = nil

    var body: some View {
        HStack(spacing: 16) {
            if trailing == nil { Spacer(minLength: 0) }
            ForEach(Array(hints.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 5) {
                    Text(item.keys)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.78))
                    Text(item.label)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if let trailing, !trailing.isEmpty {
                Text(trailing)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }
}

extension View {
    /// Apply the themed floating-palette chrome.
    func paletteSurface() -> some View { modifier(PaletteSurface()) }
}
