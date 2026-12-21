import SwiftUI
import AVKit
import MediaPlayer

/// TEMPORARY playback diagnostics (stderr, visible via
/// `devicectl device process launch --console`). Remove once live pause is fixed.
func diag(_ msg: @autoclosure () -> String) {
    #if DEBUG
    let line = "[diag \(String(format: "%.2f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000)))] \(msg())\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
    #endif
}

/// The view with focus, from the key window's focus system
/// (`UIScreen.main.focusedView` throws on current tvOS).
@MainActor
func focusedView() -> UIView? {
    let window = UIApplication.shared.connectedScenes
        .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
    return window.flatMap { UIFocusSystem.focusSystem(for: $0)?.focusedItem as? UIView }
}

/// Per-second playback position, kept apart from PlaybackController so the
/// info panel can tick without re-rendering the whole player each second.
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var position: Double = 0       // absolute seconds into the recording / DVR window
    @Published var seekableEnd: Double = 0    // absolute
    @Published var isPlaying = false
}

/// Drives one AVPlayer against a proxy stream: starts and stops the transcode
/// session, keeps it alive, recovers when the proxy reaps it, seeks
/// server-side beyond what has been transcoded, and follows an in-progress
/// recording through the end of its capture.
@MainActor
final class PlaybackController: ObservableObject {
    enum Mode {
        case idle
        case liveChannel(Channel)
        /// An in-progress capture. `channel` is set when the user picked the
        /// channel (so we continue live when the capture ends) and nil when
        /// they picked the recording.
        case liveRecording(Recording, channel: Channel?)
        case recording(Recording)
        case local(LibraryEntry)
    }

    let player = AVPlayer()
    let clock = PlaybackClock()
    /// A layer this player keeps for life, parked in the window behind all
    /// content. A picture-in-picture swap moves the player between the system
    /// player and the corner tile, and the two re-assignments land in separate
    /// SwiftUI passes; on tvOS a player left for an instant with no layer at
    /// all stops producing video for good (the swapped stream went black, and
    /// swapping back blackened both). With this layer it never has none.
    private let parkedLayer = AVPlayerLayer()

    @Published private(set) var mode: Mode = .idle
    @Published var status: String? = "Starting stream…"
    @Published var error: String?
    @Published private(set) var title = ""
    @Published private(set) var subtitle = ""
    @Published private(set) var synopsis = ""
    @Published private(set) var totalDuration: Double = 0
    @Published private(set) var serverOffset: Double = 0
    /// Far enough behind the live edge that "Go Live" is worth offering.
    /// Published only when it flips, so the transport bar is rebuilt rarely.
    @Published private(set) var behindLive = false
    /// The stream is a full-timeline session: positions are absolute from the
    /// recording's start and every seek is native (the proxy transcodes
    /// whatever segment the player asks for).
    @Published private(set) var usesTimeline = false
    /// The channel watched before the current one ("last channel").
    @Published private(set) var previousChannel: Channel?

    private(set) var sessionId: String?
    private(set) var playlistURL: URL?
    private weak var store: AppStore?
    private var gen = 0
    /// Generation of the server seek in flight, if any. While set, the
    /// playlist legitimately 404s (the proxy is restarting ffmpeg), so the
    /// keepalive must not read that as a reaped session.
    private var activeSeek: Int?
    /// Best estimate of when the in-progress capture actually started. The
    /// airing's scheduled start is wrong when recording began mid-airing
    /// ("Record this episode" while it's on), so this is refined from the
    /// device's recorded duration.
    private var captureStart: Date?
    private var statusObs: NSKeyValueObservation?
    /// Where the item just loaded should start, applied once it's ready.
    private var pendingSeek: Double?
    private var timeObserver: Any?
    private var loops: [Task<Void, Never>] = []

    private var diagObs: [NSKeyValueObservation] = []

