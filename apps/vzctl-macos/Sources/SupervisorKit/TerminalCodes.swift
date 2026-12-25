import Foundation

extension String {
    /// The text without terminal control sequences. Serial consoles and coloured
    /// tools emit them; outside a terminal they show up as garbage.
    public var withoutTerminalCodes: String {
        guard unicodeScalars.contains(where: Self.isControl) else { return self }
        let command = /\u{1b}\[[0-?]*[ -\/]*[@-~]/.matchingSemantics(.unicodeScalar)
        let title = /\u{1b}\][^\u{07}\u{1b}]*(?:\u{07}|\u{1b}\\)/.matchingSemantics(.unicodeScalar)
        let short = /\u{1b}[ -\/]*[0-~]/.matchingSemantics(.unicodeScalar)
        let text = replacing(command, with: "").replacing(title, with: "").replacing(short, with: "")
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { !Self.isControl($0) }))
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value < 0x20 && scalar != "\t" && scalar != "\n") || scalar.value == 0x7f
    }
}
