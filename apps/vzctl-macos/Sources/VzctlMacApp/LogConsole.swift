import SupervisorKit
import SwiftUI

/// Plain log output on the console surface. It follows new lines until the
/// reader scrolls up, and again once they are back at the end.
struct LogConsole: View {
    let lines: [String]
    @State private var following = true

    var body: some View {
        ScrollView {
            Text(verbatim: lines.map(\.withoutTerminalCodes).joined(separator: "\n"))
                .font(.callout.monospaced())
                .lineSpacing(2)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
        }
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.topLeading, for: .alignment)
        .defaultScrollAnchor(following ? .bottom : nil, for: .sizeChanges)
        .onScrollPhaseChange { _, phase, context in
            if phase != .animating { following = context.geometry.visibleRect.maxY + 2 >= context.geometry.contentSize.height }
        }
        .consoleSurface()
    }
}

private struct ConsoleSurface: ViewModifier {
    @Environment(\.workspacePalette) private var palette

    func body(content: Content) -> some View {
        content
            .background(palette.console, in: RoundedRectangle(cornerRadius: 8))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.line).allowsHitTesting(false) }
    }
}

extension View {
    /// Recessed surface shared by all logs and raw output.
    func consoleSurface() -> some View { modifier(ConsoleSurface()) }
}
