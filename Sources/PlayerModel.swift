import Foundation
import SwiftUI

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

    let client = MPDClient()
    private let idleClient = MPDClient()
    private let nowPlaying = NowPlayingController()

    private var sessionTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    private var syncedElapsed: Double = 0
    private var syncedAt = Date()

    private static let watched = ["player", "mixer", "playlist", "options"]

    init() {
        nowPlaying.configureRemoteCommands(model: self)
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

    func perform(_ op: @escaping (MPDClient) async throws -> Void) {
        Task {
            do { try await op(client) }
            catch { errorMessage = error.localizedDescription }
        }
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
