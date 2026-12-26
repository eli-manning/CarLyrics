import Foundation
import SwiftUI
import WidgetKit

enum LyricsStatus: Equatable {
    case idle, loading, found, notFound, instrumental
}

/// Polls Spotify for playback position, loads lyrics, tracks the current line,
/// and mirrors it into the Live Activity.
@MainActor
final class LyricsEngine: ObservableObject {
    @Published private(set) var track: SpotifyTrack?
    @Published private(set) var isPlaying = false
    @Published private(set) var lyrics: Lyrics?
    @Published private(set) var status: LyricsStatus = .idle
    @Published private(set) var currentIndex: Int?
    @Published private(set) var liveActivityOn = false
    @Published var errorMessage: String?
    @Published private(set) var artwork: UIImage?
    @Published private(set) var tintHex = Color.defaultTintHex

    /// Positive = show lyrics earlier. Persisted.
    @Published var offsetMs: Double = UserDefaults.standard.double(forKey: "offsetMs") {
        didSet { UserDefaults.standard.set(offsetMs, forKey: "offsetMs"); tick(force: true); publishToWidget() }
    }
    @AppStorage("autoStartLiveActivity") var autoStartLiveActivity = true
    /// Word timing is estimated, so line by line is the default.
    @Published var wordByWord: Bool = UserDefaults.standard.bool(forKey: "wordByWord") {
        didSet { UserDefaults.standard.set(wordByWord, forKey: "wordByWord"); tick(force: true) }
    }
    private var litWords: Int?
    /// Last time Spotify reported something playing; the card hides after a quiet stretch.
    private var lastPlayingAt = Date.distantPast
    private var nextShowAttempt = Date.distantPast
    private let hideCardAfter: TimeInterval = 30
    /// After this long with nothing playing, stop running in the background to save battery.
    private let sleepAfter: TimeInterval = 30 * 60
    /// Set by the Start Lyrics shortcut: the card stays up through pauses until Stop Lyrics.
    private var keepCardUp = false
    private var startedFromShortcutAt = Date.distantPast
    private var lastWidgetSong: WidgetSong?
    private var widgetReloadTask: Task<Void, Never>?
    private var lastWidgetReload = Date.distantPast
    private var lastHeartbeat = Date.distantPast

    let auth: SpotifyAuth
    private let activity = LiveActivityController()
    private let keepAlive = BackgroundKeepAlive()
    private let location = BackgroundLocation()
    private var snapshot: PlaybackSnapshot?
    private var loop: Task<Void, Never>?
    private var nextPoll = Date.distantPast
    private var lyricsTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?

    init(auth: SpotifyAuth) { self.auth = auth }

    /// Current song position in seconds, interpolated between polls.
    var position: TimeInterval {
        guard let s = snapshot else { return 0 }
        var p = Double(s.progressMs) / 1000
        if s.isPlaying { p += Date().timeIntervalSince(s.capturedAt) }
        return p + offsetMs / 1000
    }

    // MARK: Lifecycle

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if Date() >= self.nextPoll { await self.poll() }
                self.keepAlive.check()
                self.tick()
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    func stop() {
        loop?.cancel(); loop = nil
    }

    func appBecameActive() {
        Diagnostics.log("app active")
        start()
        nextPoll = .distantPast
        if autoStartLiveActivity, auth.isLoggedIn, !liveActivityOn { startLiveActivity() }
    }

    func appEnteredBackground() {
        Diagnostics.log("app backgrounded (card on: \(liveActivityOn))")
        // Without the lyrics card there's nothing to keep up to date, so let iOS suspend us.
        if !liveActivityOn { stop() }
    }

    // MARK: Live Activity

    /// Turns on the lyrics card. Normally it only appears while music is playing. With
    /// `keepUp` (the Start Lyrics shortcut) it appears right away and stays until stopped,
    /// because iOS only lets the app start a card from the background inside a shortcut.
    func startLiveActivity(keepUp: Bool = false) {
        guard activity.areActivitiesEnabled else {
            errorMessage = "Live Activities are turned off for CarLyrics. You can turn them on in Settings > CarLyrics."
            return
        }
        if keepUp { keepCardUp = true; startedFromShortcutAt = Date() }
        liveActivityOn = true
        // Count from now, so the card has time to appear once a song starts.
        lastPlayingAt = Date()
        nextShowAttempt = .distantPast
        keepAlive.start()
        location.start()
        start()
        updateCardVisibility()
    }

