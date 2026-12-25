import Foundation
import SwiftUI
import UIKit

enum QueueSortKey {
    case artist, title

    var label: String { self == .artist ? "artist" : "song title" }
}

/// Holds only the current play position (seconds).
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var elapsed: Double = 0
}

/// Connection design
/// - `client`      : command connection (play, add, status, ...)
/// - `idleClient`  : second connection that only sits in MPD's `idle` command and wakes
///                   the app when something changes (player, mixer, playlist, options)
/// - heartbeat     : a `status` every 15 s on the command connection. This keeps it alive
///                   (MPD closes silent connections after `connection_timeout`, 60 s by
///                   default), detects dead links, and corrects the local elapsed-time clock.
/// - artService   : third connection, used only to download album art
/// - ticker        : advances `elapsed` locally every 0.5 s while playing, because `idle`
///                   announces events, not the passing of time.
@MainActor
final class PlayerModel: ObservableObject {
    @Published var status = MPDStatus()
    @Published var current: MPDSong?
    @Published var queue: [MPDSong] = []
    /// The interpolated play position lives in its own object, so that its twice-a-second updates
    /// redraw only the Playing screen, not every screen (that made the Queue's menus flicker).
    let clock = PlaybackClock()
    var elapsed: Double {
        get { clock.elapsed }
        set { clock.elapsed = newValue }
    }
    @Published var connected = false
    @Published var errorMessage: String?
    @Published var toast: String?               // short confirmation, e.g. "Added to queue"
    @Published var artwork: UIImage? {            // cover for the current song, if the server has one
        didSet { if oldValue !== artwork { pushNowPlaying() } }   // keep the lock screen cover in step
    }
    @Published var outputs: [MPDOutput] = []      // audio outputs configured on the server
    @Published var flashes: [String: Bool] = [:]   // row id -> true (success) / false (failed); briefly highlighted

    let client = MPDClient()
    private let idleClient = MPDClient()
    private let nowPlaying = NowPlayingController()
    private let localStream = LocalStream()
    private var connectedHost = ""

    private var sessionTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var lastMove: (id: Int, at: Date)?    // guards against one drop being handled twice
    private var callMonitor: CallMonitor?
    private let artService = ArtService()
    private var artTask: Task<Void, Never>?
    private var artFile: String?                  // the song the current artwork belongs to
    private var connectionKey = ""                // "host:port", part of every cache key
    private var syncedElapsed: Double = 0
    private var syncedAt = Date()

    private static let watched = ["player", "mixer", "playlist", "options", "output"]

