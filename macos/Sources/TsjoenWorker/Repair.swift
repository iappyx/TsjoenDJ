import Foundation

/// Finds the music in MP3 files that start with junk.
///
/// Some old files have a block of leftovers between the tag and the first frame. Most players skip
/// it, macOS refuses the file. The file itself is never changed; a clean copy is read instead.
enum Mp3Repair {
    /// Length of the MPEG-1 Layer III frame that starts at `i`, or `nil` if there is none.
    static func frame(_ b: UnsafeRawBufferPointer, _ i: Int) -> Int? {
        guard i + 4 <= b.count, b[i] == 0xFF, b[i + 1] & 0xFE == 0xFA else { return nil }
        let kbps = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0][Int(b[i + 2] >> 4)]
        let rate = [44_100, 48_000, 32_000, 0][Int(b[i + 2] >> 2 & 3)]
        guard kbps > 0, rate > 0 else { return nil }
        return 144_000 * kbps / rate + Int(b[i + 2] >> 1 & 1)
    }

    /// Where the music starts: the first of eight frames in a row. Looks at most 1 MB past the tag.
    static func start(of data: Data) -> Int? {
        data.withUnsafeBytes { b in
            var from = 0
            if b.count > 10, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 {
                from = 10 + (6..<10).reduce(0) { $0 << 7 | Int(b[$1] & 0x7F) }
            }
            return (from..<max(from, min(b.count, from + 1 << 20))).first { i in
                var at = i
                for _ in 0..<8 {
                    guard let length = frame(b, at) else { return false }
                    at += length
                }
                return true
            }
        }
    }

    /// A copy without the junk in the temporary folder, or `nil` if there is no music to be found.
    static func cleaned(_ source: URL) -> URL? {
        guard source.pathExtension.lowercased() == "mp3", let data = try? Data(contentsOf: source, options: .mappedIfSafe), let start = start(of: data) else { return nil }
        let copy = URL.temporaryDirectory.appending(path: "tsjoen-\(UUID().uuidString).mp3")
        return (try? data[start...].write(to: copy)) == nil ? nil : copy
    }
}