    init() {
        player.automaticallyWaitsToMinimizeStalling = true
        diagObs.append(player.observe(\.timeControlStatus, options: [.new]) { p, _ in
            let st = ["paused", "waiting", "playing"][p.timeControlStatus.rawValue]
            diag("timeControlStatus=\(st) rate=\(p.rate) wait=\(p.reasonForWaitingToPlay?.rawValue ?? "-") seekable=\(p.currentItem?.seekableTimeRanges.map { let r = $0.timeRangeValue; return String(format: "%.1f+%.1f", r.start.seconds, r.duration.seconds) } ?? [])")
        })
        diagObs.append(player.observe(\.rate, options: [.new]) { p, _ in
            diag("rate=\(p.rate)")
        })
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 10), queue: .main) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    /// Put `parkedLayer` in the key window (behind everything, so never seen)
    /// once there is one; called again on each load in case there wasn't.
    private func parkLayer() {
        guard parkedLayer.superlayer == nil,
              let window = UIApplication.shared.connectedScenes
                .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first
        else { return }
        parkedLayer.player = player
        parkedLayer.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
        window.layer.insertSublayer(parkedLayer, at: 0)
        diag("parked layer for player \(ObjectIdentifier(player))")
    }

    deinit {
        if let t = timeObserver { player.removeTimeObserver(t) }
    }

    // MARK: State

    var isLive: Bool {
        switch mode {
        case .liveChannel, .liveRecording: return true
        default: return false
        }
    }

    var isLocal: Bool {
        if case .local = mode { return true }
        return false
    }

    var recordingId: String? {
        switch mode {
        case .liveRecording(let r, _), .recording(let r): return r.idString
        case .local(let l): return l.id
        default: return nil
        }
    }

    var channel: Channel? {
        switch mode {
        case .liveChannel(let c): return c
        case .liveRecording(_, let c): return c
        default: return nil
        }
    }

    var liveRecording: Recording? {
        if case .liveRecording(let r, _) = mode { return r }
        return nil
    }

    var absolutePosition: Double {
        let t = player.currentTime().seconds
        return serverOffset + (t.isFinite && t > 0 ? t : 0)
    }

    /// What the current item can seek within (relative to the item).
    var seekableRange: ClosedRange<Double>? {
        guard let r = player.currentItem?.seekableTimeRanges.last?.timeRangeValue else { return nil }
        let s = r.start.seconds, e = r.end.seconds
        guard s.isFinite, e.isFinite, e > s else { return nil }
        return s...e
    }

    /// For an in-progress capture, how far the recording has got.
    var liveEdge: Double? {
        guard case .liveRecording(let rec, _) = mode else { return nil }
        // A timeline publishes up to the capture point, so the end of the
        // seekable range is the live edge.
        if usesTimeline, let r = seekableRange { return r.upperBound }
        guard let start = captureStart ?? rec.startDate else { return nil }
        return max(0, Date().timeIntervalSince(start))
    }

    /// Refine captureStart from the device's recorded duration. Take the later
    /// of the scheduled start and (now − recorded): a capture that began late
    /// has recorded less than wall-clock-since-schedule. If the device doesn't
    /// report a duration mid-capture, this stays on the scheduled start.
    private func updateCaptureStart(_ rec: Recording, recorded: Double) {
        let scheduled = rec.startDate
        guard recorded > 30 else {
            if captureStart == nil { captureStart = scheduled }
            return
        }
        let estimate = Date().addingTimeInterval(-recorded)
        if let scheduled { captureStart = max(scheduled, estimate) } else { captureStart = estimate }
    }

    private func refreshCaptureStart(_ rec: Recording) async {
        guard let store else { return }
        let s = try? await store.client.recordingStatus(rec.id)
        updateCaptureStart(rec, recorded: s?.recordedDuration ?? 0)
    }

    // MARK: Opening

    /// The request currently playing (for "Try again" and to recognise a
    /// repeat request for the same thing).
    private(set) var currentRequest: PlayRequest?

    func isPlaying(_ req: PlayRequest) -> Bool {
        guard error == nil, let cur = currentRequest else { return false }
        switch (cur.kind, req.kind) {
        case (.channel(let a), .channel(let b)):
            return a.id == b.id || channel?.id == b.id
        case (.recording(let a, _), .recording(let b, nil)),
             (.recordingLive(let a), .recordingLive(let b)):
            return a == b
        default:
            return false
        }
    }

    /// Switch the visible state to a new request right away, before the async
    /// open starts: the controller is reused, so otherwise the previous
    /// show's title (and last frame) linger while the new stream starts.
    func prepare(for req: PlayRequest, store: AppStore) {
        self.store = store
        error = nil
        status = "Starting stream…"
        subtitle = ""
        synopsis = ""
        player.pause()
        player.replaceCurrentItem(with: nil)
        switch req.kind {
        case .channel(let ch):
            title = "\(ch.number) · \(ch.name)"
            subtitle = store.currentAiring(for: ch.id)?.displayTitle ?? ""
        case .recording(let id, _), .recordingLive(let id):
            title = store.mergedItem(id)?.title ?? ""
        }
    }

    func open(_ req: PlayRequest, store: AppStore) async {
        self.store = store
        currentRequest = req
        switch req.kind {
        case .channel(let ch):
            await openChannel(ch)
        case .recording(let id, let startAt):
            await openRecording(id: id, startAt: startAt)
        case .recordingLive(let id):
            await openRecording(id: id, startAt: nil, atLiveEdge: true)
        }
        startLoops()
    }

    func openChannel(_ ch: Channel) async {
        guard let store else { return }
        let airing = store.currentAiring(for: ch.id)
        title = "\(ch.number) · \(ch.name)"
        subtitle = airing?.displayTitle ?? ""
        synopsis = airing?.synopsis ?? ""
        captureStart = nil
        var capture = store.inProgressRecording(on: ch)
        if capture == nil && store.isChannelRecording(ch.id) {
            // A tuner is recording this channel but the recording isn't in
            // our list yet (a capture that just started isn't listed by the
            // Tablo for a few seconds). Rescan once so we can open its
            // timeline instead of plain live TV.
            status = "Finding the recording…"
            await store.refreshRecordings(rescan: true)
            capture = store.inProgressRecording(on: ch)
        }
        if let rec = capture, rec.startDate != nil {
            // Being recorded: play the recording's full timeline, opened at
            // the capture point, so you can swipe all the way back to where
            // the recording started.
            mode = .liveRecording(rec, channel: ch)
            totalDuration = rec.duration
            await refreshCaptureStart(rec)
            await openTimeline(rec, start: nil, live: true)
        } else {
            mode = .liveChannel(ch)
            totalDuration = 0
            await openSession(path: liveChannelPath(ch), offset: 0)
        }
    }

    /// Change channel from inside the player (Channels menu / last channel).
    func switchChannel(to ch: Channel) async {
        let current = channel
        guard current?.id != ch.id else { return }
        if let current { previousChannel = current }
        behindLive = false
        await openChannel(ch)
    }

    func openRecording(id: String, startAt: Double?, atLiveEdge: Bool = false) async {
        guard let store, let item = store.mergedItem(id) else {
            fail("Recording not found")
            return
        }
        title = item.title
        subtitle = [item.episodeLine, item.channel].filter { !$0.isEmpty }.joined(separator: "  ·  ")
        synopsis = item.synopsis
        captureStart = nil

        if let lib = item.lib, !item.inProgress {
            mode = .local(lib)
            totalDuration = lib.duration
            let start = startAt ?? store.resumePosition(for: id, duration: lib.duration)
            openLocal(lib, at: start)
        } else if let rec = item.rec {
            if rec.isInProgress {
                mode = .liveRecording(rec, channel: nil)
                totalDuration = rec.duration
                await refreshCaptureStart(rec)
            } else {
                mode = .recording(rec)
                totalDuration = rec.effectiveDuration
            }
            if atLiveEdge && rec.isInProgress {
                await openTimeline(rec, start: nil, live: true)
            } else {
                let start = startAt ?? store.resumePosition(for: id, duration: totalDuration)
                await openTimeline(rec, start: start, live: false)
            }
        } else {
            fail("Recording not found")
        }
    }

    /// Live TV as an append-only stream from tune-in (dvr=1): a recording-like
    /// timeline where the start is when you tuned in and the end is live.
    private func liveChannelPath(_ ch: Channel) -> String {
        "/stream/hls/channel/\(ch.id)?dvr=1"
    }

    /// Open a recording as a full-timeline session. `live` opens an
    /// in-progress recording at its capture point; otherwise start at `start`.
    private func openTimeline(_ rec: Recording, start: Double?, live: Bool) async {
        guard let store else { return }
        gen += 1
        let g = gen
        status = "Starting stream…"
        error = nil
        statusObs = nil
        diag("app calls pause() in openTimeline")
        player.pause()
        releaseSession()
        do {
            // Own task so dismissing mid-start can't strand the session (see openSession).
            let client = store.client
            let s = try await Task { try await client.startTimeline(recordingId: rec.id, start: start, live: live) }.value
            guard g == gen else {
                await client.stopSession(s.sessionId)
                return
            }
            sessionId = s.sessionId
            playlistURL = s.url
            if s.info.timeline {
                usesTimeline = true
                serverOffset = 0
                if s.info.finished == true, let d = s.info.duration, d > 0 { totalDuration = d }
                // An in-progress timeline opens at the live point on its own;
                // otherwise seek to where we asked to start.
                load(url: s.url, seekTo: live ? nil : (start ?? s.info.startPosition))
            } else {
                // Older proxy without timelines: it ignored vod=1 and
                // transcoded from the requested offset.
                usesTimeline = false
                serverOffset = live ? 0 : (start ?? 0)
                load(url: s.url)
            }
        } catch {
            guard g == gen else { return }
            fail("Couldn't start the stream: \(error.localizedDescription)")
        }
    }

    private func recordingPath(_ id: Int, offset: Double) -> String {
        offset > 0 ? "/stream/hls/recording/\(id)?offset=\(Int(offset))" : "/stream/hls/recording/\(id)"
    }

    private func openSession(path: String, offset: Double) async {
        guard let store else { return }
        gen += 1
        let g = gen
        status = "Starting stream…"
        error = nil
        statusObs = nil
        diag("app calls pause() in openSession")
        player.pause()
        releaseSession()
        do {
            // Run the start request in its own task so dismissing the player
            // mid-start (the proxy can take 3-30s for a tuner lock and the
            // first segments) doesn't cancel it. The proxy creates the
            // session either way; we have to learn its id to stop it,
            // otherwise ffmpeg and the Tablo tuner stay held until the
            // proxy's 5-minute reaper.
            let client = store.client
            let s = try await Task { try await client.startStream(path: path) }.value
            guard g == gen else {
                await client.stopSession(s.sessionId)
                return
            }
            sessionId = s.sessionId
            playlistURL = s.url
            serverOffset = offset
            usesTimeline = false
            load(url: s.url)
        } catch {
            guard g == gen else { return }
            fail("Couldn't start the stream: \(error.localizedDescription)")
        }
    }

    private func openLocal(_ lib: LibraryEntry, at start: Double) {
        gen += 1
        releaseSession()
        serverOffset = 0
        usesTimeline = false
        guard let url = store?.client.libraryVideoURL(lib.id) else {
            fail("The proxy address is not a valid URL")
            return
        }
        error = nil
        status = "Loading saved recording…"
        load(url: url, seekTo: start)
    }

    private func load(url: URL, seekTo: Double? = nil) {
        let item = AVPlayerItem(url: url)
        item.externalMetadata = metadataItems()
        statusObs = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            let st = item.status
            let msg = item.error?.localizedDescription
            Task { @MainActor in self?.itemStatusChanged(item, st, message: msg) }
        }
        // Seek whenever a start was asked for, zero included, and only once
        // the item is ready: an in-progress recording is an EVENT playlist,
        // which AVPlayer opens at its live edge, and a seek issued before
        // that is overridden by the jump to live.
        pendingSeek = seekTo.map { max(0, $0) }
        player.replaceCurrentItem(with: item)
        parkLayer()
        diag("app calls play() in load")
        player.play()
        status = "Buffering…"
    }

    private func itemStatusChanged(_ item: AVPlayerItem, _ st: AVPlayerItem.Status, message: String?) {
        switch st {
        case .readyToPlay:
            status = nil
            if let t = pendingSeek, player.currentItem === item {
                pendingSeek = nil
                player.seek(to: CMTime(seconds: t, preferredTimescale: 600))
            }
        case .failed:
            fail("Playback failed: \(message ?? "unknown error")")
        default:
            break
        }
    }

    private func fail(_ message: String) {
        error = message
        status = nil
    }

    /// Stop the previous proxy transcode session. Without this every stream
    /// switch leaves an ffmpeg running (and a live channel holds its Tablo
    /// tuner) until the proxy's 5-minute reaper fires.
    private func releaseSession() {
        let sid = sessionId
        sessionId = nil
        playlistURL = nil
        if let sid, let store {
            Task { await store.client.stopSession(sid) }
        }
    }

    private func metadataItems() -> [AVMetadataItem] {
        func make(_ id: AVMetadataIdentifier, _ value: String) -> AVMetadataItem? {
            guard !value.isEmpty else { return nil }
            let m = AVMutableMetadataItem()
            m.identifier = id
            m.value = value as NSString
            m.extendedLanguageTag = "und"
            return m
        }
        return [
            make(.commonIdentifierTitle, title),
            make(.iTunesMetadataTrackSubTitle, subtitle),
            make(.commonIdentifierDescription, synopsis),
        ].compactMap { $0 }
    }

    // MARK: Seeking

    /// Seek to an absolute position. Within the transcoded range this is a
    /// native seek; beyond it the proxy restarts the transcode at the offset.
    func seek(toAbsolute pos: Double) async {
        let target = max(0, pos)
        switch mode {
        case .idle:
            return
        case .local:
            _ = await player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
            diag("app calls play() in seek")
            player.play()
        default:
            if usesTimeline {
                // The whole timeline is published: always a native seek.
                var t = target
                if let r = seekableRange { t = min(max(t, r.lowerBound), max(r.lowerBound, r.upperBound - 1)) }
                _ = await player.seek(to: CMTime(seconds: t, preferredTimescale: 600))
                player.play()
                return
            }
            let rel = target - serverOffset
            if let r = seekableRange, rel >= r.lowerBound, rel <= r.upperBound - 1 {
                _ = await player.seek(to: CMTime(seconds: rel, preferredTimescale: 600))
                diag("app calls play() in seek")
                player.play()
                return
            }
            await serverSeek(to: target)
        }
    }

    private func serverSeek(to target: Double) async {
        guard let store, let sid = sessionId else { return }
        gen += 1
        let g = gen
        activeSeek = g
        defer { if activeSeek == g { activeSeek = nil } }
        status = "Seeking to \(Fmt.clock(target))…"
        // The old playlist disappears while the proxy restarts ffmpeg; drop
        // the observer so its failure isn't reported as ours.
        statusObs = nil
        diag("app calls pause() in serverSeek")
        player.pause()

        // The proxy serializes seeks per session and answers "superseded" when
        // a newer one reached it first. If requests arrived out of order, an
        // OLDER request of ours may have won; resend so ours is the newest.
        for _ in 0..<3 {
            do {
                let r = try await store.client.seek(session: sid, offset: target)
                guard g == gen else { return }
                _ = await store.client.waitForPlaylist(r.url)
                guard g == gen else { return }
                serverOffset = r.startOffset
                playlistURL = r.url
                load(url: r.url)
                return
            } catch ProxyError.superseded {
                guard g == gen else { return }
                continue
            } catch {
                guard g == gen else { return }
                break
            }
        }

        // The seek failed. The proxy tears the old transcode down before
        // restarting it, so the current item's segments are gone — resuming
        // it would leave a dead player. Open a fresh session at the target.
        guard g == gen else { return }
        store.showToast("Seek failed — reopening the stream")
        await reopen(at: target)
    }

    /// Land this far behind the very end of what's been produced: seeking to
    /// the exact end of a live playlist stalls waiting for the next segment.
    private let liveCushion: Double = 6

    func goLive() async {
        switch mode {
        case .liveChannel:
            if let r = seekableRange {
                _ = await player.seek(to: CMTime(seconds: max(r.lowerBound, r.upperBound - liveCushion), preferredTimescale: 600))
            }
            diag("app calls play() in goLive")
            player.play()
        case .liveRecording:
            guard let edge = liveEdge else { return }
            // If the transcode has caught up with the capture, the end of the
            // seekable range is the live edge; otherwise restart there.
            if let r = seekableRange, serverOffset + r.upperBound >= edge - 20 {
                _ = await player.seek(to: CMTime(seconds: max(r.lowerBound, r.upperBound - liveCushion), preferredTimescale: 600))
                diag("app calls play() in goLive")
                player.play()
            } else {
                await seek(toAbsolute: max(0, edge - 8))
            }
        default:
            break
        }
    }

    // MARK: Lifecycle loops

    private func startLoops() {
        stopLoops()
        loops.append(Task { [weak self] in await self?.keepAliveLoop() })
        loops.append(Task { [weak self] in await self?.resumeLoop() })
        loops.append(Task { [weak self] in await self?.liveStatusLoop() })
    }

    private func stopLoops() {
        for t in loops { t.cancel() }
        loops.removeAll()
    }

    /// The proxy reaps sessions after 5 idle minutes (a paused player stops
    /// fetching segments). A HEAD on the playlist keeps ours alive and, on a
    /// 404, tells us to reopen at the current position.
    private func keepAliveLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(60))
            if Task.isCancelled { return }
            await checkSession()
        }
    }

    func checkSession() async {
        guard let store, let url = playlistURL, !isLocal, activeSeek == nil else { return }
        let g = gen
        if let alive = await store.client.playlistAlive(url), !alive {
            // Re-check after the probe: a seek or reopen that started while it
            // was in flight owns the session now.
            guard g == gen, activeSeek == nil, playlistURL == url else { return }
            await reopen(at: absolutePosition)
        }
    }

    /// Open a fresh session at a position (after the proxy reaped ours, or a
    /// server seek failed).
    private func reopen(at pos: Double) async {
        switch mode {
        case .liveChannel(let ch):
            await openSession(path: liveChannelPath(ch), offset: 0)
        case .liveRecording(let rec, _), .recording(let rec):
            if usesTimeline {
                await openTimeline(rec, start: pos, live: false)
            } else {
                await openSession(path: recordingPath(rec.id, offset: pos), offset: pos)
            }
        default:
            break
        }
    }

    private func resumeLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(5))
            if Task.isCancelled { return }
            saveResume()
        }
    }

    private func saveResume() {
        guard let id = recordingId, let store else { return }
        store.saveResume(id, position: absolutePosition)
    }

    /// While watching an in-progress recording, poll its capture state so the
    /// player reacts when the capture ends — on schedule, stopped from this
    /// app, or stopped elsewhere.
    private func liveStatusLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(10))
            if Task.isCancelled { return }
            guard let store, let rec = liveRecording else { continue }
            guard let s = try? await store.client.recordingStatus(rec.id) else { continue }
            if !s.state.isEmpty && s.state != "recording" {
                await endLiveWatch(state: s.state, recordedDuration: s.recordedDuration)
            } else if liveRecording?.id == rec.id {
                updateCaptureStart(rec, recorded: s.recordedDuration)
            }
        }
    }

    /// The capture behind the stream has ended. If the viewer picked the
    /// channel and is near the live edge, they're watching TV: reopen the
    /// direct channel stream so playback continues into the next show.
    /// Otherwise the player becomes plain playback of what was captured.
    func endLiveWatch(state: String?, recordedDuration: Double?) async {
        guard case .liveRecording(let rec, let ch) = mode, let store else { return }
        store.markRecordingEnded(rec.idString, state: state ?? "finished", recordedDuration: recordedDuration)

        // "Near live" means near where the capture actually got to — not the
        // end of what's been transcoded, which lags on a slow encoder and is
        // empty for a few seconds after any (re)open or seek.
        var nearLive = false
        if let rd = recordedDuration, rd > 0 {
            nearLive = rd - absolutePosition < 60
        } else if let edge = liveEdge {
            nearLive = edge - absolutePosition < 60
        } else if let r = seekableRange {
            let t = player.currentTime().seconds
            nearLive = (r.upperBound - (t.isFinite ? t : 0)) < 60
        }
        if let ch, nearLive {
            store.showToast("Recording ended — continuing live")
            await openChannel(ch)
            return
        }
        mode = .recording(rec)
        if let rd = recordedDuration, rd > 0 {
            totalDuration = rd
        } else {
            totalDuration = max(rec.duration, serverOffset + (seekableRange?.upperBound ?? 0))
        }
        store.showToast("Recording ended")
    }

    /// The remote's Play/Pause button. With AVPlayerViewController hosted in a
    /// SwiftUI view, SwiftUI can take this press before the player sees it
    /// (clicking the clickpad still reaches the player). Handle it here, but
    /// only if the player didn't react on its own, so a press that does reach
    /// AVKit is never toggled twice.
    func handlePlayPause() {
        let wasPaused = player.rate == 0
        diag("onPlayPauseCommand (remote Play/Pause) wasPaused=\(wasPaused)")
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, (self.player.rate == 0) == wasPaused else { return }
            if wasPaused { self.player.play() } else { self.player.pause() }
        }
    }

    /// Stop the capture we're watching (keeps the partial).
    func stopCapture() async {
        guard let store, let rec = liveRecording else { return }
        // If the stop failed the capture is still running (the store already
        // toasted why); don't pretend it ended.
        guard await store.stopRecording(rec.idString) else { return }
        await endLiveWatch(state: "finished", recordedDuration: nil)
    }

    private var diagTicks = 0

    private func tick() {
        diagTicks += 1
        if diagTicks % 5 == 0 {
            let sk = player.currentItem?.seekableTimeRanges.map { r -> String in
                let t = r.timeRangeValue; return String(format: "%.1f+%.1f", t.start.seconds, t.duration.seconds)
            } ?? []
            let dur = player.currentItem?.duration.seconds ?? .nan
            let focused = focusedView().map { String(describing: type(of: $0)) } ?? "nil"
            diag("tick rate=\(player.rate) t=\(String(format: "%.1f", player.currentTime().seconds)) dur=\(dur) seekable=\(sk) focus=\(focused)")
        }
        clock.position = absolutePosition
        clock.seekableEnd = serverOffset + (seekableRange?.upperBound ?? 0)
        clock.isPlaying = player.timeControlStatus == .playing
        updateBehindLive()
    }

    /// How far behind live we are, for the modes that have a live edge.
    var secondsBehindLive: Double? {
        switch mode {
        case .liveChannel:
            // The end of the DVR window is the live edge.
            guard let r = seekableRange else { return nil }
            let t = player.currentTime().seconds
            return r.upperBound - (t.isFinite ? t : 0)
        case .liveRecording:
            guard let edge = liveEdge else { return nil }
            return edge - absolutePosition
        default:
            return nil
        }
    }

    /// Show Go Live past 40s behind, hide it again under 25s. The gap stops it
    /// flickering: players naturally sit ~10-25s behind the true edge.
    private func updateBehindLive() {
        guard let behind = secondsBehindLive, status == nil else {
            if behindLive && !isLive { behindLive = false }
            return
        }
        let next = behindLive ? behind > 25 : behind > 40
        if next != behindLive { behindLive = next }
    }

    func teardown() {
        gen += 1
        activeSeek = nil
        behindLive = false
        saveResume()
        stopLoops()
        statusObs = nil
        diag("app calls pause() in teardown")
        player.pause()
        player.replaceCurrentItem(with: nil)
        parkedLayer.removeFromSuperlayer()
        parkedLayer.player = nil
        releaseSession()
        mode = .idle
    }
}

