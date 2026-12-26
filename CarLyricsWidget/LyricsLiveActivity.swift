import ActivityKit
import SwiftUI
import WidgetKit

struct LyricsLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LyricsActivityAttributes.self) { context in
            LyricsActivityView(state: context.state)
                .activityBackgroundTint(Color(hex: context.state.tintHex))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let s = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    LyricsCard(state: s, style: .island)
                }
            } compactLeading: {
                Image(systemName: "quote.bubble.fill")
            } compactTrailing: {
                Text(s.isPlaying ? s.title : "Paused").font(.caption2).lineLimit(1).frame(maxWidth: 64)
            } minimal: {
                Image(systemName: "quote.bubble.fill")
            }
        }
        // .small is the size CarPlay (and the Apple Watch Smart Stack) uses.
        .supplementalActivityFamilies([.small])
    }
}

struct LyricsActivityView: View {
    let state: LyricsActivityAttributes.ContentState
    @Environment(\.activityFamily) private var family

    var body: some View {
        // Tapping swaps in a fresh card, for when iOS has slowed this one's updates.
        Button(intent: RenewCardIntent()) {
            LyricsCard(state: state, style: family == .small ? .carPlay : .lockScreen)
                // Same color as behind each stacked line. iOS dims its own background at times
                // (when the screen is about to sleep), which would leave a box around the lyrics.
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(hex: state.tintHex))
        }
        .buttonStyle(.plain)
    }
}

/// The card's layout: a title row, then the stacked lines.
/// CarPlay's card is only about 195×78 points, so there the lyric gets nearly all of it.
///
/// Keep this cheap to draw. In the background iOS gives the widget very little CPU, so
/// anything repeated for every stacked line shows up as seconds of delay after a skip.
struct LyricsCard: View {
    enum Style { case lockScreen, carPlay, island }

    let state: LyricsActivityAttributes.ContentState
    let style: Style

    var body: some View {
        VStack(spacing: style == .carPlay ? 2 : 6) {
            HStack(spacing: 4) {
                if !state.isPlaying { Image(systemName: "pause.fill") }
                Text(style == .carPlay ? state.title : "\(state.title) · \(state.artist)").lineLimit(1)
            }
            .font(.system(size: style == .carPlay ? 9 : 12, weight: .semibold))
            .foregroundStyle(.white.opacity(style == .carPlay ? 0.5 : 0.6))

            LyricStack(state: state, style: style)
        }
        // iOS crossfades the whole card on every update otherwise, which shows as a flicker
        // when more lines arrive in the middle of one.
        .contentTransition(.identity)
        .transaction { $0.animation = nil }
        .padding(.horizontal, style == .lockScreen ? 20 : style == .carPlay ? 10 : 8)
        .padding(.top, style == .lockScreen ? 14 : style == .carPlay ? 5 : 6)
        .padding(.bottom, style == .lockScreen ? 14 : style == .carPlay ? 3 : 6)
    }
}

/// Moves through the lines without any updates from the app. The lines are drawn in advance,
/// stacked with the current one on top, and each fades out when its time is up, uncovering
/// the next.
struct LyricStack: View {
    let state: LyricsActivityAttributes.ContentState
    let style: LyricsCard.Style

    var body: some View {
        // Paused, or lit word by word by the app: only the current line matters.
        let lines = state.isPlaying && state.litWords == nil ? state.lines : Array(state.lines.prefix(1))
        let tint = style == .island ? Color.black : Color(hex: state.tintHex)
        GeometryReader { geo in
            ZStack {
                // Identified by start time, so when more lines arrive iOS sees the current one
                // as unchanged and leaves it alone instead of animating it again.
                ForEach(lines.indices.reversed().map { Layer(index: $0, id: lines[$0].start) }) { layer in
                    let i = layer.index
                    StackedLine(state: state, index: i, style: style, size: geo.size)
                        .background(tint)
                        // The last one stays up, in case more lines never arrive.
                        .mask { FadeOut(date: i < lines.count - 1 ? state.endDate(i) : .distantFuture) }
                        .transition(.identity)
                }
            }
        }
        // CarPlay cards differ in size from car to car, so there the lines take what's left.
        .frame(height: style == .lockScreen ? 94 : style == .island ? 74 : nil)
    }

    private struct Layer: Identifiable { let index: Int; let id: Double }
}

