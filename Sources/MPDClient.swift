import Foundation
import Network

// MARK: - Models

struct MPDStatus {
    var state = "stop"          // play, pause, stop
    var volume = 0
    var elapsed: Double = 0
    var duration: Double = 0
    var songID: Int?
    var queueVersion = 0

    var isPlaying: Bool { state == "play" }

    init() {}
    init(_ pairs: [(String, String)]) {
        for (k, v) in pairs {
            switch k {
            case "state": state = v
            case "volume": volume = Int(v) ?? 0
            case "elapsed": elapsed = Double(v) ?? 0
            case "duration": duration = Double(v) ?? 0
            case "songid": songID = Int(v)
            case "playlist": queueVersion = Int(v) ?? 0
            case "time": // older servers: "elapsed:total"
                let p = v.split(separator: ":")
                if p.count == 2, duration == 0 { duration = Double(p[1]) ?? 0 }
            default: break
            }
        }
    }
}

struct MPDSong: Identifiable, Hashable {
    var file: String
    var title: String?
    var artist: String?
    var album: String?
    var duration: Double = 0
    var queueID: Int?
    var pos: Int?

    var id: String { "\(queueID ?? -1)|\(file)" }
    var displayTitle: String {
        title ?? (file as NSString).lastPathComponent
    }

    mutating func apply(_ key: String, _ value: String) {
        switch key {
        case "Title": title = value
        case "Artist": artist = value
        case "Album": album = value
        case "duration": duration = Double(value) ?? duration
        case "Time": if duration == 0 { duration = Double(value) ?? 0 }
        case "Id": queueID = Int(value)
        case "Pos": pos = Int(value)
        default: break
        }
    }
}

enum LibraryEntry: Identifiable {
    case directory(String)
    case song(MPDSong)
    case playlist(String)

    var id: String {
        switch self {
        case .directory(let d): return "d|\(d)"
        case .song(let s): return "s|\(s.file)"
        case .playlist(let p): return "p|\(p)"
        }
    }
}

enum MPDError: LocalizedError {
    case notConnected, closed, badGreeting, timeout
    case connectionFailed(String)
    case server(String)

    var errorDescription: String? {
        switch self {
        case .notConnected: return "Not connected"
        case .closed: return "Connection closed"
        case .badGreeting: return "That doesn't look like an MPD server"
        case .timeout: return "Server not responding"
        case .connectionFailed(let m): return m
        case .server(let m): return m
        }
    }
}

// MARK: - Client