// MARK: - SwiftUI

struct PlayerView: View {
    /// Owned by the store, so playback survives dismissing this view (it
    /// continues in the mini player).
    @ObservedObject var ctl: PlaybackController
    @EnvironmentObject var store: AppStore
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PlayerContainer(ctl: ctl, store: store)
                .ignoresSafeArea()
            if let err = ctl.error {
                VStack(spacing: 24) {
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 60))
                    Text(err).multilineTextAlignment(.center).frame(maxWidth: 900)
                    HStack(spacing: 30) {
                        Button("Try again") {
                            if let r = ctl.currentRequest { Task { await ctl.open(r, store: store) } }
                        }
                        Button("Close") { store.closeMain() }
                    }
                }
                .padding(60)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
            } else if let s = ctl.status {
                VStack(spacing: 20) {
                    ProgressView()
                    Text(s).foregroundStyle(.secondary)
                    if !ctl.title.isEmpty { Text(ctl.title).font(.headline) }
                }
                .padding(40)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
            }
        }
        // Menu shrinks to the mini player; playback continues.
        .onExitCommand { store.playerFullScreen = false }
        .onPlayPauseCommand { ctl.handlePlayPause() }
        .onChange(of: scenePhase) { _, phase in
            // Coming back from the background: the proxy may have reaped the
            // session while we weren't fetching segments.
            if phase == .active { Task { await ctl.checkSession() } }
        }
    }
}

