import Foundation
import TsjoenCore

extension Error {
    /// What went wrong as a sentence, without the type names the bridge adds to library errors.
    var plain: String {
        var text: String
        if let core = self as? CoreError, case .Message(let message) = core {
            text = message
        } else {
            text = localizedDescription
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = text.first else { return "Something went wrong." }
        text = first.uppercased() + text.dropFirst()
        return ".!?".contains(text.last ?? ".") ? text : text + "."
    }
}
