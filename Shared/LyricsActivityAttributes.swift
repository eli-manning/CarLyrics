import ActivityKit
import SwiftUI

/// Shared between the app (which starts/updates the activity) and the widget
/// extension (which renders it on the Lock Screen, Dynamic Island and CarPlay).
struct LyricsActivityAttributes: ActivityAttributes {
    /// One update carries the current line and the ones after it. The card moves through
    /// them on its own, so the app only sends more on a skip, a pause, a seek, or when the
    /// lines are about to run out.
    struct ContentState: Codable, Hashable {
        struct Line: Codable, Hashable {
            var text: String
            /// Seconds into the song.
            var start: Double
            var end: Double

            // Short keys: iOS caps a card's data at 4 KB.
            enum CodingKeys: String, CodingKey { case text = "t", start = "s", end = "e" }
        }

        var title: String
        var artist: String
        var isPlaying: Bool
        /// The current line first. Never empty.
        var lines: [Line]
        /// Wall-clock time at song position 0.
        var songStart: Date
        /// Song length in seconds.
        var duration: Double
        /// Background color pulled from the album art, as "RRGGBB".
        var tintHex: String
        /// In word-by-word mode, how many words of the current line are lit. nil means line mode.
        var litWords: Int? = nil

        static let idle = ContentState(
            title: "Nothing playing", artist: "Play something on Spotify", isPlaying: false,
            lines: [Line(text: "Waiting for a song", start: 0, end: 1)],
            songStart: .now, duration: 0, tintHex: Color.defaultTintHex
        )

        func startDate(_ i: Int) -> Date { songStart.addingTimeInterval(lines[i].start) }
        func endDate(_ i: Int) -> Date { songStart.addingTimeInterval(lines[i].end) }

        /// Drops lines from the end until the data fits, leaving headroom under iOS's 4 KB.
        func fittingSizeLimit(_ limit: Int = 3400) -> ContentState {
            var state = self
            while state.lines.count > 1, (try? JSONEncoder().encode(state).count) ?? 0 > limit {
                state.lines.removeLast()
            }
            return state
        }
    }
}

extension Color {
    static let defaultTintHex = "26262B"

    init(hex: String) {
        let v = UInt64(hex, radix: 16) ?? 0x26262B
        self.init(red: Double((v >> 16) & 0xFF) / 255,
                  green: Double((v >> 8) & 0xFF) / 255,
                  blue: Double(v & 0xFF) / 255)
    }
}
