import Foundation
import Observation

/// Choices from the Settings window, kept between launches. Scripted runs start from the defaults
/// and save nothing.
@MainActor @Observable
final class Preferences {
    @ObservationIgnored private let store: UserDefaults?

    /// How far the tempo faders reach either way, as a ratio.
    var tempoRange: Float { didSet { store?.set(tempoRange, forKey: "tempoRange") } }
    /// Transition that is ready when the app opens.
    var recipe: Recipe { didSet { store?.set(recipe.rawValue, forKey: "recipe") } }
    var oneSinger: Bool { didSet { store?.set(oneSinger, forKey: "oneSinger") } }
    var separatesVoices: Bool { didSet { store?.set(separatesVoices, forKey: "separatesVoices") } }
    /// Only once the model for it is downloaded.
    var separatesDrumsBass: Bool { didSet { store?.set(separatesDrumsBass, forKey: "separatesDrumsBass") } }
    var analyzes: Bool { didSet { store?.set(analyzes, forKey: "analyzes") } }
    var quantize: Bool { didSet { store?.set(quantize, forKey: "quantize") } }
    var splitCue: Bool { didSet { store?.set(splitCue, forKey: "splitCue") } }
    /// Room for decoded tracks, in gigabytes.
    var cacheSize: Int { didSet { store?.set(cacheSize, forKey: "cacheSize") } }
    /// `nil` for the usual folder in Music.
    var recordings: URL? { didSet { store?.set(recordings?.path, forKey: "recordings") } }

    static let cacheSizes = [5, 10, 20, 50]

    init(store: UserDefaults?) {
        self.store = store
        func on(_ key: String, _ normal: Bool) -> Bool { store?.object(forKey: key) as? Bool ?? normal }
        let range = store?.float(forKey: "tempoRange") ?? 0
        tempoRange = Deck.tempoRanges.contains(range) ? range : 0.08
        recipe = store?.string(forKey: "recipe").flatMap(Recipe.init) ?? .blend
        oneSinger = on("oneSinger", true)
        separatesVoices = on("separatesVoices", true)
        separatesDrumsBass = on("separatesDrumsBass", true)
        analyzes = on("analyzes", true)
        quantize = on("quantize", true)
        splitCue = on("splitCue", false)
        let size = store?.integer(forKey: "cacheSize") ?? 0
        cacheSize = Self.cacheSizes.contains(size) ? size : 10
        recordings = store?.string(forKey: "recordings").map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
}