/// AVPlayerViewController that owns pause/resume.
///
/// On an Apple TV, tvOS's player declines to pause our live channel stream
/// (a sliding-window LIVE playlist) even with a rewind window, while the
/// underlying AVPlayer pauses it fine. Its internal views also consume the
/// Play/Pause button, so a press never reaches the view controller or
/// SwiftUI. So:
/// - Play/Pause is taken by a gesture recognizer on our view, which sees the
///   press before the player's internal views, and we toggle AVPlayer directly.
/// - A clickpad click (Select) is left to the player (it also activates
///   transport-bar buttons), but when the video itself has focus and the
///   player didn't react, we toggle. Never twice: only if the state is unchanged.
final class TabloPlayerViewController: AVPlayerViewController, UIGestureRecognizerDelegate, AVPlayerViewControllerDelegate {
    private var remoteTargets: [(MPRemoteCommand, Any)] = []
    private var toggleInFlight = false
    /// Presses taken for ourselves (Menu hiding the controls, presses on the
    /// corner tile): not passed on, nor their ends.
    private var menusHidingControls = Set<ObjectIdentifier>()
    private weak var menuRecognizer: UIGestureRecognizer?
    /// Takes Select while the corner tile is highlighted, ahead of the
    /// focused transport-bar control, to swap instead.
    private var lastFocusMove = Date.distantPast
    weak var store: AppStore?
    /// Leave full screen (Menu with nothing on screen but the video).
    var onExit: (() -> Void)?

