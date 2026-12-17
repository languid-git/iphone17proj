import Foundation
import Network

// MARK: - Models

struct MPDStatus {
    var state = "stop"          // play, pause, stop
    var volume: Int?           // nil when the server has no volume control (mixer_type "none")
    var random = false
    var repeatOn = false
    var single = "0"          // "0", "1" or "oneshot"
    var bitrate: Int?          // kbps as reported by the server (nil / 0 = unknown)
    var audio: String?         // "samplerate:bits:channels", e.g. "96000:24:2"
    var elapsed: Double = 0
    var duration: Double = 0
    var songID: Int?
    var songPos: Int?          // position of the current song in the queue (0-based)
    var queueVersion = 0

    var isPlaying: Bool { state == "play" }

    init() {}
    init(_ pairs: [(String, String)]) {
        for (k, v) in pairs {
            switch k {
            case "state": state = v
            case "volume":
                // Newer MPD omits the line when there is no mixer; older ones send -1.
                let n = Int(v) ?? -1
                volume = n >= 0 ? n : nil
            case "random": random = (v == "1")
            case "repeat": repeatOn = (v == "1")
            case "single": single = v
            case "bitrate": bitrate = Int(v)
            case "audio": audio = v
            case "elapsed": elapsed = Double(v) ?? 0
            case "duration": duration = Double(v) ?? 0
            case "songid": songID = Int(v)
            case "song": songPos = Int(v)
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
    var albumArtist: String?
    var artistList: [String] = []   // every Artist tag (songs can have several)
    var duration: Double = 0
    var queueID: Int?
    var pos: Int?
    var track: Int = 0
    var disc: Int = 0

    var id: String { "\(queueID ?? -1)|\(file)" }
    var displayTitle: String {
        title ?? (file as NSString).lastPathComponent
    }

    mutating func apply(_ key: String, _ value: String) {
        switch key {
        case "Title": title = value
        case "Artist":
            if artist == nil { artist = value }        // the first listed artist is the main one
            artistList.append(value)
        case "AlbumArtist": if albumArtist == nil { albumArtist = value }
        case "Album": album = value
        case "duration": duration = Double(value) ?? duration
        case "Time": if duration == 0 { duration = Double(value) ?? 0 }
        case "Id": queueID = Int(value)
        case "Pos": pos = Int(value)
        case "Track": track = Int(value.split(separator: "/").first ?? "") ?? 0
        case "Disc": disc = Int(value.split(separator: "/").first ?? "") ?? 0
        default: break
        }
    }
}

enum PlaylistSaveMode {
    case new         // create a playlist that doesn't exist yet
    case append      // add the queue to the end of an existing playlist
    case replace     // overwrite an existing playlist with the queue
}

/// Loop setting shown on the Playing tab. MPD stores it as two flags: "repeat" and "single".
enum LoopMode {
    case off      // repeat 0, single 0
    case one      // repeat 1, single 1  (the current song plays again and again)
    case all      // repeat 1, single 0  (the whole queue starts over when it ends)

    /// Tapping the button steps through: off -> one song -> all -> off
    var next: LoopMode {
        switch self {
        case .off: return .one
        case .one: return .all
        case .all: return .off
        }
    }

    var message: String {
        switch self {
        case .off: return "Loop off"
        case .one: return "Looping this song"
        case .all: return "Looping all songs"
        }
    }

    var spokenName: String {
        switch self {
        case .off: return "Off"
        case .one: return "One song"
        case .all: return "All songs"
        }
    }
}

struct MPDOutput: Identifiable, Hashable {
    let id: Int
    var name: String
    var plugin: String
    var enabled: Bool
}

enum QueueMode {
    case append      // add to the end of the queue
    case playNext    // insert right after the current song
    case replace     // clear the queue, add, and start playing
}

enum QueueSource {
    case files([String])          // known songs
    case folder(String)           // everything under a folder
    case filters([TagFilter])     // an artist, album or genre
    case playlist(String)         // a stored playlist, in its own order
}

extension QueueSource {
    /// Identifies the list row this source came from, so the UI can flash it.
    var rowID: String {
        switch self {
        case .files(let f): return "file|\(f.count)|\(f.first ?? "")"
        case .folder(let p): return "dir|\(p)"
        case .filters(let f): return "flt|" + f.map { "\($0.tag)=\($0.value)" }.joined(separator: "&")
        case .playlist(let name): return "pl|\(name)"
        }
    }
}

/// One "tag == value" condition used to browse the library (e.g. Artist == "Bowie").
struct TagFilter: Hashable {
    let tag: String
    let value: String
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

extension MPDStatus {
    var loopMode: LoopMode {
        guard repeatOn else { return .off }
        return single == "1" ? .one : .all
    }

    /// Playback format as text, e.g. "96 kHz / 24-bit", "44.1 kHz / 32-bit float", "DSD64".
    /// This is the format MPD is sending to the output (after any conversion MPD does).
    var audioFormat: String? {
        guard let audio, !audio.isEmpty else { return nil }
        let p = audio.split(separator: ":").map(String.init)

        // Newer MPD reports DSD as "dsd64:2"
        if let first = p.first, first.lowercased().hasPrefix("dsd") { return first.uppercased() }

        guard p.count >= 2, let rate = Int(p[0]), rate > 0 else { return nil }

        // Older MPD reports DSD as "2822400:dsd:2"
        if p[1].lowercased() == "dsd" { return "DSD\(rate / 44100)" }

        let kHz = String(format: "%g", Double(rate) / 1000)       // 44.1, 48, 96, 192
        switch p[1] {
        case "f": return "\(kHz) kHz / 32-bit float"
        case "": return "\(kHz) kHz"
        default: return "\(kHz) kHz / \(p[1])-bit"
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
        // A well-behaved server never sends this much without a line break; refuse to grow forever.
        if buffer.count > Self.maxBuffered { disconnect(); throw MPDError.closed }
    }

    private static let maxBuffered = 16 * 1024 * 1024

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

    // MARK: binary responses (album art)

    /// Like `command`, but also returns the raw bytes of a binary reply.
    /// MPD answers "binary: N", then N raw bytes, then a newline, then "OK".
    func commandWithBinary(_ cmd: String, timeout: Double? = 20) async throws
        -> (pairs: [(String, String)], binary: Data?) {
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
            var binary: Data?
            while true {
                let line = try await readLine()
                if line == "OK" { return (pairs, binary) }
                if line.hasPrefix("ACK") { throw MPDError.server(line) }
                guard let r = line.range(of: ": ") else { continue }
                let key = String(line[..<r.lowerBound])
                let value = String(line[r.upperBound...])
                if key == "binary", let count = Int(value) {
                    binary = try await readBytes(count)
                    _ = try await readLine()              // the newline after the raw bytes
                } else {
                    pairs.append((key, value))
                }
            }
        } catch {
            if timedOut { throw MPDError.timeout }
            throw error
        }
    }

    private func readBytes(_ count: Int) async throws -> Data {
        guard count >= 0, count <= Self.maxBuffered else { disconnect(); throw MPDError.closed }
        while buffer.count < count { try await receive() }
        let start = buffer.startIndex
        let chunk = buffer.subdata(in: start..<(start + count))
        buffer.removeSubrange(start..<(start + count))
        return chunk
    }

    /// Downloads a whole image piece by piece with "albumart" or "readpicture".
    private func fetchImage(_ verb: String, uri: String) async throws -> Data? {
        var data = Data()
        var total: Int?
        while true {
            let reply = try await commandWithBinary("\(verb) \(Self.quote(uri)) \(data.count)")
            if total == nil, let size = reply.pairs.first(where: { $0.0 == "size" })?.1 { total = Int(size) }
            // "readpicture" answers with a bare OK when the file has no picture
            guard let chunk = reply.binary, !chunk.isEmpty else { return data.isEmpty ? nil : data }
            data.append(chunk)
            if let total, data.count >= total { return data }
            if data.count > 25_000_000 { return nil }      // sanity limit
        }
    }

    /// Cover file in the song's folder. MPD only looks for cover.png / cover.jpg / cover.tiff / cover.bmp.
    func albumArt(_ uri: String) async throws -> Data? {
        do { return try await fetchImage("albumart", uri: uri) }
        catch MPDError.server { return nil }                // no cover file for this song
    }

    /// Picture embedded in the audio file's tags (MPD 0.22+).
    func embeddedArt(_ uri: String) async throws -> Data? {
        do { return try await fetchImage("readpicture", uri: uri) }
        catch MPDError.server { return nil }
    }

    /// Lets MPD send bigger pieces per reply (default 8 KB). Ignored if the server doesn't support it.
    func setBinaryLimit(_ bytes: Int) async {
        _ = try? await command("binarylimit \(bytes)")
    }

    /// Blocks until one of the given subsystems changes, then returns the names that changed
    /// (e.g. ["player"], ["mixer", "playlist"]). Use on a dedicated connection: while idling,
    /// no other command can be sent on it.
    func idle(_ subsystems: [String] = []) async throws -> [String] {
        let cmd = (["idle"] + subsystems).joined(separator: " ")
        return try await command(cmd, timeout: nil).filter { $0.0 == "changed" }.map { $0.1 }
    }

    /// Quotes a value for the MPD protocol. Line breaks are removed first: MPD reads one command per
    /// line, so a newline inside a value (from a tag or typed text) could otherwise start a second command.
    static func quote(_ s: String) -> String {
        let flat = s.unicodeScalars.filter { $0 != "\n" && $0 != "\r" && $0 != "\0" }
        let clean = String(String.UnicodeScalarView(flat))
        return "\"" + clean.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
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
    func seek(to seconds: Double) async throws { try await command("seekcur \(String(format: "%.3f", max(0, seconds)))") }
    func setVolume(_ v: Int) async throws { try await command("setvol \(max(0, min(100, v)))") }
    func setRandom(_ on: Bool) async throws { try await command("random \(on ? 1 : 0)") }
    func stop() async throws { try await command("stop") }

    /// Applies a loop mode by setting MPD's "repeat" and "single" together.
    func setLoop(_ mode: LoopMode) async throws {
        switch mode {
        case .off: try await runList(["repeat 0", "single 0"])
        case .all: try await runList(["repeat 1", "single 0"])
        case .one: try await runList(["repeat 1", "single 1"])
        }
    }

    // MARK: stored playlists

    func listPlaylists() async throws -> [String] {
        let pairs = try await command("listplaylists")
        return pairs.filter { $0.0 == "playlist" }.map { $0.1 }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Songs of a stored playlist, in playlist order.
    func playlistSongs(_ name: String) async throws -> [MPDSong] {
        let pairs = try await command("listplaylistinfo \(Self.quote(name))", timeout: 30)
        return Self.parseEntries(pairs).compactMap { entry -> MPDSong? in
            if case .song(let s) = entry { return s } else { return nil }
        }
    }

    /// Saves the current queue as a stored playlist.
    func saveQueue(as name: String, mode: PlaylistSaveMode) async throws {
        let q = Self.quote(name)
        switch mode {
        case .new:
            try await command("save \(q)")                      // fails if the name is taken
        case .append:
            let files = try await queue().map(\.file)
            try await runList(files.map { "playlistadd \(q) \(Self.quote($0))" })
        case .replace:
            try await command("command_list_begin\nrm \(q)\nsave \(q)\ncommand_list_end")
        }
    }

    // MARK: audio outputs

    /// The server's `stats` reply, in the order MPD sends it.
    func stats() async throws -> [(String, String)] {
        try await command("stats")
    }

    func outputs() async throws -> [MPDOutput] {
        let pairs = try await command("outputs")
        var result: [MPDOutput] = []
        var current: MPDOutput?
        for (k, v) in pairs {
            switch k {
            case "outputid":
                if let c = current { result.append(c) }
                current = MPDOutput(id: Int(v) ?? -1, name: "", plugin: "", enabled: false)
            case "outputname": current?.name = v
            case "plugin": current?.plugin = v
            case "outputenabled": current?.enabled = (v == "1")
            default: break
            }
        }
        if let c = current { result.append(c) }
        return result
    }

    func setOutput(_ id: Int, enabled: Bool) async throws {
        try await command("\(enabled ? "enableoutput" : "disableoutput") \(id)")
    }

    /// Turns one output on and every other one off (enable first so the sound never drops out).
    func activateOnly(_ id: Int, among outputs: [MPDOutput]) async throws {
        var lines = ["enableoutput \(id)"]
        lines += outputs.filter { $0.id != id }.map { "disableoutput \($0.id)" }
        try await runList(lines)
    }
    func add(_ uri: String) async throws { try await command("add \(Self.quote(uri))") }
    func clearQueue() async throws { try await command("clear") }
    func deleteID(_ id: Int) async throws { try await command("deleteid \(id)") }
    /// Moves the queue entry with this song id so it ends up at queue position `pos` (0-based).
    func moveID(_ id: Int, to pos: Int) async throws { try await command("moveid \(id) \(pos)") }

    // MARK: browsing by tag

    private static func escapeExpr(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Builds an MPD filter expression, e.g. ((AlbumArtist == "X") AND (Album == "Y")).
    /// Needs MPD 0.21 or newer.
    static func expression(_ filters: [TagFilter]) -> String? {
        guard !filters.isEmpty else { return nil }
        let parts = filters.map { "(\($0.tag) == \"\(escapeExpr($0.value))\")" }
        return parts.count == 1 ? parts[0] : "(" + parts.joined(separator: " AND ") + ")"
    }

    /// Distinct values of a tag (artist, album, genre, ...), optionally narrowed by filters.
    func listValues(_ tag: String, filters: [TagFilter] = []) async throws -> [String] {
        var cmd = "list \(tag)"
        if let e = Self.expression(filters) { cmd += " " + Self.quote(e) }
        let values = try await command(cmd, timeout: 30).map { $0.1 }.filter { !$0.isEmpty }
        return Array(Set(values)).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Prefers the AlbumArtist tag (cleaner list); falls back to Artist if nothing is tagged.
    func listArtists() async throws -> (tag: String, names: [String]) {
        let albumArtists = try await listValues("albumartist")
        if !albumArtists.isEmpty { return ("AlbumArtist", albumArtists) }
        return ("Artist", try await listValues("artist"))
    }

    /// Songs matching all filters, ordered by disc and track number.
    func songs(matching filters: [TagFilter]) async throws -> [MPDSong] {
        guard let e = Self.expression(filters) else { return [] }
        let pairs = try await command("find \(Self.quote(e))", timeout: 30)
        let songs = Self.parseEntries(pairs).compactMap { entry -> MPDSong? in
            if case .song(let s) = entry { return s } else { return nil }
        }
        // Inside one album: disc/track order. Across albums (artist, genre): album name first.
        let singleAlbum = filters.contains { $0.tag == "Album" }
        return songs.sorted {
            if singleAlbum {
                return ($0.disc, $0.track, $0.displayTitle) < ($1.disc, $1.track, $1.displayTitle)
            }
            return ($0.album ?? "", $0.disc, $0.track, $0.displayTitle)
                 < ($1.album ?? "", $1.disc, $1.track, $1.displayTitle)
        }
    }

    // MARK: queue operations (add / play next / replace)

    /// Turns "something the user long-pressed" into an ordered list of song files.
    func resolve(_ source: QueueSource) async throws -> [String] {
        switch source {
        case .files(let files):
            return files
        case .folder(let path):
            let pairs = try await command("listall \(Self.quote(path))", timeout: 60)
            return pairs.filter { $0.0 == "file" }.map { $0.1 }
        case .filters(let filters):
            return try await songs(matching: filters).map(\.file)
        case .playlist(let name):
            return try await playlistSongs(name).map(\.file)
        }
    }

    /// Sends commands in batches (one network round trip per batch instead of per song).
    private func runList(_ lines: [String]) async throws {
        let size = 250
        var start = 0
        while start < lines.count {
            let part = lines[start..<min(start + size, lines.count)]
            try await command("command_list_begin\n" + part.joined(separator: "\n") + "\ncommand_list_end",
                              timeout: 60)
            start += size
        }
    }

    func enqueue(files: [String], mode: QueueMode) async throws {
        guard !files.isEmpty else { return }
        let appendLines = files.map { "add \(Self.quote($0))" }

        switch mode {
        case .append:
            try await runList(appendLines)

        case .playNext:
            // Insert right after the current song using explicit positions, which works on
            // every MPD version (relative "+0" positions need 0.23+).
            guard let pos = try await status().songPos else {
                try await runList(appendLines)          // nothing playing: same as append
                return
            }
            let lines = files.enumerated().map { i, f in "addid \(Self.quote(f)) \(pos + 1 + i)" }
            try await runList(lines)

        case .replace:
            try await command("clear")
            try await runList(appendLines)
            try await command("play")
        }
    }

    // MARK: sorting

    /// Rearranges the queue to match `ids` (song ids in the wanted order) with the fewest
    /// `moveid` commands. The playing song keeps playing. Songs that aren't listed keep
    /// their relative order at the end.
    func reorderQueue(to ids: [Int]) async throws {
        let serverOrder = try await queue().compactMap(\.queueID)
        let present = Set(serverOrder)
        let wanted = Set(ids)
        let target = ids.filter { present.contains($0) } + serverOrder.filter { !wanted.contains($0) }

        var current = serverOrder
        var lines: [String] = []
        for (i, id) in target.enumerated() where i < current.count && current[i] != id {
            guard let j = current.firstIndex(of: id) else { continue }
            current.remove(at: j)
            current.insert(id, at: i)
            lines.append("moveid \(id) \(i)")
        }
        try await runList(lines)
    }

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