    /// Tapping the card: swaps in a fresh one, since iOS slows a card's updates after a while.
    func renewCard() {
        guard liveActivityOn else { return }
        if activity.isActive {
            activity.renew(with: activityState())
        } else {
            try? activity.start(with: activityState())
        }
    }

    /// The Stop Lyrics shortcut. CarPlay can fire the connect and disconnect automations
    /// together when it connects, so a Stop right after a Start is ignored.
    func stopFromShortcut() {
        guard Date().timeIntervalSince(startedFromShortcutAt) > 15 else {
            Diagnostics.log("ignored Stop Lyrics right after Start Lyrics")
            return
        }
        stopLiveActivity()
    }

    func stopLiveActivity() {
        keepCardUp = false
        activity.end()
        keepAlive.stop()
        location.stop()
        liveActivityOn = false
    }

    /// Shows the card while music plays and hides it after a quiet stretch.
    private func updateCardVisibility() {
        guard liveActivityOn else { return }
        let now = Date()
        if keepCardUp {
            if !activity.isActive, now >= nextShowAttempt {
                nextShowAttempt = now.addingTimeInterval(20)
                try? activity.start(with: activityState())
            }
        } else if isPlaying, track != nil {
            lastPlayingAt = now
            // iOS may refuse to start a Live Activity while we're in the background,
            // so retry now and then instead of on every poll.
            if !activity.isActive, now >= nextShowAttempt {
                nextShowAttempt = now.addingTimeInterval(20)
                try? activity.start(with: activityState())
            }
        } else if activity.isActive, now.timeIntervalSince(lastPlayingAt) > hideCardAfter {
            activity.end()
        } else if !activity.isActive, now.timeIntervalSince(lastPlayingAt) > sleepAfter,
                  UIApplication.shared.applicationState == .background {
            // Nothing has played for a long time. Stop the background work; opening
            // the app turns it back on.
            stopLiveActivity()
            stop()
        }
    }

    // MARK: Polling

