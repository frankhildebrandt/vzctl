import NativeToolsKit
import SupervisorKit
import SwiftUI

struct WorkspacePalette {
    let accent, canvas, surface, raised, line, ink, muted: Color
    let positive, warning, danger, console: Color

    init(scheme: ColorScheme, theme: NativeTheme = .system, contrast: ColorSchemeContrast = .standard) {
        let dark = scheme == .dark
        switch theme {
        case .businessGray: accent = dark ? Color(rgb: 0xb9c6d6) : Color(rgb: 0x435369)
        case .crt: accent = dark ? Color(rgb: 0x86df99) : Color(rgb: 0x276d37)
        case .hotPink: accent = dark ? Color(rgb: 0xff96c2) : Color(rgb: 0xab2362)
        default: accent = dark ? Color(rgb: 0xbda2ff) : Color(rgb: 0x6040b2)
        }
        canvas = Color(rgb: dark ? 0x191b26 : 0xf3f3f8)
        surface = Color(rgb: dark ? 0x252835 : 0xffffff)
        raised = Color(rgb: dark ? 0x303443 : 0xeaeaf2)
        if contrast == .increased {
            line = Color(rgb: dark ? 0x8c90a2 : 0x73788a)
        } else {
            line = Color(rgb: dark ? 0x484c60 : 0xcfd1df)
        }
        ink = Color(rgb: dark ? 0xf0f0f6 : 0x262836)
        muted = Color(rgb: dark ? 0xb5b8c9 : 0x595e72)
        positive = Color(rgb: dark ? 0x8bdda3 : 0x246842)
        warning = Color(rgb: dark ? 0xf1c273 : 0x855400)
        danger = Color(rgb: dark ? 0xffa4a4 : 0xab3039)
        console = Color(rgb: dark ? 0x171924 : 0xf5f5fa)
    }
}

private extension Color {
    init(rgb: UInt32) {
        self.init(.sRGB, red: Double((rgb >> 16) & 255) / 255,
                  green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

extension EnvironmentValues {
    @Entry var workspacePalette = WorkspacePalette(scheme: .light)
}

private struct WorkspaceAppearance: ViewModifier {
    let theme: NativeTheme
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let palette = WorkspacePalette(scheme: theme.scheme ?? systemScheme, theme: theme, contrast: contrast)
        content
            .environment(\.workspacePalette, palette)
            .environment(\.nativeToolTheme, theme)
            .tint(palette.accent)
            .background(palette.canvas)
            .preferredColorScheme(theme.scheme)
    }
}

private struct WorkspacePanel: ViewModifier {
    let padding: CGFloat
    @Environment(\.workspacePalette) private var palette

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.line, lineWidth: 1).allowsHitTesting(false) }
    }
}

/// Buttons that delete or remove something share the danger colour on every
/// page. macOS draws bordered button labels with the tint, not the foreground.
private struct DestructiveAction: ViewModifier {
    @Environment(\.workspacePalette) private var palette
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        content.tint(palette.danger).foregroundStyle(enabled ? palette.danger : palette.muted.opacity(0.6))
    }
}

extension View {
    func destructiveAction() -> some View { modifier(DestructiveAction()) }
    func workspaceAppearance(_ theme: NativeTheme) -> some View { modifier(WorkspaceAppearance(theme: theme)) }
    func workspacePanel(padding: CGFloat = 16) -> some View { modifier(WorkspacePanel(padding: padding)) }
    /// Grouped form on the workspace canvas. The system form background is a
    /// warm grey that does not match the palette.
    func workspaceForm() -> some View { formStyle(.grouped).scrollContentBackground(.hidden) }
    /// Table on the workspace canvas. Alternating system row colours turn
    /// almost black on the dark palette, so rows stay uniform.
    func workspaceTable() -> some View { tableStyle(.inset(alternatesRowBackgrounds: false)).scrollContentBackground(.hidden) }
}

struct WorkspaceStatusPill: View {
    let title: String
    let symbol: String
    let color: Color

    var body: some View {
        Label(title, systemImage: symbol)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(color.opacity(0.10), in: Capsule())
    }
}
