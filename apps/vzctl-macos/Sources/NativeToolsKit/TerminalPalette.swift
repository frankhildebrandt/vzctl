import AppKit
import SupervisorKit
import SwiftTerm
import SwiftUI

/// Concrete terminal colors for a workspace theme. They match WorkspacePalette;
/// the ANSI colors are xterm's defaults.
struct TerminalPalette: Equatable {
    let background: UInt32
    let foreground: UInt32
    let accent: UInt32
    let selectedText: UInt32
    let isDark: Bool

    init(theme: NativeTheme, colorScheme: ColorScheme) {
        switch theme {
        case .system: isDark = colorScheme == .dark
        case .light, .businessGray: isDark = false
        case .dark, .crt, .hotPink: isDark = true
        }
        background = isDark ? 0x191b26 : 0xf3f3f8
        foreground = isDark ? 0xf0f0f6 : 0x262836
        selectedText = isDark ? 0x191b26 : 0xffffff
        accent = switch theme {
        case .crt: 0x86df99
        case .hotPink: 0xff96c2
        case .businessGray: 0x435369
        case .system, .light, .dark: isDark ? 0xbda2ff : 0x6040b2
        }
    }

    static func color(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(rgb >> 16 & 255) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    static let ansi: [SwiftTerm.Color] = [
        0x2e3436, 0xcc0000, 0x4e9a06, 0xc4a000, 0x3465a4, 0x75507b, 0x06989a, 0xd3d7cf,
        0x555753, 0xef2929, 0x8ae234, 0xfce94f, 0x729fcf, 0xad7fa8, 0x34e2e2, 0xeeeeec,
    ].map { (rgb: UInt32) in
        SwiftTerm.Color(red8: UInt16(rgb >> 16 & 255), green8: UInt16(rgb >> 8 & 255), blue8: UInt16(rgb & 255))
    }
}
