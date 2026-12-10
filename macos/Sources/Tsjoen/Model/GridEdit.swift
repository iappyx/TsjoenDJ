import Foundation
import TsjoenCore

/// SwiftUI has a `Grid` too.
typealias BeatGrid = TsjoenCore.Grid

/// Changes to a beatgrid. Beats count from the first downbeat, positions are source samples.
extension Grid {
    private var lastSpacing: Double { sampleRate * 60 / lastBpm }

    /// Beat number at a position.
    func beat(at sample: Double) -> Double {
        let i = max((points.firstIndex { $0.sample > sample } ?? points.count) - 1, 0)
        let spacing = i + 1 < points.count ? (points[i + 1].sample - points[i].sample) / (points[i + 1].beat - points[i].beat) : lastSpacing
        return points[i].beat + (sample - points[i].sample) / spacing
    }

    func moved(bySeconds seconds: Double) -> Grid {
        var g = self
        g.points = points.map { GridPoint(sample: $0.sample + seconds * sampleRate, beat: $0.beat) }
        return g
    }

    /// Moves the grid so the beat nearest to `sample` is exactly there; beats keep their numbers.
    func aligned(at sample: Double) -> Grid {
        let exact = beat(at: sample)
        return moved(bySeconds: (exact - exact.rounded()) * 60 / bpm(at: sample))
    }

    /// Makes the beat nearest to `sample` the first of a bar, and puts it exactly there.
    func withDownbeat(at sample: Double) -> Grid {
        let exact = beat(at: sample)
        let nearest = exact.rounded()
        var g = moved(bySeconds: (exact - nearest) * 60 / bpm(at: sample))
        let shift = nearest.truncatingRemainder(dividingBy: 4)
        g.points = g.points.map { GridPoint(sample: $0.sample, beat: $0.beat - shift) }
        return g
    }

    /// Twice or half as many beats, for a tempo that was read in the wrong octave.
    func scaled(by factor: Double) -> Grid {
        var g = self
        g.points = points.map { GridPoint(sample: $0.sample, beat: $0.beat * factor) }
        g.lastBpm = lastBpm * factor
        return g
    }

    /// One tempo for the whole track, keeping the beat at `sample` in place.
    func constant(bpm: Double, around sample: Double) -> Grid {
        let nearest = beat(at: sample).rounded()
        let spacing = sampleRate * 60 / bpm
        let anchor = position(of: nearest)
        // Start from a downbeat near the beginning of the track.
        let bars = ((anchor / spacing) / 4).rounded(.down)
        return Grid(sampleRate: sampleRate, points: [GridPoint(sample: anchor - bars * 4 * spacing, beat: nearest - bars * 4)], lastBpm: bpm)
    }

    func position(of beat: Double) -> Double {
        let i = max((points.firstIndex { $0.beat > beat } ?? points.count) - 1, 0)
        let spacing = i + 1 < points.count ? (points[i + 1].sample - points[i].sample) / (points[i + 1].beat - points[i].beat) : lastSpacing
        return points[i].sample + (beat - points[i].beat) * spacing
    }

    func bpm(at sample: Double) -> Double {
        let b = beat(at: sample)
        return sampleRate * 60 / (position(of: b.rounded(.down) + 1) - position(of: b.rounded(.down)))
    }

    var averageBpm: Double {
        guard let a = points.first, let b = points.last, b.beat > a.beat else { return lastBpm }
        return (b.beat - a.beat) / (b.sample - a.sample) * sampleRate * 60
    }
}

/// Tempo from tapping along.
struct TapTempo {
    private var taps: [Double] = []

    /// Adds a tap (seconds) and returns the tempo once four are in.
    mutating func tap(_ time: Double) -> Double? {
        if let last = taps.last, time - last > 2 { taps = [] }
        taps = (taps + [time]).suffix(16)
        guard taps.count >= 4 else { return nil }
        return 60 * Double(taps.count - 1) / (taps[taps.count - 1] - taps[0])
    }
}