    override func viewDidLoad() {
        super.viewDidLoad()
        // Native Picture in Picture: the transport bar's PiP button sends the
        // video to tvOS's floating window, which stays up over the browse
        // screens and over other apps (see the AppStore's systemPip*).
        allowsPictureInPicturePlayback = true
        delegate = self
        // The player's own recognizer takes the Play/Pause press exclusively,
        // so ours must be allowed to recognize alongside it.
        let tap = UITapGestureRecognizer(target: self, action: #selector(playPausePressed))
        tap.allowedPressTypes = [NSNumber(value: UIPress.PressType.playPause.rawValue)]
        tap.delegate = self
        view.addGestureRecognizer(tap)
        // Menu while the controls are up should hide them, but here it
        // closes the whole player: AVKit's own Menu recognizer closes it (with
        // a transport-bar button focused), or the press reaches the
        // full-screen cover. This recognizer, which AVKit's must wait for,
        // holds AVKit off; pressesBegan keeps the press from the cover.
        let menu = UITapGestureRecognizer(target: self, action: #selector(menuTakenFromAVKit))
        menu.allowedPressTypes = [NSNumber(value: UIPress.PressType.menu.rawValue)]
        menu.cancelsTouchesInView = false
        menu.delegate = self
        view.addGestureRecognizer(menu)
        menuRecognizer = menu
        let swipe = UIPanGestureRecognizer(target: self, action: #selector(touchedAfterHide))
        swipe.cancelsTouchesInView = false
        swipe.delegate = self
        view.addGestureRecognizer(swipe)
        // Up from the transport bar's top row selects the corner tile.
        let up = UISwipeGestureRecognizer(target: self, action: #selector(upPressed))
        up.direction = .up
        up.cancelsTouchesInView = false
        up.delegate = self
        view.addGestureRecognizer(up)
        let upClick = UITapGestureRecognizer(target: self, action: #selector(upPressed))
        upClick.allowedPressTypes = [NSNumber(value: UIPress.PressType.upArrow.rawValue)]
        upClick.cancelsTouchesInView = false
        upClick.delegate = self
        view.addGestureRecognizer(upClick)
        let down = UISwipeGestureRecognizer(target: self, action: #selector(downPressed))
        down.direction = .down
        down.cancelsTouchesInView = false
        down.delegate = self
        view.addGestureRecognizer(down)
        pipFocus.onFocus = { [weak self] focused in self?.store?.pipHighlighted = focused }
        view.addSubview(pipFocus)
        NotificationCenter.default.addObserver(self, selector: #selector(focusMoved),
                                               name: UIFocusSystem.didUpdateNotification, object: nil)
    }

    @objc private func focusMoved() { lastFocusMove = Date() }

    // MARK: System Picture in Picture

    /// The cover is SwiftUI's to dismiss, not AVKit's; the store does it.
    func playerViewControllerShouldAutomaticallyDismissAtPictureInPictureStart(_ vc: AVPlayerViewController) -> Bool {
        false
    }

    func playerViewControllerWillStartPictureInPicture(_ vc: AVPlayerViewController) {
        store?.systemPipWillStart(self)
    }

    func playerViewController(_ vc: AVPlayerViewController, failedToStartPictureInPictureWithError error: Error) {
        diag("system PiP failed: \(error.localizedDescription)")
        store?.systemPipFailed(self)
    }

    func playerViewController(_ vc: AVPlayerViewController,
                              restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping (Bool) -> Void) {
        guard let store else { return completion(false) }
        store.systemPipRestore(self, completion: completion)
    }

    func playerViewControllerDidStopPictureInPicture(_ vc: AVPlayerViewController) {
        store?.systemPipDidStop(self)
    }

    // MARK: Corner tile focus

    /// A transparent stand-in for the corner tile (which lives in AVKit's
    /// content overlay, below the controls, where it can't take focus).
    private let pipFocus = PipFocusView()
    /// The transport-bar control focus came from, to go back to.
    private weak var focusBeforePip: UIView?
    /// Where an explicit focus move should land (nil: AVKit's choice).
    private var focusTarget: UIFocusEnvironment?

    override var preferredFocusEnvironments: [UIFocusEnvironment] {
        if let t = focusTarget { return [t] }
        return super.preferredFocusEnvironments
    }

    private func moveFocus(to target: UIFocusEnvironment?) {
        focusTarget = target ?? super.preferredFocusEnvironments.first
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
        focusTarget = nil
    }

    private var pipHasFocus: Bool { focusedView() === pipFocus }

    /// An Up that AVKit has nowhere to take (focus already on the transport
    /// bar's top row, so it doesn't move) moves focus to the corner tile.
    /// Judged by whether focus moved, not by AVKit's private view classes:
    /// focus must have been still before the Up and stay still just after it.
    @objc private func upPressed() {
        guard let store, store.pip != nil, !pipHasFocus,
              controlsShowing, presentedViewController == nil,
              Date().timeIntervalSince(lastFocusMove) > 0.4 else { return }
        let at = Date()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, self.lastFocusMove < at, self.controlsShowing,
                  self.presentedViewController == nil, store.pip != nil,
                  store.pipTileFrame.width > 0 else { return }
            self.focusBeforePip = focusedView()
            self.pipFocus.frame = self.view.convert(store.pipTileFrame, from: nil)
            self.pipFocus.isEnabled = true
            self.moveFocus(to: self.pipFocus)
            diag("up with nowhere to go; corner tile focused=\(self.pipHasFocus) frame=\(self.pipFocus.frame)")
            // AVKit hides its controls after a few idle seconds; don't leave
            // focus on an invisible tile when it does.
            while self.pipHasFocus {
                try? await Task.sleep(for: .milliseconds(500))
                if !self.controlsShowing || store.pip == nil { self.leavePip(back: false) }
            }
            self.pipFocus.isEnabled = false
        }
    }

    @objc private func downPressed() {
        if pipHasFocus { leavePip(back: true) }
    }

    /// Focus off the corner tile: back to the control it came from, or to
    /// AVKit's default.
    private func leavePip(back: Bool) {
        let target = back ? focusBeforePip : nil
        pipFocus.isEnabled = false
        moveFocus(to: target)
        diag("left the corner tile; focus=\(focusedView().map { String(describing: type(of: $0)) } ?? "nil")")
    }

    @objc private func touchedAfterHide() { restoreControls() }

    private func restoreControls() {
        if !showsPlaybackControls { showsPlaybackControls = true }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // tvOS may also deliver the button as a media remote command to the
        // now-playing app; listen there too. All paths share one toggle.
        let cc = MPRemoteCommandCenter.shared()
        func add(_ cmd: MPRemoteCommand, _ name: String, play: Bool?) {
            let token = cmd.addTarget { [weak self] _ in
                self?.backupToggle(source: "remote command \(name)", play: play)
                return .success
            }
            remoteTargets.append((cmd, token))
        }
        add(cc.togglePlayPauseCommand, "togglePlayPause", play: nil)
        add(cc.pauseCommand, "pause", play: false)
        add(cc.playCommand, "play", play: true)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        for (cmd, token) in remoteTargets { cmd.removeTarget(token) }
        remoteTargets.removeAll()
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        g !== menuRecognizer
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        g === menuRecognizer
    }

    /// Decided when Menu goes down (the hide changes the answer by the time
    /// it comes up): ours, or AVKit's as usual.
    private var menuIsOurs = false

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive press: UIPress) -> Bool {
        if g === menuRecognizer { menuIsOurs = !showsPlaybackControls || pipHasFocus || menuShouldHideControls }
        return true
    }

    /// Failing when it isn't ours lets AVKit's Menu recognizer, which waits
    /// for this one, go ahead.
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        g !== menuRecognizer || menuIsOurs
    }

    @objc private func menuTakenFromAVKit() {}

    /// Menu hides the controls when they're up (and no transport-bar menu
    /// is open over them, which Menu closes as usual).
    private var menuShouldHideControls: Bool {
        guard presentedViewController == nil else { return false }
        if let v = focusedView(),
           String(describing: type(of: v)).contains("OverlayToolCell") { return true }
        return controlsShowing
    }

    private weak var dimmingView: UIView?

    /// AVKit has no public "controls visible": its dimming layer behind the
    /// title and transport bar is opaque exactly while they're shown.
    private var controlsShowing: Bool {
        if dimmingView == nil {
            func find(_ v: UIView) -> UIView? {
                if String(describing: type(of: v)) == "AVNowPlayingDimmingView" { return v }
                for c in v.subviews { if let f = find(c) { return f } }
                return nil
            }
            dimmingView = find(view)
        }
        guard showsPlaybackControls, let d = dimmingView else { return false }
        return !d.isHidden && d.alpha > 0.5
    }

    @objc private func playPausePressed() {
        restoreControls()
        backupToggle(source: "Play/Pause gesture")
    }

    /// Act on a play/pause request if the player itself doesn't. `play` is
    /// the explicit target (play / pause commands); nil means toggle. One
    /// action per press no matter how many paths report it.
    private func backupToggle(source: String, play: Bool? = nil) {
        guard let p = player else { return }
        diag("\(source) rate=\(p.rate) inFlight=\(toggleInFlight)")
        guard !toggleInFlight else { return }
        let wasPaused = p.rate == 0
        let wantPlaying = play ?? wasPaused
        guard wantPlaying == wasPaused else { return }   // already in the requested state
        toggleInFlight = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            defer { self?.toggleInFlight = false }
            guard (p.rate == 0) == wasPaused else { return }   // the player handled it
            diag("player ignored \(source); \(wantPlaying ? "playing" : "pausing") ourselves")
            if wantPlaying { p.play() } else { p.pause() }
        }
    }

    /// True when focus is on the video surface rather than a control in the
    /// transport bar (Channels, Go Live, Jump to, the scrubber...).
    private var videoHasFocus: Bool {
        guard let v = focusedView() else { return false }
        return String(describing: type(of: v)).contains("FocusContainer")
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if pipHasFocus {
            // On the corner tile: Select swaps (focus stays, so Select again
            // swaps back), Down and Menu go back to the transport bar.
            for press in presses {
                switch press.type {
                case .select:
                    diag("select on the corner tile; swapping")
                    store?.swapPip()
                case .downArrow, .menu:
                    leavePip(back: true)
                default: continue
                }
                menusHidingControls.insert(ObjectIdentifier(press))
            }
            let rest = presses.filter { !menusHidingControls.contains(ObjectIdentifier($0)) }
            if !rest.isEmpty { super.pressesBegan(rest, with: event) }
            return
        }
        for press in presses where press.type == .select {
            guard let p = player, videoHasFocus else { continue }
            let wasPaused = p.rate == 0
            diag("select on video; rate=\(p.rate)")
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard let self, (p.rate == 0) == wasPaused, self.presentedViewController == nil else { return }
                diag("player ignored select; toggling ourselves (wasPaused=\(wasPaused))")
                if wasPaused { p.play() } else { p.pause() }
            }
        }
        var rest = presses
        for press in presses where press.type == .menu {
            if !showsPlaybackControls {
                // Hidden by an earlier Menu: AVKit ignores Menu while its
                // controls are off, so leave full screen ourselves.
                rest.remove(press)
                menusHidingControls.insert(ObjectIdentifier(press))
                showsPlaybackControls = true
                onExit?()
            } else if menuShouldHideControls {
                rest.remove(press)
                menusHidingControls.insert(ObjectIdentifier(press))
                diag("menu with the controls up; hiding them")
                // Turning them back on shows them again, so they stay off
                // until the next press or swipe.
                showsPlaybackControls = false
            }
        }
        if rest.count == presses.count { restoreControls() }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = presses.filter { menusHidingControls.remove(ObjectIdentifier($0)) == nil }
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = presses.filter { menusHidingControls.remove(ObjectIdentifier($0)) == nil }
        if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
    }
}

/// The system player (native transport bar, scrubbing, skip) with our
/// record / jump-to menus and a swipe-down info panel.
struct PlayerContainer: UIViewControllerRepresentable {
    @ObservedObject var ctl: PlaybackController
    @ObservedObject var store: AppStore

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        // Coming back from the system PiP window: present the controller the
        // video is floating in, so it animates back into it. It's already
        // set up (menus, info tab, corner tile).
        if let vc = store.restoringSystemPip {
            store.restoringSystemPip = nil
            context.coordinator.apply(to: vc, ctl: ctl)
            return vc
        }
        let vc = TabloPlayerViewController()
        vc.store = store
        vc.onExit = { [weak store] in store?.playerFullScreen = false }
        vc.player = ctl.player
        vc.playbackControlsIncludeInfoViews = true
        vc.requiresLinearPlayback = false
        // tvOS already adds its own "Info" tab (title, description, From
        // Beginning) from the item's metadata, so ours gets a distinct name
        // and shows only what that tab can't: mode, position, source. It
        // reads the store's current main stream, so it follows a PiP swap.
        let info = UIHostingController(rootView: InfoPanelView(store: store))
        info.title = "Status"
        info.preferredContentSize = CGSize(width: 1920, height: 380)
        vc.customInfoViewControllers = [info]
        installPipOverlay(on: vc)
        context.coordinator.apply(to: vc, ctl: ctl)
        return vc
    }

