#if DEBUG
import ActivityKit
import Foundation

/// Launch with `-cardDemo` to put up a card that moves through its lines on its own. Each line
/// says when it should appear, in seconds. It gets one refill, at 16 seconds, which shouldn't
/// be visible.
enum CardDemo {
    static var isOn: Bool { ProcessInfo.processInfo.arguments.contains("-cardDemo") }

    @MainActor
    static func run() async {
        for a in Activity<LyricsActivityAttributes>.activities { await a.end(nil, dismissalPolicy: .immediate) }
        let times: [Double] = [0, 8.3, 11.5, 14.6, 17.9, 21.1, 24.4, 27.8, 31.2, 300]
        let lines = times.dropLast().enumerated().map { i, t in
            LyricsActivityAttributes.ContentState.Line(text: "Line \(i + 1) at \(t)" + (i % 3 == 2 ? " and this one is a long line to check that it wraps and still fits" : ""), start: t, end: times[i + 1])
        }
        let start = Date()
        let state = LyricsActivityAttributes.ContentState(
            title: "Demo", artist: "One update", isPlaying: true, lines: Array(lines.prefix(6)), songStart: start, duration: 200, tintHex: "2B4A5E")
        do {
            let card = try Activity.request(attributes: LyricsActivityAttributes(),
                                     content: ActivityContent(state: state, staleDate: nil), pushType: nil)
            Diagnostics.log("demo card started at \(start.timeIntervalSince1970)")
            try? await Task.sleep(for: .seconds(16 - Date().timeIntervalSince(start)))
            var more = state
            more.lines = Array(lines.dropFirst(3))
            await card.update(ActivityContent(state: more, staleDate: nil))
        } catch {
            Diagnostics.log("demo card failed: \(error.localizedDescription)")
        }
    }
}
#endif
