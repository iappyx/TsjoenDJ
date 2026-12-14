import AVFoundation
import Foundation
import TsjoenCore

/// Listening to a track in the library without loading it on a deck. It plays from the file
/// itself, outside the audio engine: on the headphones device when there is one, else on the
/// main output, and then only while no deck plays, so the audience never hears it.
@MainActor @Observable
final class Preview {
    @ObservationIgnored private unowned let model: AppModel
    /// The track being heard; `nil` when nothing is.
    private(set) var track: Track?
    /// Seconds into the track.
    private(set) var position = 0.0
    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var ticks: Any?
    @ObservationIgnored private var watching: [NSObjectProtocol] = []
    /// Tests run without sound: the preview keeps its state but plays nothing.
    @ObservationIgnored private let silent: Bool

    init(model: AppModel, silent: Bool) {
        self.model = model
        self.silent = silent
    }

    /// Previews start a third of the way in, where most tracks show what they are.
    static let startAt = 0.33

    /// Whether the headphones are a device of their own, so a preview can play next to the mix.
    var hasOwnHeadphones: Bool { model.phonesUid != nil }

    /// Starts or stops hearing `track`.
    func toggle(_ track: Track) {
        if self.track?.id == track.id { stop() } else { start(track) }
    }

    func start(_ track: Track) {
        guard !track.missing else {
            return model.tell("“\(track.title)” can’t be heard: its file is not found.", "headphones", problem: true)
        }
        guard hasOwnHeadphones || !model.allDecks.contains(where: \.isPlaying) else {
            return model.tell(
                "A deck is playing and there are no headphones of their own, so a preview would go to the audience. Choose a headphones device in Settings › Audio, or stop the decks.",
                "headphones", problem: true)
        }
        stop()
        self.track = track
        position = track.duration * Self.startAt
        guard !silent else { return }
        let item = AVPlayerItem(url: URL(fileURLWithPath: track.path, isDirectory: false))
        let player = AVPlayer(playerItem: item)
        player.audioOutputDeviceUniqueID = model.phonesUid ?? model.outputUid
        player.volume = min(max(model.headphones, 0), 1)
        player.seek(to: CMTime(seconds: position, preferredTimescale: 600))
        ticks = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.position = time.seconds.isFinite ? time.seconds : 0 }
        }
        let center = NotificationCenter.default
        watching = [
            center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stop() }
            },
            center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.failed(track) }
            },
        ]
        self.player = player
        player.play()
        // A file the system can't read says so after a moment.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, self.track?.id == track.id, item.status == .failed else { return }
            self.failed(track)
        }
    }

    private func failed(_ track: Track) {
        guard self.track?.id == track.id else { return }
        stop()
        model.tell("“\(track.title)” can’t be previewed. Load it on a deck to hear it.", "headphones", problem: true)
    }

    /// Goes to a part of the track, 0 to 1.
    func seek(to fraction: Double) {
        guard let track else { return }
        position = track.duration * min(max(fraction, 0), 1)
        player?.seek(to: CMTime(seconds: position, preferredTimescale: 600))
    }

    func stop() {
        if let ticks { player?.removeTimeObserver(ticks) }
        watching.forEach(NotificationCenter.default.removeObserver)
        (player, ticks, watching) = (nil, nil, [])
        if track != nil { track = nil }
    }

    /// Called every frame: without headphones of their own, a deck that starts ends the preview.
    func update() {
        guard track != nil, !hasOwnHeadphones, model.allDecks.contains(where: \.isPlaying) else { return }
        stop()
        model.tell("The preview stopped: a deck is playing, and without headphones of their own the audience would hear it.", "headphones")
    }
}
