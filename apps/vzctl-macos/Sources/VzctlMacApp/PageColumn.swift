import SwiftUI

extension View {
    /// Content below a `PageHeader`: left aligned under the title with a
    /// readable maximum width, instead of centered or stretched across the window.
    func pageColumn(maxWidth: CGFloat = 760) -> some View {
        frame(maxWidth: maxWidth, alignment: .topLeading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}