    /// The picture-in-picture tile goes in AVKit's content overlay: the layer
    /// between the video and the playback controls, so the transport bar and
    /// the swipe-down info panel draw over it and it can never take focus.
    private func installPipOverlay(on vc: AVPlayerViewController) {
        vc.loadViewIfNeeded()
        guard let overlay = vc.contentOverlayView else { return }
        let host = UIHostingController(rootView: PipOverlayView(store: store))
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        host.view.translatesAutoresizingMaskIntoConstraints = false
        vc.addChild(host)
        overlay.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: overlay.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
        ])
        host.didMove(toParent: vc)
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        context.coordinator.apply(to: vc, ctl: ctl)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(ctl: ctl, store: store)
    }

    @MainActor
    final class Coordinator {
        private(set) var ctl: PlaybackController
        let store: AppStore
        private var signature = ""

        init(ctl: PlaybackController, store: AppStore) {
            self.ctl = ctl
            self.store = store
        }

        /// Rebuild the transport bar menus only when their content changed;
        /// replacing them while open would dismiss the menu. After a PiP swap
        /// the main controller is a different object: point the system player
        /// at its AVPlayer (both keep playing; only the roles change).
        func apply(to vc: AVPlayerViewController, ctl: PlaybackController) {
            if self.ctl !== ctl {
                self.ctl = ctl
                signature = ""
            }
            if vc.player !== ctl.player { vc.player = ctl.player }
            let (items, sig) = buildMenu()
            guard sig != signature else { return }
            signature = sig
            vc.transportBarCustomMenuItems = items
            // No persistent corner button: Apple reserves contextual actions
            // for brief moments (Skip Intro), and one that's focused when it
            // appears would turn the next Select press into a jump.
            vc.contextualActions = []
        }

        private func buildMenu() -> ([UIMenuElement], String) {
            var items: [UIMenuElement] = []
            var sig: [String] = []

            // Go Live, only while meaningfully behind the edge — the live-TV
            // app convention: a red LIVE badge when current, a jump-to-live
            // action in the transport bar when not.
            if ctl.isLive && ctl.behindLive {
                items.append(UIAction(title: "Go Live", image: UIImage(systemName: "dot.radiowaves.left.and.right")) { [ctl] _ in
                    Task { @MainActor in await ctl.goLive() }
                })
                sig.append("golive")
            }

            // Channel changing while watching live TV. The Siri Remote has no
            // channel buttons and its swipes belong to the player, so a menu
            // plus a one-press "last channel" is the standard pattern.
            if let current = ctl.channel {
                if let prev = ctl.previousChannel, prev.id != current.id {
                    items.append(UIAction(title: "Back to \(prev.number)", image: UIImage(systemName: "arrow.uturn.backward")) { [ctl] _ in
                        Task { @MainActor in await ctl.switchChannel(to: prev) }
                    })
                    sig.append("prev:\(prev.id)")
                }
                let now = Date()
                var chSig: [String] = []
                let channelItems: [UIMenuElement] = store.visibleChannels.map { ch in
                    let airing = store.currentAiring(for: ch.id, at: now)
                    chSig.append("\(ch.id)@\(Int(airing?.start.timeIntervalSince1970 ?? 0))")
                    var subtitle = airing?.displayTitle ?? ""
                    if store.isChannelRecording(ch.id) { subtitle = subtitle.isEmpty ? "Recording" : "● " + subtitle }
                    let action = UIAction(title: "\(ch.number)  \(ch.name)",
                                          subtitle: subtitle.isEmpty ? nil : subtitle,
                                          state: ch.id == current.id ? .on : .off) { [ctl] _ in
                        Task { @MainActor in await ctl.switchChannel(to: ch) }
                    }
                    return action
                }
                if !channelItems.isEmpty {
                    items.append(UIMenu(title: "Channels", image: UIImage(systemName: "list.bullet"), children: channelItems))
                    sig.append("ch:\(current.id):" + chSig.joined(separator: ","))
                }
            }

            // Picture in picture: manage the second stream, or start one on a
            // channel. (Recordings go into the corner from the Recordings
            // screen, where they can be picked.)
            if let pip = pipMenu(&sig) { items.append(pip) }

            // Record menu for the channel being watched
            if let ch = ctl.channel {
                let airing = store.currentAiring(for: ch.id)
                let capturing: Recording? = store.isChannelRecording(ch.id)
                    ? (ctl.liveRecording ?? store.inProgressRecording(on: ch)) : nil
                let actions = store.recordActions(showId: nil, airing: airing, channel: ch, capturing: capturing)
                var children: [UIMenuElement] = actions.map { a in
                    UIAction(title: a.title, attributes: a.destructive ? [.destructive] : []) { _ in
                        Task { @MainActor in await a.perform() }
                    }
                }
                if children.isEmpty {
                    children = [UIAction(title: "No guide data for this channel", attributes: [.disabled]) { _ in }]
                }
                let mark = airing.map { store.recordMark(for: $0, on: ch) } ?? AppStore.RecordMark.notScheduled
                let recording = capturing != nil || mark == .recordingNow
                let title = recording ? "Recording" : (mark == .scheduled ? "Scheduled" : "Record")
                items.append(UIMenu(title: title,
                                    image: UIImage(systemName: recording ? "record.circle.fill" : "record.circle"),
                                    children: children))
                sig.append("rec:\(title):" + actions.map { $0.id }.joined(separator: ","))
            } else if ctl.liveRecording != nil {
                let stop = UIAction(title: "Stop recording (keep partial)", attributes: [.destructive]) { [ctl] _ in
                    Task { @MainActor in await ctl.stopCapture() }
                }
                items.append(UIMenu(title: "Recording", image: UIImage(systemName: "record.circle.fill"), children: [stop]))
                sig.append("liverec")
            }

            // Jump-to menu, only for legacy (non-timeline) sessions where the
            // transport bar can only scrub what's been transcoded so far. A
            // timeline session scrubs the whole recording natively.
            if !ctl.isLocal, !ctl.usesTimeline, ctl.recordingId != nil {
                let total = ctl.totalDuration
                var limit = total
                if let edge = ctl.liveEdge { limit = total > 0 ? min(total, edge) : edge }
                if limit > 120 {
                    var children: [UIMenuElement] = [
                        UIAction(title: "Start over", image: UIImage(systemName: "backward.end")) { [ctl] _ in
                            Task { @MainActor in await ctl.seek(toAbsolute: 0) }
                        },
                    ]
                    let step = jumpStep(limit)
                    var t = step
                    while t < limit - 60 {
                        let target = t
                        children.append(UIAction(title: Fmt.clock(target)) { [ctl] _ in
                            Task { @MainActor in await ctl.seek(toAbsolute: target) }
                        })
                        t += step
                    }
                    items.append(UIMenu(title: "Jump to", image: UIImage(systemName: "clock.arrow.circlepath"), children: children))
                    sig.append("jump:\(children.count)")
                }
            }
            return (items, sig.joined(separator: "|"))
        }

        private func pipMenu(_ sig: inout [String]) -> UIMenu? {
            var children: [UIMenuElement] = []
            let store = self.store
            if let p = store.pip {
                let what = store.pipTitle ?? "Picture in Picture"
                children.append(UIAction(title: "Swap with \(what)", image: UIImage(systemName: "arrow.left.arrow.right")) { _ in
                    Task { @MainActor in store.swapPip() }
                })
                if p.error != nil {
                    children.append(UIAction(title: "Retry \(what)", image: UIImage(systemName: "arrow.clockwise")) { _ in
                        Task { @MainActor in store.retryPip() }
                    })
                } else {
                    children.append(UIAction(title: "Pause / resume \(what)", image: UIImage(systemName: "playpause")) { _ in
                        Task { @MainActor in store.togglePipPause() }
                    })
                }
                children.append(UIAction(title: "Close \(what)", image: UIImage(systemName: "xmark.rectangle"), attributes: [.destructive]) { _ in
                    Task { @MainActor in store.closePip() }
                })
                let corners: [UIMenuElement] = PipCorner.allCases.map { c in
                    UIAction(title: c.title, state: c == store.pipCorner ? .on : .off) { _ in
                        Task { @MainActor in store.pipCorner = c }
                    }
                }
                children.append(UIMenu(title: "Corner", image: UIImage(systemName: "rectangle.inset.topright.filled"), children: corners))
                let sizes: [UIMenuElement] = PipSize.allCases.map { z in
                    UIAction(title: z.title, state: z == store.pipSize ? .on : .off) { _ in
                        Task { @MainActor in store.pipSize = z }
                    }
                }
                children.append(UIMenu(title: "Size", image: UIImage(systemName: "arrow.up.left.and.arrow.down.right"), children: sizes))
                sig.append("pip:\(what):\(p.error == nil):\(store.pipCorner.rawValue):\(store.pipSize.rawValue)")
            } else {
                sig.append("pip:none")
            }

            // Channels available for the corner: everything but what the main
            // stream is already showing.
            let mainChannel = ctl.channel?.id
            let now = Date()
            var chSig: [String] = []
            let channelItems: [UIMenuElement] = store.visibleChannels.filter { $0.id != mainChannel }.map { ch in
                let airing = store.currentAiring(for: ch.id, at: now)
                chSig.append("\(ch.id)@\(Int(airing?.start.timeIntervalSince1970 ?? 0))")
                var subtitle = airing?.displayTitle ?? ""
                if store.isChannelRecording(ch.id) { subtitle = subtitle.isEmpty ? "Recording" : "● " + subtitle }
                let isPip = store.pip?.channel?.id == ch.id
                return UIAction(title: "\(ch.number)  \(ch.name)",
                                subtitle: subtitle.isEmpty ? nil : subtitle,
                                state: isPip ? .on : .off) { _ in
                    Task { @MainActor in store.playInPip(PlayRequest(kind: .channel(ch))) }
                }
            }
            if !channelItems.isEmpty {
                children.append(UIMenu(title: store.pip == nil ? "Open a channel in the corner" : "Change the corner channel",
                                       image: UIImage(systemName: "tv"), children: channelItems))
                sig.append("pipch:\(store.pip?.channel?.id ?? 0):" + chSig.joined(separator: ","))
            }
            guard !children.isEmpty else { return nil }
            return UIMenu(title: "Picture in Picture", image: UIImage(systemName: "pip"), children: children)
        }

        private func jumpStep(_ limit: Double) -> Double {
            let raw = limit / 12
            let steps: [Double] = [300, 600, 900, 1200, 1800, 3600]
            return steps.first { $0 >= raw } ?? 3600
        }
    }
}

