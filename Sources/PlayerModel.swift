import Foundation
import SwiftUI
import UIKit

@MainActor
enum Haptics {
    static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    static func error() { UINotificationFeedbackGenerator().notificationOccurred(.error) }
}

/// Connection design
/// - `client`      : command connection (play, add, status, ...)
/// - `idleClient`  : second connection that only sits in MPD's `idle` command and wakes
///                   the app when something changes (player, mixer, playlist, options)
/// - heartbeat     : a `status` every 15 s on the command connection. This keeps it alive
///                   (MPD closes silent connections after `connection_timeout`, 60 s by
///                   default), detects dead links, and corrects the local elapsed-time clock.
/// - ticker        : advances `elapsed` locally every 0.5 s while playing, because `idle`
///                   announces events, not the passing of time.
@MainActor
final class PlayerModel: ObservableObject {
    @Published var status = MPDStatus()
    @Published var current: MPDSong?
    @Published var queue: [MPDSong] = []
    @Published var elapsed: Double = 0          // interpolated; use this for UI
    @Published var connected = false
    @Published var errorMessage: String?
    @Published var toast: String?               // short confirmation, e.g. "Added to queue"
    @Published var outputs: [MPDOutput] = []      // audio outputs configured on the server
    @Published var flashes: [String: Bool] = [:]   // row id -> true (success) / false (failed); briefly highlighted

    let client = MPDClient()
    private let idleClient = MPDClient()
    private let nowPlaying = NowPlayingController()

    private var sessionTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var callMonitor: CallMonitor?
    private var syncedElapsed: Double = 0
    private var syncedAt = Date()

    private static let watched = ["player", "mixer", "playlist", "options", "output"]

    init() {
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
        }
        resetState()
        nowPlaying.stop()
    }

    /// Clears everything that belongs to the previous server.
    private func resetState() {
        errorMessage = nil
        connected = false
        status = MPDStatus()
        current = nil
        queue = []
        outputs = []
        elapsed = 0
        nowPlaying.update(status: status, song: nil)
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
        elapsed = status.elapsed
        syncedElapsed = status.elapsed
        syncedAt = Date()
        nowPlaying.update(status: status, song: current)
    }

    private func tick() {
        guard connected, status.isPlaying else { return }
        var t = syncedElapsed + Date().timeIntervalSince(syncedAt)
        if status.duration > 0 { t = min(t, status.duration) }
        elapsed = t
    }

    // MARK: actions
    // Actions just send the command. The resulting `idle` event refreshes the UI.

    /// Runs a command. On success: toast message, row flash (green) and a success haptic.
    /// On failure: red row flash and an error haptic.
    func perform(toast message: String? = nil, flash id: String? = nil,
                 _ op: @escaping (MPDClient) async throws -> Void) {
        Task {
            do {
                try await op(client)
                if let message { showToast(message) }
                if let id { flash(id, success: true) }
                if message != nil || id != nil { Haptics.success() }
            } catch {
                errorMessage = error.localizedDescription
                if let id { flash(id, success: false) }
                if message != nil || id != nil { Haptics.error() }
            }
        }
    }

    /// Moves a queue entry. `insertionIndex` is where the row was dropped, counted in the list
    /// as it looked before the move (SwiftUI's convention for drops and onMove).
    func moveQueueItem(id: Int, toInsertionIndex insertionIndex: Int) {
        guard let from = queue.firstIndex(where: { $0.queueID == id }) else { return }
        let dest = from < insertionIndex ? insertionIndex - 1 : insertionIndex
        guard dest != from, dest >= 0, dest < queue.count else { return }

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
                Haptics.success()
            } catch {
                errorMessage = error.localizedDescription
                Haptics.error()
                try? await refresh(song: true, queue: true)   // put the list back to what the server has
            }
        }
    }

    // MARK: audio outputs

    private func refreshOutputs() async throws {
        let list = try await client.outputs()
        try Task.checkCancellation()
        outputs = list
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
                Haptics.error()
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
                Haptics.error()
                try? await refreshOutputs()
            }
        }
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
        Haptics.tap()   // immediate feedback that the tap registered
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
        Haptics.tap()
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