    init() {
        UserDefaults.standard.register(defaults: ["showAlbumArt": true, "cacheAlbumArt": true])
        nowPlaying.configureRemoteCommands(model: self)
        callMonitor = CallMonitor(model: self)
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                self?.tick()
            }
        }
    }

    // MARK: connection lifecycle

    /// Connects both sockets and keeps the session alive; retries every 3 s if it drops.
    func connect(host: String, port: Int, password: String) {
        sessionTask?.cancel()
        resetState()
        connectionKey = "\(host):\(port)"
        connectedHost = host
        let art = artService
        Task { await art.configure(host: host, port: UInt16(clamping: port), password: password) }
        sessionTask = Task {
            while !Task.isCancelled {
                do {
                    let p = UInt16(clamping: port)
                    try await client.connect(host: host, port: p, password: password)
                    try await idleClient.connect(host: host, port: p, password: password)
                    connected = true
                    errorMessage = nil
                    nowPlaying.start()
                    // Full snapshot first. Changes that happen after this are not lost:
                    // MPD remembers them and reports them on the next `idle`.
                    try await refresh(song: true, queue: true)
                    try await refreshOutputs()
                    try await runSession()
                } catch {
                    if Task.isCancelled || error is CancellationError { break }
                    connected = false
                    errorMessage = error.localizedDescription
                    await idleClient.disconnect()
                    await client.disconnect()
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                }
            }
        }
    }

    func disconnect() {
        sessionTask?.cancel()
        sessionTask = nil
        Task {
            await idleClient.disconnect()
            await client.disconnect()
            await artService.disconnect()
        }
        resetState()
        nowPlaying.stop()
        syncLocalStream()
    }

    /// Clears everything that belongs to the previous server.
    private func resetState() {
        artTask?.cancel()
        artFile = nil
        artwork = nil
        errorMessage = nil
        connected = false
        status = MPDStatus()
        current = nil
        queue = []
        outputs = []
        elapsed = 0
        pushNowPlaying()
    }

    /// Runs the idle listener and the heartbeat side by side until one of them fails.
    private func runSession() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.idleLoop() }
            group.addTask { try await self.heartbeatLoop() }
            do {
                try await group.next()
            } catch {
                group.cancelAll()
                // The other child may be blocked in a socket read that task cancellation
                // can't interrupt. Closing the sockets unblocks it. Skip this when the whole
                // session was cancelled on purpose: whoever cancelled it manages the sockets.
                if !Task.isCancelled {
                    await self.idleClient.disconnect()
                    await self.client.disconnect()
                }
                while true {
                    do { if try await group.next() == nil { break } } catch { continue }
                }
                throw error
            }
        }
    }

    private func idleLoop() async throws {
        while !Task.isCancelled {
            let changed = try await idleClient.idle(Self.watched)
            let playlist = changed.contains("playlist")
            try await refresh(song: changed.contains("player") || playlist, queue: playlist)
            if changed.contains("output") { try await refreshOutputs() }
        }
    }

    private func heartbeatLoop() async throws {
        while !Task.isCancelled {
            try await Task.sleep(nanoseconds: 15_000_000_000)
            try await refresh(song: false, queue: false)
        }
    }

    // MARK: state

    private func refresh(song: Bool, queue wantQueue: Bool) async throws {
        let newStatus = try await client.status()
        var newSong = current
        if song { newSong = try await client.currentSong() }
        var newQueue = queue
        if wantQueue { newQueue = try await client.queue() }
        try Task.checkCancellation()   // a replaced session must not overwrite the new server's state
        status = newStatus
        current = newSong
        queue = newQueue
        updateArtwork()
        elapsed = status.elapsed
        syncedElapsed = status.elapsed
        syncedAt = Date()
        pushNowPlaying()
        syncLocalStream()
    }

    private func pushNowPlaying() {
        nowPlaying.update(status: status, song: current, queueCount: queue.count, cover: artwork)
    }

    private func tick() {
        guard connected, status.isPlaying else { return }
        var t = syncedElapsed + Date().timeIntervalSince(syncedAt)
        if status.duration > 0 { t = min(t, status.duration) }
        elapsed = t
    }

    // MARK: actions
    // Actions just send the command. The resulting `idle` event refreshes the UI.

    /// Runs a command. On success: toast message and a green row flash.
    /// On failure: a red row flash.
    func perform(toast message: String? = nil, flash id: String? = nil,
                 _ op: @escaping (MPDClient) async throws -> Void) {
        Task {
            do {
                try await op(client)
                if let message { showToast(message) }
                if let id { flash(id, success: true) }
            } catch {
                errorMessage = error.localizedDescription
                if let id { flash(id, success: false) }
            }
        }
    }

    /// Moves a queue entry. `insertionIndex` is where the row was dropped, counted in the list
    /// as it looked before the move (SwiftUI's convention for drops and onMove).
    func moveQueueItem(id: Int, toInsertionIndex insertionIndex: Int, toast message: String? = nil) {
        guard let from = queue.firstIndex(where: { $0.queueID == id }) else { return }
        let dest = from < insertionIndex ? insertionIndex - 1 : insertionIndex
        guard dest != from, dest >= 0, dest < queue.count else { return }

        // A single drop can reach both the list's move handler and the drop handler; only act once.
        if let last = lastMove, last.id == id, Date().timeIntervalSince(last.at) < 0.5 { return }
        lastMove = (id, Date())

        let rowID = "q|\(queue[from].id)"
        // Move on screen right away; the server's playlist update confirms it a moment later.
        withAnimation(.easeInOut(duration: 0.2)) {
            let song = queue.remove(at: from)
            queue.insert(song, at: dest)
        }
        Task {
            do {
                try await client.moveID(id, to: dest)
                flash(rowID, success: true)
                if let message { showToast(message) }
            } catch {
                errorMessage = error.localizedDescription
                try? await refresh(song: true, queue: true)   // put the list back to what the server has
            }
        }
    }

    // MARK: album art

    private var artworkEnabled: Bool { UserDefaults.standard.bool(forKey: "showAlbumArt") }
    private var cachingEnabled: Bool { UserDefaults.standard.bool(forKey: "cacheAlbumArt") }

    private func artKey(_ kind: String, _ path: String) -> String { "\(connectionKey)|\(kind)|\(path)" }

    /// Called whenever the status refreshes. Does nothing unless the song changed.
    private func updateArtwork() {
        guard artworkEnabled else {
            artTask?.cancel()
            artFile = nil
            if artwork != nil { artwork = nil }
            return
        }
        let file = current?.file
        guard file != artFile else { return }
        artFile = file
        artTask?.cancel()
        guard let file else { artwork = nil; return }

        // Folder art is shared by every song in that folder; embedded art belongs to one file.
        let folder = (file as NSString).deletingLastPathComponent
        let dirKey: String? = folder.isEmpty ? nil : artKey("dir", folder)
        let fileKey = artKey("file", file)
        let caching = cachingEnabled

        if caching {
            let cache = ArtCache.shared
            if let hit = dirKey.flatMap({ cache.memoryImage($0) }) ?? cache.memoryImage(fileKey) {
                artwork = hit
                return
            }
        }
        artwork = nil
        artTask = Task { [weak self] in
            await self?.loadArtwork(file: file, dirKey: dirKey, fileKey: fileKey, caching: caching)
        }
    }

    private func loadArtwork(file: String, dirKey: String?, fileKey: String, caching: Bool) async {
        let cache = ArtCache.shared
        if caching {
            if let key = dirKey, let image = await cache.diskImage(key) { showArtwork(image, for: file); return }
            if let image = await cache.diskImage(fileKey) { showArtwork(image, for: file); return }
        }
        guard let found = await artService.fetch(uri: file), !Task.isCancelled else { return }
        let raw = found.data
        let decoded = await Task.detached(priority: .userInitiated) { ArtCache.decode(raw) }.value
        guard let decoded, !Task.isCancelled else { return }
        if caching {
            let key = (found.source == .folder ? dirKey : nil) ?? fileKey
            cache.store(decoded.image, data: decoded.data, key: key)
        }
        showArtwork(decoded.image, for: file)
    }

    private func showArtwork(_ image: UIImage, for file: String) {
        if artFile == file { artwork = image }
    }

    /// Called when "Show album art" is switched on or off in Settings.
    func reloadArtwork() {
        artTask?.cancel()
        artFile = nil
        if artworkEnabled {
            updateArtwork()
        } else {
            artwork = nil
            let art = artService
            Task { await art.disconnect() }
        }
    }

    // MARK: audio outputs

    private func refreshOutputs() async throws {
        let list = try await client.outputs()
        try Task.checkCancellation()
        outputs = list
        syncLocalStream()
    }

    // MARK: listen on this device

    /// True when the server has an "httpd" (HTTP stream) output.
    var hasStreamOutput: Bool { outputs.contains { $0.plugin == "httpd" } }

    /// The address of the stream: the one typed in Settings, or the server's host on MPD's usual
    /// stream port (8000).
    var streamURL: URL? {
        let typed = (UserDefaults.standard.string(forKey: "streamURL") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let text = typed.isEmpty ? "http://\(connectedHost):8000/" : typed
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()) else { return nil }
        return url
    }

    /// Plays the stream here while MPD plays and its HTTP output is on; stops otherwise.
    func syncLocalStream() {
        let wanted = UserDefaults.standard.bool(forKey: "listenLocally")
            && connected && status.isPlaying
            && outputs.contains { $0.plugin == "httpd" && $0.enabled }
        localStream.sync(url: wanted ? streamURL : nil)
    }

    func reloadOutputs() {
        guard connected else { return }
        Task { try? await refreshOutputs() }
    }

    func setOutput(_ id: Int, enabled: Bool) {
        guard let i = outputs.firstIndex(where: { $0.id == id }) else { return }
        let name = outputs[i].name
        outputs[i].enabled = enabled                      // update the switch right away
        Task {
            do {
                try await client.setOutput(id, enabled: enabled)
                showToast(enabled ? "“\(name)” on" : "“\(name)” off")
            } catch {
                errorMessage = error.localizedDescription
                try? await refreshOutputs()               // snap back to what the server has
            }
        }
    }

    /// Enables one output and disables all the others.
    func useOnlyOutput(_ id: Int) {
        guard let target = outputs.first(where: { $0.id == id }) else { return }
        let all = outputs
        for i in outputs.indices { outputs[i].enabled = (outputs[i].id == id) }
        Task {
            do {
                try await client.activateOnly(id, among: all)
                showToast("Playing only on “\(target.name)”")
            } catch {
                errorMessage = error.localizedDescription
                try? await refreshOutputs()
            }
        }
    }

    // MARK: queue editing

    /// Moves a song that is already in the queue to right after the current song.
    func playNextInQueue(_ song: MPDSong) {
        guard let id = song.queueID, let from = queue.firstIndex(where: { $0.queueID == id }) else { return }
        if id == status.songID { showToast("That song is playing now"); return }
        let current = queue.firstIndex { $0.queueID == status.songID }
        let insertion = (current ?? -1) + 1               // just after the current song, or the top
        if from == insertion { showToast("Already plays next"); return }
        moveQueueItem(id: id, toInsertionIndex: insertion, toast: "“\(song.displayTitle)” plays next")
    }

    func removeFromQueue(_ song: MPDSong) {
        guard let id = song.queueID else { return }
        perform(toast: "Removed “\(song.displayTitle)”") { try await $0.deleteID(id) }
    }

    /// Re-sorts the whole queue. The song that is playing keeps playing.
    func sortQueue(by key: QueueSortKey) {
        let original = queue
        guard original.count > 1 else { return }

        let sorted = original.enumerated().sorted { l, r in
            let c = Self.sortOrder(l.element, r.element, by: key)
            return c == .orderedSame ? l.offset < r.offset : c == .orderedAscending
        }.map(\.element)

        let ids = sorted.compactMap(\.queueID)
        if ids == original.compactMap(\.queueID) { showToast("Already sorted by \(key.label)"); return }

        withAnimation(.easeInOut(duration: 0.25)) { queue = sorted }   // show it right away
        Task {
            do {
                try await client.reorderQueue(to: ids)
                showToast("Sorted by \(key.label)")
            } catch {
                errorMessage = error.localizedDescription
                try? await refresh(song: true, queue: true)       // show what the server really has
            }
        }
    }

    private static func compare(_ a: String?, _ b: String?) -> ComparisonResult {
        switch (a, b) {
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedDescending               // songs with no tag go last
        case (_, nil): return .orderedAscending
        case let (x?, y?): return x.localizedCaseInsensitiveCompare(y)
        }
    }

    private static func compare(_ a: Int, _ b: Int) -> ComparisonResult {
        a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
    }

    private static func sortOrder(_ a: MPDSong, _ b: MPDSong, by key: QueueSortKey) -> ComparisonResult {
        let steps: [() -> ComparisonResult]
        switch key {
        case .artist:   // artist, then song title within each artist. Nothing further.
            steps = [{ compare(a.artist, b.artist) }, { compare(a.displayTitle, b.displayTitle) }]
        case .title:
            steps = [{ compare(a.displayTitle, b.displayTitle) }, { compare(a.artist, b.artist) },
                     { compare(a.album, b.album) }]
        }
        for step in steps {
            let result = step()
            if result != .orderedSame { return result }
        }
        return .orderedSame
    }

    /// Briefly highlights a list row.
    func flash(_ id: String, success: Bool) {
        withAnimation(.easeOut(duration: 0.15)) { flashes[id] = success }
        Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            withAnimation(.easeOut(duration: 0.4)) { flashes[id] = nil }
        }
    }

    /// Long-press actions: add to end, play next, or clear the queue and play.
    func enqueue(_ source: QueueSource, as mode: QueueMode, name: String) {
        let message: String
        switch mode {
        case .append:   message = "Added “\(name)”"
        case .playNext: message = "“\(name)” plays next"
        case .replace:  message = "Playing “\(name)”"
        }
        perform(toast: message, flash: source.rowID) { c in
            let files = try await c.resolve(source)
            guard !files.isEmpty else { throw MPDError.server("Nothing to add") }
            try await c.enqueue(files: files, mode: mode)
        }
    }

    func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if !Task.isCancelled { toast = nil }
        }
    }

    /// Jumps within the current song, e.g. -10 or +10 seconds. Never skips past the end.
    func skip(by seconds: Double) {
        let limit = status.duration > 0 ? status.duration - 0.5 : Double.greatestFiniteMagnitude
        let target = max(0, min(elapsed + seconds, limit))
        perform { try await $0.seek(to: target) }
    }

    func togglePlayPause() {
        let state = status.state
        perform { c in
            if state == "stop" { try await c.play() }
            else { try await c.pause(state == "play") }
        }
    }

    func resume() {
        let state = status.state
        perform { c in
            if state == "stop" { try await c.play() } else { try await c.pause(false) }
        }
    }

    func pausePlayback() {
        perform { try await $0.pause(true) }
    }
}
