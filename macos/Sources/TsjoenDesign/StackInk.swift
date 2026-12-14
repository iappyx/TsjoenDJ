// Stack.
import SwiftUI

/// Colours of the parts a loop of the stack is made of.
public enum StackInk {
    /// Bright and far apart, so the layers can be told apart at a glance.
    public static func part(_ name: String) -> Color {
        switch name {
        case "Drums": Ink.rgb(0xFF8A3D)
        case "Bass": Ink.rgb(0x8B6CFF)
        case "Voice": Ink.rgb(0xFF5FA2)
        case "Music": Ink.rgb(0x3DD6C6)
        case "Mic": Ink.rgb(0xFFD23F)
        default: Ink.rgb(0xDCE3EE)
        }
    }

    /// Recording: a loop being caught.
    public static let catching = Ink.record
}