/// Swipe-down "Status" tab: playback mode, where we are relative to the live
/// edge or the end, and the source. Title and synopsis are left to the
/// system's own Info tab next to it.
struct InfoPanelView: View {
    @ObservedObject var store: AppStore

    var body: some View {
        if let ctl = store.playback {
            InfoPanelBody(ctl: ctl, store: store)
                .id(ObjectIdentifier(ctl))   // a PiP swap changes which controller is main
        }
    }
}

private struct InfoPanelBody: View {
    @ObservedObject var ctl: PlaybackController
    @ObservedObject var store: AppStore
    @ObservedObject var clock: PlaybackClock

    init(ctl: PlaybackController, store: AppStore) {
        self.ctl = ctl
        self.store = store
        _clock = ObservedObject(wrappedValue: ctl.clock)
    }

    private var sourceLabel: String {
        switch ctl.mode {
        case .idle: return ""
        case .liveChannel: return "Live from the Tablo tuner"
        case .liveRecording: return "Recording in progress on the Tablo"
        case .recording: return "Tablo recording"
        case .local: return "Saved copy on the proxy host"
        }
    }

    private var positionLine: String {
        switch ctl.mode {
        case .liveChannel:
            let behind = clock.seekableEnd - clock.position
            return behind > 15 ? "\(Fmt.clock(behind)) behind live" : "At the live edge"
        case .liveRecording:
            var s = Fmt.clock(clock.position)
            if let edge = ctl.liveEdge {
                let behind = edge - clock.position
                s += behind > 15 ? "  ·  \(Fmt.clock(behind)) behind live" : "  ·  live"
            }
            if ctl.totalDuration > 0 { s += "  ·  scheduled \(Fmt.duration(ctl.totalDuration))" }
            return s
        case .recording, .local:
            let total = ctl.totalDuration
            return total > 0 ? "\(Fmt.clock(clock.position)) / \(Fmt.clock(total))" : Fmt.clock(clock.position)
        case .idle:
            return ""
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 60) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 14) {
                    if ctl.isLive { Badge("LIVE", .red) }
                    if ctl.liveRecording != nil { Badge("RECORDING", .red) }
                    if ctl.isLocal { Badge("SAVED", .green) }
                    Text(ctl.title).font(.title2).bold()
                }
                Text(sourceLabel).font(.headline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: 1100, alignment: .leading)
            Spacer()
            VStack(alignment: .trailing, spacing: 10) {
                Text(positionLine).font(.title3.monospacedDigit())
                if let ch = ctl.channel, let a = store.currentAiring(for: ch.id) {
                    Text("\(Fmt.time(a.start)) – \(Fmt.time(a.end))").font(.callout).foregroundStyle(.secondary)
                }
                if let pipTitle = store.pipTitle {
                    Text("Picture in picture: \(pipTitle)").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 80)
        .padding(.vertical, 30)
    }
}