/// One line with the next one under it when there's room, and a bar for how far along it is.
struct StackedLine: View {
    let state: LyricsActivityAttributes.ContentState
    let index: Int
    let style: LyricsCard.Style
    let size: CGSize

    private static let barHeight: CGFloat = 4

    var body: some View {
        let line = state.lines[index].text
        let next = index + 1 < state.lines.count ? state.lines[index + 1].text : ""
        let room = size.height - Self.barHeight - (style == .carPlay ? 2 : 6)
        let nextHeight = next.isEmpty ? 0 : ceil(UIFont.systemFont(ofSize: nextSize, weight: .semibold).lineHeight)
        let withNext = next.isEmpty ? nil : largestSize(line, height: room - nextHeight)
        let fontSize = withNext ?? largestSize(line, height: room)

        VStack(spacing: 0) {
            Text(highlighted(line))
                .font(.system(size: fontSize ?? sizes.last!, weight: .bold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                // The size is worked out up front, because ViewThatFits lays out every size.
                // This only kicks in when nothing fit, or iOS measures slightly differently:
                // shrink the line rather than cut it off.
                .minimumScaleFactor(0.5)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if withNext != nil {
                Text(next)
                    .font(.system(size: nextSize, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(height: nextHeight)
            }
            LineProgress(state: state, index: index)
                .scaleEffect(x: 1, y: style == .carPlay ? 0.6 : 1)
                .frame(height: Self.barHeight)
                .padding(.horizontal, style == .carPlay ? 8 : 0)
                .padding(.top, style == .carPlay ? 2 : 6)
        }
        .frame(width: size.width, height: size.height)
    }

    private var sizes: [CGFloat] {
        switch style {
        case .carPlay: [22, 19, 17, 15, 13, 12]
        case .lockScreen: [26, 23, 20, 17, 15]
        case .island: [20, 17, 15, 13]
        }
    }

    private var nextSize: CGFloat { style == .carPlay ? 11 : style == .lockScreen ? 13 : 12 }

    /// In word-by-word mode the app sends how many words are lit.
    private func highlighted(_ line: String) -> AttributedString {
        guard index == 0, let lit = state.litWords else { return AttributedString(line) }
        return WordTiming.highlighted(line, dim: 0.4) { $0 < lit ? 1 : 0 }
    }

    private func largestSize(_ text: String, height: CGFloat) -> CGFloat? {
        sizes.first { size in
            // A point of slack, since SwiftUI and UIKit can round widths differently.
            let box = (text as NSString).boundingRect(
                with: CGSize(width: self.size.width - 1, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: UIFont.systemFont(ofSize: size, weight: .bold)], context: nil)
            return ceil(box.height) <= height && box.width <= self.size.width - 1
        }
    }
}

/// Used as a mask: solid until just before `date`, then fades out from left to right.
///
/// It's a system progress bar that drains over the fade, which iOS animates on its own with
/// no update from the app. The bar is drawn small, blurred, and blown up well past the card,
/// so what crosses the card is a wide soft edge.
struct FadeOut: View {
    let date: Date
    private static let duration: TimeInterval = 0.9

    var body: some View {
        ProgressView(timerInterval: date.addingTimeInterval(-Self.duration / 2)...date.addingTimeInterval(Self.duration / 2),
                     countsDown: true) { EmptyView() } currentValueLabel: { EmptyView() }
            .progressViewStyle(.linear)
            .tint(.white)
            .labelsHidden()
            .frame(width: 60)
            .scaleEffect(x: -1, y: 8)
            .frame(width: 60, height: 32)
            // Drops the bar's faint track, which would leave a ghost of the old line. It has to
            // be flattened onto black first, or the track survives.
            .background(.black)
            .compositingGroup()
            .contrast(5)
            .luminanceToAlpha()
            .blur(radius: 4)
            .scaleEffect(x: 20, y: 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A thin bar that fills across the line on its own, without app updates.
struct LineProgress: View {
    let state: LyricsActivityAttributes.ContentState
    let index: Int

    var body: some View {
        Group {
            if state.isPlaying, state.lines[index].end > state.lines[index].start {
                ProgressView(timerInterval: state.startDate(index)...state.endDate(index), countsDown: false) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
            } else {
                ProgressView(value: 0)
            }
        }
        .progressViewStyle(.linear)
        .tint(.white.opacity(0.85))
        .labelsHidden()
    }
}