    private func poll() async {
        guard auth.isLoggedIn else { nextPoll = Date().addingTimeInterval(2); return }
        do {
            let snap = try await SpotifyAPI.currentlyPlaying { [auth] force in try await auth.accessToken(forceRefresh: force) }
            errorMessage = nil
            snapshot = snap
            isPlaying = snap.isPlaying
            if snap.track != track { trackChanged(to: snap.track) }
            updateCardVisibility()
            publishToWidget()
            heartbeat()
            // Poll faster while playing so seeks/skips are picked up quickly.
            nextPoll = Date().addingTimeInterval(snap.isPlaying ? 2 : 5)
        } catch SpotifyAPIError.rateLimited(let wait) {
            nextPoll = Date().addingTimeInterval(wait)
        } catch SpotifyAuthError.notLoggedIn {
            stopLiveActivity()
        } catch {
            Diagnostics.log("poll failed: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
            nextPoll = Date().addingTimeInterval(5)
        }
    }

    private func trackChanged(to newTrack: SpotifyTrack?) {
        track = newTrack
        lyrics = nil
        currentIndex = nil
        lyricsTask?.cancel()
        artworkTask?.cancel()
        guard let newTrack else { status = .idle; tick(force: true); return }
        if let url = newTrack.artworkURL {
            artworkTask = Task {
                guard let art = await ArtworkPalette.load(url), !Task.isCancelled, newTrack == self.track else { return }
                withAnimation(.easeInOut(duration: 0.6)) {
                    self.artwork = art.image
                    self.tintHex = art.hex
                }
                self.tick(force: true)
                self.publishToWidget()
            }
        }
        status = .loading
        loadingSince = Date()
        tick(force: true)
        lyricsTask = Task {
            var found: Lyrics?
            // A dropped connection isn't "no lyrics", so keep trying while the song is on.
            while !Task.isCancelled {
                do { found = try await LyricsService.lyrics(for: newTrack); break } catch {
                    Diagnostics.log("lyrics lookup failed, retrying: \(error.localizedDescription)")
                    try? await Task.sleep(for: .seconds(4))
                }
            }
            guard !Task.isCancelled, newTrack == self.track else { return }
            Diagnostics.log("lyrics: \(found == nil ? "none" : found!.isInstrumental ? "instrumental" : found!.isSynced ? "timed" : "untimed") for \(newTrack.title) by \(newTrack.artistLine)")
            self.lyrics = found
            self.status = found == nil ? .notFound : (found!.isInstrumental ? .instrumental : .found)
            self.tick(force: true)
            self.publishToWidget()
        }
    }

    // MARK: Widget

    /// Shares the song and its line timings with the widget, and reloads it when the song,
    /// lyrics, play state, or position (a seek) changed. Reloads don't count against the
    /// widget budget while the app has an active audio session.
    private func publishToWidget() {
        // iOS drops widget reloads that come too close together, so don't send the brief
        // "looking up lyrics" state; wait for the lyrics themselves.
        guard status != .loading else { return }
        var song: WidgetSong?
        if let track {
            let message: String? = switch status {
            case .loading: "Looking up lyrics…"
            case .notFound: "Couldn't find lyrics for this one"
            case .instrumental: "Instrumental"
            case .idle, .found: nil
            }
            song = WidgetSong(
                title: track.title, artist: track.artistLine, tintHex: tintHex,
                songStart: Date().addingTimeInterval(-position), duration: track.duration,
                isPlaying: isPlaying,
                lines: (lyrics?.lines ?? []).map { .init(time: $0.time, text: $0.text) },
                message: message,
                offsetMs: offsetMs
            )
        }
        if let song, let last = lastWidgetSong, song.matches(last) { return }
        if song == nil, lastWidgetSong == nil { return }
        let songChanged = song?.title != lastWidgetSong?.title || song?.lines != lastWidgetSong?.lines
        lastWidgetSong = song
        SharedStore.save(song)
        // Coalesce bursts (new song, then artwork color, then a seek) into one reload.
        reloadWidget(after: 1)
        if songChanged {
            Diagnostics.log("widget updated: \(song?.title ?? "nothing playing"), \(song?.lines.count ?? 0) lines, readable: \(SharedStore.load() != nil)")
        }
    }

    /// Asks iOS to redraw the widget, at most every couple of seconds (iOS drops reloads
    /// that come closer together, and a later request replaces a pending one).
    private func reloadWidget(after delay: TimeInterval) {
        widgetReloadTask?.cancel()
        let wait = max(delay, 2 - Date().timeIntervalSince(lastWidgetReload))
        widgetReloadTask = Task {
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self.lastWidgetReload = Date()
            WidgetCenter.shared.reloadTimelines(ofKind: SharedStore.widgetKind)
        }
    }

    private func heartbeat() {
        guard Date().timeIntervalSince(lastHeartbeat) > 60 else { return }
        lastHeartbeat = Date()
        let state = UIApplication.shared.applicationState == .background ? "background" : "foreground"
        Diagnostics.log("alive (\(state)), playing: \(isPlaying), card: \(activity.isActive) (\(activity.updateCount) updates), line: \(currentIndex.map(String.init) ?? "-"), location: \(location.isRunning)")
    }

    // MARK: Line tracking

    private func tick(force: Bool = false) {
        let pos = position
        let idx = lyrics?.index(at: pos)
        let lit = idx.flatMap { litWordCount(line: $0, at: pos) }
        if idx != currentIndex || lit != litWords || force {
            currentIndex = idx
            litWords = lit
        }
        guard activity.isActive else { return }
        // A lookup usually takes a second. Wait for it rather than draw the card twice.
        if status == .loading, Date() < loadingSince.addingTimeInterval(2) { return }
        if force || cardIsWrong {
            activity.update(activityState(lines: Self.quickLines))
            // Let that one get drawn first; sent sooner, the full stack slows it down.
            nextRefill = Date().addingTimeInterval(4)
        } else if cardIsRunningOut, Date() >= nextRefill {
            // Same start time as the card already has, not a freshly measured one a few
            // milliseconds off, so nothing visible changes and iOS doesn't animate it.
            var more = activityState(lines: Self.fullLines)
            if let shown = activity.shownState { more.songStart = shown.songStart }
            activity.update(more)
            nextRefill = Date().addingTimeInterval(4)
        }
    }

    // The card moves through its lines on its own, so it only needs an update when what it
    // was told no longer holds, or it's nearly out of lines. In the background iOS takes
    // around half a second to draw a card with a line or two but several seconds for a full
    // stack. So a skip sends a small card first, and the full stack follows while that one
    // is showing. iOS also kills the widget at 30 MB, which rules out many more lines.
    private static let quickLines = 2
    private static let fullLines = 8
    private static let refillWhenLeft = 3
    private var nextRefill = Date.distantPast
    private var loadingSince = Date.distantPast

    /// A skip, pause, seek, or anything else that makes the card show the wrong thing.
    private var cardIsWrong: Bool {
        guard let shown = activity.shownState else { return true }
        let fresh = activityState(lines: 1)
        if shown.title != fresh.title || shown.isPlaying != fresh.isPlaying
            || shown.litWords != fresh.litWords || shown.tintHex != fresh.tintHex { return true }
        // While paused only the current line shows.
        guard isPlaying, shown.litWords == nil else { return shown.lines.first?.start != fresh.lines.first?.start }
        // A seek. Polls disagree by a few tenths of a second, which isn't worth an update.
        return abs(shown.songStart.timeIntervalSince(fresh.songStart)) > 0.6
    }

    private var cardIsRunningOut: Bool {
        guard isPlaying, litWords == nil, status == .found, let last = lyrics?.lines.last,
              let shown = activity.shownState, let shownLast = shown.lines.last, shownLast.start < last.time else { return false }
        return position >= shown.lines[max(0, shown.lines.count - Self.refillWhenLeft)].start
    }

    /// Start and end of line `i`, in song seconds.
    func lineBounds(_ i: Int) -> (start: TimeInterval, end: TimeInterval)? {
        guard let lines = lyrics?.lines, lines.indices.contains(i) else { return nil }
        let end = i + 1 < lines.count ? lines[i + 1].time : (track?.duration ?? lines[i].time + 5)
        return (lines[i].time, end)
    }

    private func litWordCount(line i: Int, at pos: TimeInterval) -> Int? {
        guard wordByWord, lyrics?.isSynced == true, let text = lyrics?.lines[i].text,
              let bounds = lineBounds(i) else { return nil }
        return WordTiming.starts(text, lineStart: bounds.start, lineEnd: bounds.end).filter { $0 <= pos }.count
    }

    private func activityState(lines count: Int = 2) -> LyricsActivityAttributes.ContentState {
        guard let track else { return .idle }
        typealias Line = LyricsActivityAttributes.ContentState.Line
        let duration = track.duration
        var upcoming: [Line]

        switch status {
        case .loading: upcoming = [Line(text: "Looking up lyrics…", start: 0, end: duration)]
        case .notFound: upcoming = [Line(text: "Couldn't find lyrics for this one", start: 0, end: duration)]
        case .instrumental: upcoming = [Line(text: "Instrumental", start: 0, end: duration)]
        case .idle: upcoming = [Line(text: "Waiting for a song", start: 0, end: duration)]
        case .found:
            let lines = lyrics?.lines ?? []
            let first = lyrics?.index(at: position)
            upcoming = lines.indices.dropFirst(first ?? 0).prefix(count).map { i in
                Line(text: lines[i].text, start: lines[i].time, end: lineBounds(i)?.end ?? duration)
            }
            // Lines with the same timestamp: only the last one would ever be seen.
            let visible = upcoming.filter { $0.end > $0.start }
            if !visible.isEmpty { upcoming = visible }
            if first == nil {
                upcoming.insert(Line(text: "♪", start: 0, end: lines.first?.time ?? duration), at: 0)
            }
        }

        return LyricsActivityAttributes.ContentState(
            title: track.title, artist: track.artistLine, isPlaying: isPlaying, lines: upcoming,
            songStart: Date().addingTimeInterval(-position), duration: duration, tintHex: tintHex,
            litWords: status == .found && currentIndex != nil ? litWords : nil
        ).fittingSizeLimit()
    }
}