// MARK: - Picture in picture tile

/// Focusable, invisible, over the corner tile: lets focus move up from the
/// transport bar onto the tile. The tile draws the highlight.
final class PipFocusView: UIView {
    var isEnabled = false
    var onFocus: ((Bool) -> Void)?
    override var canBecomeFocused: Bool { isEnabled }
    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        onFocus?(context.nextFocusedView === self)
    }
}

/// Hosted in the player's content overlay: places the second stream's video
/// in the chosen corner, inside the safe area, never focusable.
struct PipOverlayView: View {
    @ObservedObject var store: AppStore

    private var alignment: Alignment {
        switch store.pipCorner {
        case .topLeft: return .topLeading
        case .topRight: return .topTrailing
        case .bottomLeft: return .bottomLeading
        case .bottomRight: return .bottomTrailing
        }
    }

    var body: some View {
        ZStack(alignment: alignment) {
            Color.clear
            if let p = store.pip {
                PipTile(ctl: p, width: store.pipSize.width, highlighted: store.pipHighlighted)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { store.pipTileFrame = $0 }
                    .padding(.horizontal, 40)
                    .padding(.vertical, 30)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.2), value: store.pipCorner)
        .animation(.easeInOut(duration: 0.2), value: store.pipSize)
        .animation(.easeInOut(duration: 0.2), value: store.pip == nil)
        .animation(.easeInOut(duration: 0.15), value: store.pipHighlighted)
    }
}

private struct PipTile: View {
    @ObservedObject var ctl: PlaybackController
    let width: CGFloat
    var highlighted = false

    var body: some View {
        ZStack {
            PlayerLayerView(player: ctl.player)
            if highlighted && ctl.error == nil && ctl.status == nil {
                VStack {
                    Spacer()
                    Label("Select to swap", systemImage: "arrow.left.arrow.right")
                        .font(.caption).bold()
                        .padding(.horizontal, 14).padding(.vertical, 6)
                        .background(.black.opacity(0.6), in: Capsule())
                        .padding(.bottom, 12)
                }
            }
            if let err = ctl.error {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle").font(.title2)
                    Text(err).font(.caption).multilineTextAlignment(.center).lineLimit(3)
                    Text("Player menu › Picture in Picture › Retry or Close").font(.caption2).foregroundStyle(.secondary)
                }
                .padding(16)
            } else if let s = ctl.status {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(s).font(.caption).foregroundStyle(.secondary)
                    if !ctl.title.isEmpty { Text(ctl.title).font(.caption).bold().lineLimit(1) }
                }
                .padding(16)
            }
        }
        .frame(width: width, height: width * 9 / 16)
        .background(Color.black)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.white.opacity(highlighted ? 1 : 0.35), lineWidth: highlighted ? 6 : 2)
        )
        .shadow(color: .black.opacity(0.6), radius: highlighted ? 28 : 16, y: 6)
        .scaleEffect(highlighted ? 1.08 : 1)
    }
}
