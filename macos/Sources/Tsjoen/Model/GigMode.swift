import AppKit
import IOKit.ps
import Observation
import SwiftUI
import TsjoenDesign

/// For when it counts: keeps the Mac awake, stops background work, watches the health of the
/// set and steps in when the music would stop.
@MainActor @Observable
final class GigMode {
    @ObservationIgnored private unowned let model: AppModel
    @ObservationIgnored private var activity: (any NSObjectProtocol)?
    @ObservationIgnored private var lastLook = 0.0
    /// Percent, or `nil` on a Mac without a battery.
    private(set) var battery: Int?
    private(set) var isCharging = true
    private(set) var isHot = false
    @ObservationIgnored private var warned: Set<String> = []

    var isOn = false {
        didSet {
            guard isOn != oldValue else { return }
            if isOn {
                activity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleDisplaySleepDisabled, .idleSystemSleepDisabled, .latencyCritical], reason: "Playing a set")
                warned = []
                model.tell("Gig mode is on. Your Mac stays awake and background work waits.", "shield.lefthalf.filled")
            } else {
                if let activity { ProcessInfo.processInfo.endActivity(activity) }
                activity = nil
                model.resumeBackgroundWork()
            }
        }
    }

    init(model: AppModel) { self.model = model }

    func update(_ time: Double) {
        guard isOn, time - lastLook > 1 else { return }
        lastLook = time
        readPower()
        let hot = [.serious, .critical].contains(ProcessInfo.processInfo.thermalState)
        if hot != isHot { isHot = hot }
        if hot { warn("hot", "This Mac is getting hot. Give it some air.") }
        if let battery, !isCharging, battery <= 20 { warn("battery \(battery / 10)", "Battery at \(battery) %. Plug in the power.") }
        rescue()
    }

    private func warn(_ key: String, _ text: String) {
        if warned.insert(key).inserted { model.tell(text, "exclamationmark.triangle.fill", problem: true) }
    }

    /// A track about to end with nothing to follow: Automix takes over, unless the DJ switched it
    /// off during this track.
    private func rescue() {
        let playing = model.decks.filter(\.isPlaying)
        guard playing.count == 1, let last = playing.first, !last.isLooping, !model.assistant.isAutomixing, model.mixer.active == nil else { return }
        if let id = last.track?.id, id == model.assistant.refusedAt { return }
        // A track that stands ready is one the DJ means to start: that gets until the very end.
        let isReady = model.decks.contains { $0 !== last && model.mixer.isFresh($0) }
        guard last.remaining < (isReady ? 6 : 25) else { return }
        // Too late for a long blend.
        model.mixer.recipe = .bassSwap
        model.assistant.isAutomixing = true
        model.tell(isReady ? "Nothing was started, so Automix is keeping the music going." : "Nothing was lined up, so Automix is keeping the music going.", "infinity")
    }

    /// Sorts it out, now: one track clean when several clash, else a mix into something that fits.
    func panic() {
        let mix = model.mixer.active
        model.mixer.cancel()
        model.mixer.recipe = .bassSwap
        model.assistant.isAutomixing = true
        let playing = model.allDecks.filter(\.isPlaying)
        let done = { (what: String) in self.model.tell("\(what) Touch Auto to take over again.", "lifepreserver.fill") }
        if playing.count > 1 {
            // The track that was coming in, else the one that plays longest.
            let keep = playing.first { $0 === mix?.to } ?? playing.max { $0.remaining < $1.remaining } ?? playing[0]
            clean(keep)
            for deck in playing where deck !== keep { fadeOut(deck) }
            return done("Deck \(keep.ink.letter) plays on and the rest fades out.")
        }
        guard !playing.isEmpty else {
            if model.decks.contains(where: \.isLoaded) { return done("Automix starts the music.") }
            return model.tell("There is nothing to play. Load a track first.", "lifepreserver.fill", problem: true)
        }
        clean(playing[0])
        if let to = model.mixer.pair?.to, model.mixer.isFresh(to) {
            model.mixer.toggle(everyBars: 1, automatic: true)
            return done("Mixing into “\(to.track?.title ?? "the next track")”.")
        }
        guard let next = model.assistant.suggestions.first?.track, let deck = model.decks.first(where: { !$0.isPlaying }) else {
            return model.tell("No track fits after this one. Load one yourself.", "lifepreserver.fill", problem: true)
        }
        model.load(next, on: deck, byHand: false)
        done("Mixing into “\(next.title)”.")
        Task {
            // The first seconds of a track are ready almost at once.
            for _ in 0..<100 where deck.isPreparing || deck.track?.id != next.id { try? await Task.sleep(for: .milliseconds(50)) }
            guard model.mixer.active == nil, model.mixer.pair?.to === deck else { return }
            model.mixer.toggle(everyBars: 1, automatic: true)
        }
    }

    private func clean(_ deck: Deck) {
        (deck.fader, deck.low, deck.mid, deck.high, deck.filter) = (1, 0, 0, 0, 0)
        if model.crossfader != 0.5 { model.crossfader = 0.5 }
    }

    private func fadeOut(_ deck: Deck) {
        let (from, track) = (deck.fader, deck.track?.id)
        Task {
            for step in 1...30 {
                guard deck.isPlaying, deck.track?.id == track else { return }
                deck.fader = from * (1 - Float(step) / 30)
                try? await Task.sleep(for: .milliseconds(40))
            }
            if deck.isPlaying { deck.togglePlay() }
            try? await Task.sleep(for: .milliseconds(300))
            if !deck.isPlaying, deck.track?.id == track { deck.fader = 1 }
        }
    }

    private func readPower() {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return }
        for source in list {
            guard let d = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any], d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            let level = d[kIOPSCurrentCapacityKey] as? Int
            let power = d[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
            if level != battery { battery = level }
            if power != isCharging { isCharging = power }
        }
    }
}

/// Health at a glance, shown while gig mode is on.
struct HealthView: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 14) {
            item("cpu", "\((model.load * 100).wholeOrZero) %", bad: model.load > 0.7, "Audio engine load")
            item("waveform.path", model.dropouts == 0 ? "No dropouts" : "\(model.dropouts) dropouts", bad: model.dropouts > 0, "Dropouts since the engine started")
            if let battery = model.gig.battery {
                item(model.gig.isCharging ? "battery.100percent.bolt" : "battery.50percent", "\(battery) %", bad: !model.gig.isCharging && battery <= 20, "Battery")
            }
            if model.gig.isHot { item("thermometer.high", "Hot", bad: true, "This Mac is slowing down because of the heat") }
            Button { model.gig.panic() } label: {
                Text("PANIC").font(.system(size: 11, weight: .heavy)).tracking(0.6).foregroundStyle(.white)
                    .padding(.horizontal, 13).frame(height: 26)
                    .background(Ink.record, in: .capsule)
            }
            .buttonStyle(.plain)
            .hint("Mix into a track that fits, right now, and let Automix go on")
        }
        .font(.system(size: 12, weight: .medium)).monospacedDigit()
        .padding(.leading, 14).padding(.trailing, 4)
        .frame(height: 34)
        .panel(tint: Color.green.opacity(0.10))
    }

    private func item(_ icon: String, _ text: String, bad: Bool, _ help: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
            Text(text)
        }
        .foregroundStyle(bad ? Ink.warning : Ink.dim)
        .hint(help)
        .accessibilityElement(children: .combine)
        .accessibilityHint(help)
    }
}