/// Minimal MPD protocol client. One TCP connection, commands are serialized.
actor MPDClient {
    private var connection: NWConnection?
    private var buffer = Data()
    private var timedOut = false

    // simple async mutex so commands never interleave on the socket
    private var isBusy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private func acquire() async {
        if isBusy {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            isBusy = true
        }
    }
    private func release() {
        if waiters.isEmpty { isBusy = false } else { waiters.removeFirst().resume() }
    }

    // MARK: connection

    func connect(host: String, port: UInt16 = 6600, password: String? = nil) async throws {
        disconnect()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw MPDError.connectionFailed("Bad port") }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30       // seconds idle before probing
        tcp.keepaliveInterval = 10   // seconds between probes
        tcp.keepaliveCount = 3       // failed probes before the link is declared dead
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort,
                                using: NWParameters(tls: nil, tcp: tcp))
        connection = conn

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var resumed = false
            conn.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true; cont.resume()
                case .failed(let e):
                    resumed = true; cont.resume(throwing: MPDError.connectionFailed(e.localizedDescription))
                case .waiting(let e):
                    resumed = true; cont.resume(throwing: MPDError.connectionFailed(e.localizedDescription))
                case .cancelled:
                    resumed = true; cont.resume(throwing: MPDError.closed)
                default: break
                }
            }
            conn.start(queue: .global())
        }

        let greeting = try await readLine()
        guard greeting.hasPrefix("OK MPD") else { throw MPDError.badGreeting }

        if let password, !password.isEmpty {
            _ = try await command("password \(Self.quote(password))")
        }
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        buffer.removeAll()
    }

    // MARK: low level

    private func receive() async throws {
        guard let conn = connection else { throw MPDError.notConnected }
        let data: Data = try await withCheckedThrowingContinuation { cont in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
                if let error { cont.resume(throwing: error) }
                else if let data, !data.isEmpty { cont.resume(returning: data) }
                else { cont.resume(throwing: MPDError.closed) }
            }
        }
        buffer.append(data)
    }

    private func readLine() async throws -> String {
        while true {
            if let idx = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<idx)
                buffer.removeSubrange(buffer.startIndex...idx)
                return String(decoding: line, as: UTF8.self)
            }
            try await receive()
        }
    }

    private func send(_ text: String) async throws {
        guard let conn = connection else { throw MPDError.notConnected }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: Data((text + "\n").utf8), completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    private func timeoutFired() {
        timedOut = true
        disconnect()   // fails the pending read so command() can throw
    }

    /// Sends a command and returns the response as key/value pairs (order preserved).
    /// `timeout` is a watchdog for the whole command; pass nil to wait forever (used for `idle`).
    @discardableResult
    func command(_ cmd: String, timeout: Double? = 15) async throws -> [(String, String)] {
        await acquire()
        defer { release() }
        timedOut = false

        let watchdog: Task<Void, Never>? = timeout.map { secs in
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
                if !Task.isCancelled { await self?.timeoutFired() }
            }
        }
        defer { watchdog?.cancel() }

        do {
            try await send(cmd)
            var pairs: [(String, String)] = []
            while true {
                let line = try await readLine()
                if line == "OK" { return pairs }
                if line.hasPrefix("ACK") { throw MPDError.server(line) }
                if let r = line.range(of: ": ") {
                    pairs.append((String(line[..<r.lowerBound]), String(line[r.upperBound...])))
                }
            }
        } catch {
            if timedOut { throw MPDError.timeout }
            throw error
        }
    }

    /// Blocks until one of the given subsystems changes, then returns the names that changed
    /// (e.g. ["player"], ["mixer", "playlist"]). Use on a dedicated connection: while idling,
    /// no other command can be sent on it.
    func idle(_ subsystems: [String] = []) async throws -> [String] {
        let cmd = (["idle"] + subsystems).joined(separator: " ")
        return try await command(cmd, timeout: nil).filter { $0.0 == "changed" }.map { $0.1 }
    }

    static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    // MARK: high level API

    func status() async throws -> MPDStatus { MPDStatus(try await command("status")) }

    func currentSong() async throws -> MPDSong? {
        let pairs = try await command("currentsong")
        return Self.parseEntries(pairs).compactMap { if case .song(let s) = $0 { return s } else { return nil } }.first
    }

    func queue() async throws -> [MPDSong] {
        Self.parseEntries(try await command("playlistinfo")).compactMap {
            if case .song(let s) = $0 { return s } else { return nil }
        }
    }

    func listDirectory(_ path: String) async throws -> [LibraryEntry] {
        Self.parseEntries(try await command("lsinfo \(Self.quote(path))"))
    }

    func search(_ term: String) async throws -> [MPDSong] {
        Self.parseEntries(try await command("search any \(Self.quote(term))", timeout: 30)).compactMap {
            if case .song(let s) = $0 { return s } else { return nil }
        }
    }

    func play() async throws { try await command("play") }
    func playID(_ id: Int) async throws { try await command("playid \(id)") }
    func pause(_ paused: Bool) async throws { try await command("pause \(paused ? 1 : 0)") }
    func next() async throws { try await command("next") }
    func previous() async throws { try await command("previous") }
    func seek(to seconds: Double) async throws { try await command("seekcur \(seconds)") }
    func setVolume(_ v: Int) async throws { try await command("setvol \(max(0, min(100, v)))") }
    func add(_ uri: String) async throws { try await command("add \(Self.quote(uri))") }
    func clearQueue() async throws { try await command("clear") }
    func deleteID(_ id: Int) async throws { try await command("deleteid \(id)") }

    // MARK: parsing

    static func parseEntries(_ pairs: [(String, String)]) -> [LibraryEntry] {
        var result: [LibraryEntry] = []
        var current: MPDSong?

        func flush() {
            if let s = current { result.append(.song(s)); current = nil }
        }

        for (k, v) in pairs {
            switch k {
            case "directory": flush(); result.append(.directory(v))
            case "playlist":  flush(); result.append(.playlist(v))
            case "file":      flush(); current = MPDSong(file: v)
            default:
                if current != nil { current!.apply(k, v) }
            }
        }
        flush()
        return result
    }
}
