import SwiftUI
import UniformTypeIdentifiers

// MARK: - Root

enum AppTab: Hashable { case playing, queue, library, search, settings }

struct ContentView: View {
    @State private var tab: AppTab = .playing

    var body: some View {
        TabView(selection: $tab) {
            NowPlayingView()
                .tabItem { Label("Playing", systemImage: "play.circle") }
                .tag(AppTab.playing)
            QueueView()
                .tabItem { Label("Queue", systemImage: "list.number") }
                .tag(AppTab.queue)
            LibraryView()
                .tabItem { Label("Library", systemImage: "music.note.list") }
                .tag(AppTab.library)
            SearchView()
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
                .tag(AppTab.search)
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gear") }
                .tag(AppTab.settings)
        }
        .overlay(alignment: .bottom) { ToastOverlay() }
    }
}

/// Short confirmation message above the tab bar. Kept in its own view so the
/// tab container isn't re-rendered every time player state changes.
struct ToastOverlay: View {
    @EnvironmentObject var model: PlayerModel

    var body: some View {
        ZStack {
            if let text = model.toast {
                Text(text)
                    .font(.subheadline)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.thinMaterial, in: Capsule())
                    .padding(.bottom, 70)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.2), value: model.toast)
    }
}

// MARK: - Now Playing

struct NowPlayingView: View {
    @EnvironmentObject var model: PlayerModel
    @State private var volume: Double = 0
    @State private var editingVolume = false
    @State private var scrub: Double = 0
    @State private var scrubbing = false

    @AppStorage("volumeControlMode") private var volumeMode = "auto"

    @AppStorage("showAudioInfo") private var showAudioInfo = true

    private var stopped: Bool { model.status.state == "stop" }

    /// e.g. "FLAC · 96 kHz / 24-bit · 2304 kbps". Built as a String so numbers never get locale grouping.
    private var audioInfo: String? {
        guard let file = model.current?.file else { return nil }
        var parts: [String] = []
        let ext = (file as NSString).pathExtension.uppercased()
        if !ext.isEmpty, ext.count <= 5 { parts.append(ext) }
        if let format = model.status.audioFormat { parts.append(format) }
        if let kbps = model.status.bitrate, kbps > 0 { parts.append("\(kbps) kbps") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func transportButton(_ symbol: String, label: String, enabled: Bool = true,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 38, height: 44)
        }
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    /// Automatic: show the slider only if the server reports a volume (i.e. MPD has a mixer).
    /// If the output's volume is handled by external hardware, MPD reports none and the slider is hidden.
    private var showVolume: Bool {
        switch volumeMode {
        case "always": return true
        case "never": return false
        default: return model.status.volume != nil
        }
    }

    private var randomButton: some View {
        let on = model.status.random
        return Button {
            model.perform(toast: on ? "Random off" : "Random on") { try await $0.setRandom(!on) }
        } label: {
            Image(systemName: "shuffle")
                .font(.title3)
                .frame(width: 44, height: 44)
                .foregroundStyle(on ? Color.white : Color.secondary)
                .background(on ? Color.accentColor : Color.clear, in: Circle())
        }
        .accessibilityLabel("Random")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func fmt(_ s: Double) -> String {
        let t = Int(max(0, s))
        return String(format: "%d:%02d", t / 60, t % 60)
    }

    var body: some View {
        VStack(spacing: 24) {
            HStack {
                ServerMenu()
                Spacer(minLength: 12)
                OutputMenu()
            }
            Spacer()
            Image(systemName: "music.note")
                .font(.system(size: 90))
                .frame(width: 240, height: 240)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 16))

            VStack(spacing: 4) {
                Text(model.current?.displayTitle ?? "Nothing playing").font(.title2.bold())
                Text(model.current?.artist ?? "").foregroundStyle(.secondary)
                Text(model.current?.album ?? "").font(.subheadline).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)

            // Seek slider
            VStack(spacing: 2) {
                if showAudioInfo, let info = audioInfo {
                    Text(info)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Slider(value: $scrub, in: 0...max(model.status.duration, 1)) { editing in
                    scrubbing = editing
                    if !editing {
                        let t = scrub
                        model.perform { try await $0.seek(to: t) }
                    }
                }
                .disabled(model.status.duration == 0)
                HStack {
                    Text(fmt(scrubbing ? scrub : model.elapsed))
                    Spacer()
                    Text(fmt(model.status.duration))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal)

            HStack(spacing: 10) {
                transportButton("gobackward.10", label: "Back 10 seconds", enabled: !stopped) {
                    model.skip(by: -10)
                }
                transportButton("backward.fill", label: "Previous track") {
                    model.perform { try await $0.previous() }
                }
                transportButton("stop.fill", label: "Stop", enabled: !stopped) {
                    model.perform { try await $0.stop() }
                }
                Button { model.togglePlayPause() } label: {
                    Image(systemName: model.status.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 64))
                }
                .accessibilityLabel(model.status.isPlaying ? "Pause" : "Play")
                transportButton("forward.fill", label: "Next track") {
                    model.perform { try await $0.next() }
                }
                transportButton("goforward.10", label: "Forward 10 seconds", enabled: !stopped) {
                    model.skip(by: 10)
                }
            }
            .font(.title2)

            randomButton

            if showVolume {
                HStack {
                    Image(systemName: "speaker.fill")
                    Slider(value: $volume, in: 0...100) { editing in
                        editingVolume = editing
                        if !editing {
                            let v = Int(volume)
                            model.perform { try await $0.setVolume(v) }
                        }
                    }
                    Image(systemName: "speaker.wave.3.fill")
                }
                .padding(.horizontal)
            }

            if let err = model.errorMessage {
                Text(err).font(.footnote).foregroundStyle(.red)
            } else if !model.connected {
                Text("Not connected. Check Settings.").font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding()
        .onAppear {
            volume = Double(model.status.volume ?? 0)
            scrub = model.elapsed
        }
        .onChange(of: model.status.volume) { _, new in
            if !editingVolume, let new { volume = Double(new) }
        }
        .onChange(of: model.elapsed) { _, new in
            if !scrubbing { scrub = new }
        }
    }
}

// MARK: - Queue

/// What gets picked up when you long-press and drag a queue row.
struct QueueDragItem: Codable, Transferable {
    let queueID: Int

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .json)
    }
}

struct QueueView: View {
    @EnvironmentObject var model: PlayerModel

    @State private var confirmClear = false

    private var clearMessage: String {            // String, so no locale grouping of the count
        model.queue.count == 1 ? "This removes the song from the queue."
                               : "This removes all \(model.queue.count) songs from the queue."
    }

    private var queueTitle: String { "Queue (\(model.queue.count))" }   // String: no locale grouping

    /// Row id of the song MPD is playing (or paused on), if it's in the queue.
    private var currentRowID: String? {
        guard let songID = model.status.songID else { return nil }
        return model.queue.first { $0.queueID == songID }?.id
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    ForEach(Array(model.queue.enumerated()), id: \.element.id) { index, song in
                        let isCurrent = song.queueID == model.status.songID
                        Button {
                            if let id = song.queueID { model.perform(flash: "q|\(song.id)") { try await $0.playID(id) } }
                        } label: {
                            HStack(spacing: 12) {
                                Text(verbatim: "\(index + 1)")
                                    .font(.callout.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 40, alignment: .trailing)
                                VStack(alignment: .leading) {
                                    Text(song.displayTitle)
                                        .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                                    Text([song.artist, song.album].compactMap { $0 }.joined(separator: " — "))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                if isCurrent {
                                    Image(systemName: "speaker.wave.2.fill").foregroundStyle(Color.accentColor)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .draggable(QueueDragItem(queueID: song.queueID ?? -1))   // long-press, then drag
                        .rowFlash("q|\(song.id)")
                    }
                    .onDelete { offsets in
                        let ids = offsets.compactMap { model.queue[$0].queueID }
                        model.perform { c in for id in ids { try await c.deleteID(id) } }
                    }
                    // Reordering by long-pressing a row and dropping it elsewhere
                    .dropDestination(for: QueueDragItem.self) { items, index in
                        guard let item = items.first else { return }
                        model.moveQueueItem(id: item.queueID, toInsertionIndex: index)
                    }
                }
                .navigationTitle(queueTitle)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            if let id = currentRowID {
                                withAnimation { proxy.scrollTo(id, anchor: .center) }
                            }
                        } label: {
                            Image(systemName: "scope")
                        }
                        .disabled(currentRowID == nil)
                        .accessibilityLabel("Scroll to current song")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Clear", role: .destructive) { confirmClear = true }
                            .disabled(model.queue.isEmpty)
                    }
                }
                .confirmationDialog("Clear the queue?", isPresented: $confirmClear,
                                    titleVisibility: .visible) {
                    Button("Clear Queue", role: .destructive) {
                        model.perform(toast: "Queue cleared") { try await $0.clearQueue() }
                    }
                    Button("Cancel", role: .cancel) { }
                } message: {
                    Text(clearMessage)
                }
            }
        }
    }
}

// MARK: - Library

enum LibraryRoute: Hashable {
    case folder(String)
    case artists
    case genres
    case albums(title: String, filters: [TagFilter])
    case tracks(title: String, filters: [TagFilter])
    case playlists
    case playlist(String)
}

enum LoadState {
    case idle, loading, loaded
    case failed(String)
}

/// Spinner / error / empty-state overlay shared by the library lists.
struct LoadOverlay: View {
    let state: LoadState
    let isEmpty: Bool
    let emptyText: String

    var body: some View {
        switch state {
        case .idle: Text("Not connected").foregroundStyle(.secondary)
        case .loading: ProgressView()
        case .failed(let message): Text(message).foregroundStyle(.red).padding()
        case .loaded: if isEmpty { Text(emptyText).foregroundStyle(.secondary) }
        }
    }
}

private func clock(_ s: Double) -> String {
    let t = Int(max(0, s))
    return String(format: "%d:%02d", t / 60, t % 60)
}

// MARK: Queue actions (long-press menu)

/// The three queue actions, usable inside a contextMenu or a Menu.
struct QueueMenuItems: View {
    @EnvironmentObject var model: PlayerModel
    let source: QueueSource
    let name: String

    var body: some View {
        Button {
            model.enqueue(source, as: .append, name: name)
        } label: {
            Label("Add to end of queue", systemImage: "text.badge.plus")
        }
        Button {
            model.enqueue(source, as: .playNext, name: name)
        } label: {
            Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        Button {
            model.enqueue(source, as: .replace, name: name)
        } label: {
            Label("Clear queue & play", systemImage: "play.fill")
        }
    }
}

extension View {
    /// Long-press for: add to end / play next / clear queue and play.
    func queueActions(_ source: QueueSource, name: String) -> some View {
        contextMenu { QueueMenuItems(source: source, name: name) }
    }
}

/// Highlights a list row green (success) or red (failure) for about a second.
struct RowFlash: ViewModifier {
    @EnvironmentObject var model: PlayerModel
    let id: String

    func body(content: Content) -> some View {
        content.listRowBackground(color)
    }

    private var color: Color? {
        guard let success = model.flashes[id] else { return nil }
        return (success ? Color.green : Color.red).opacity(0.35)
    }
}

extension View {
    func rowFlash(_ id: String) -> some View { modifier(RowFlash(id: id)) }
}

/// Maps a library route to its screen. Shared by the Library and Search tabs.
struct LibraryDestination: View {
    let route: LibraryRoute

    var body: some View {
        switch route {
        case .folder(let path): FolderView(path: path)
        case .artists: NameListView(kind: .artists)
        case .genres: NameListView(kind: .genres)
        case .albums(let title, let filters): AlbumListView(title: title, filters: filters)
        case .tracks(let title, let filters): TrackListView(title: title, filters: filters)
        case .playlists: PlaylistListView()
        case .playlist(let name): PlaylistTracksView(name: name)
        }
    }
}

struct LibraryView: View {
    @EnvironmentObject var store: ProfileStore

    var body: some View {
        NavigationStack {
            List {
                Section("Browse by") {          // alphabetical
                    NavigationLink(value: LibraryRoute.albums(title: "Albums", filters: [])) {
                        Label("Albums", systemImage: "square.stack")
                    }
                    NavigationLink(value: LibraryRoute.artists) {
                        Label("Artists", systemImage: "music.mic")
                    }
                    NavigationLink(value: LibraryRoute.folder("")) {
                        Label("Folders", systemImage: "folder")
                    }
                    NavigationLink(value: LibraryRoute.genres) {
                        Label("Genres", systemImage: "tag")
                    }
                    NavigationLink(value: LibraryRoute.playlists) {
                        Label("Playlists", systemImage: "music.note.list")
                    }
                }
            }
            .navigationTitle("Library")
            .navigationDestination(for: LibraryRoute.self) { LibraryDestination(route: $0) }
        }
        .id(store.selectedID)    // drop cached folders/albums when the active server changes
    }
}

// MARK: Folders

struct FolderView: View {
    @EnvironmentObject var model: PlayerModel
    let path: String
    @State private var entries: [LibraryEntry] = []
    @State private var state: LoadState = .idle

    var body: some View {
        List(entries) { entry in
            switch entry {
            case .directory(let dir):
                let name = (dir as NSString).lastPathComponent
                NavigationLink(value: LibraryRoute.folder(dir)) {
                    Label(name, systemImage: "folder")
                }
                .queueActions(.folder(dir), name: name)
                .rowFlash(QueueSource.folder(dir).rowID)
            case .song(let song):
                Button {
                    model.enqueue(.files([song.file]), as: .append, name: song.displayTitle)
                } label: {
                    VStack(alignment: .leading) {
                        Text(song.displayTitle)
                        if let a = song.artist { Text(a).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                .foregroundStyle(.primary)
                .queueActions(.files([song.file]), name: song.displayTitle)
                .rowFlash(QueueSource.files([song.file]).rowID)
            case .playlist(let name):
                Label(name, systemImage: "music.note.list")
            }
        }
        .navigationTitle(path.isEmpty ? "Folders" : (path as NSString).lastPathComponent)
        .overlay { LoadOverlay(state: state, isEmpty: entries.isEmpty, emptyText: "This folder is empty") }
        .task(id: model.connected) {
            guard model.connected else { state = .idle; return }
            state = .loading
            do {
                entries = try await model.client.listDirectory(path)
                state = .loaded
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }
}

// MARK: Artists / Genres

struct NameListView: View {
    enum Kind { case artists, genres }
    let kind: Kind

    @EnvironmentObject var model: PlayerModel
    @State private var names: [String] = []
    @State private var tag = "AlbumArtist"
    @State private var state: LoadState = .idle

    var body: some View {
        List(names, id: \.self) { name in
            let filters = [TagFilter(tag: tag, value: name)]
            NavigationLink(value: LibraryRoute.albums(title: name, filters: filters)) {
                Text(name)
            }
            .queueActions(.filters(filters), name: name)
            .rowFlash(QueueSource.filters(filters).rowID)
        }
        .navigationTitle(kind == .artists ? "Artists" : "Genres")
        .overlay {
            LoadOverlay(state: state, isEmpty: names.isEmpty,
                        emptyText: kind == .artists ? "No artists found" : "No genres found")
        }
        .task(id: model.connected) {
            guard model.connected else { state = .idle; return }
            state = .loading
            do {
                switch kind {
                case .artists:
                    let result = try await model.client.listArtists()
                    tag = result.tag
                    names = result.names
                case .genres:
                    tag = "Genre"
                    names = try await model.client.listValues("genre")
                }
                state = .loaded
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }
}

// MARK: Albums

struct AlbumListView: View {
    let title: String
    let filters: [TagFilter]      // empty = every album

    @EnvironmentObject var model: PlayerModel
    @State private var albums: [String] = []
    @State private var state: LoadState = .idle

    var body: some View {
        List(albums, id: \.self) { album in
            let albumFilters = filters + [TagFilter(tag: "Album", value: album)]
            NavigationLink(value: LibraryRoute.tracks(title: album, filters: albumFilters)) {
                Label(album, systemImage: "square.stack")
            }
            .queueActions(.filters(albumFilters), name: album)
            .rowFlash(QueueSource.filters(albumFilters).rowID)
        }
        .navigationTitle(title)
        .toolbar {
            if !filters.isEmpty {
                Menu {
                    QueueMenuItems(source: .filters(filters), name: title)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .overlay { LoadOverlay(state: state, isEmpty: albums.isEmpty, emptyText: "No albums found") }
        .task(id: model.connected) {
            guard model.connected else { state = .idle; return }
            state = .loading
            do {
                albums = try await model.client.listValues("album", filters: filters)
                state = .loaded
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }
}

// MARK: Tracks

struct TrackListView: View {
    let title: String
    let filters: [TagFilter]

    @EnvironmentObject var model: PlayerModel
    @State private var songs: [MPDSong] = []
    @State private var state: LoadState = .idle

    var body: some View {
        List(songs) { song in
            Button {
                model.enqueue(.files([song.file]), as: .append, name: song.displayTitle)
            } label: {
                HStack {
                    Text(verbatim: song.track > 0 ? String(song.track) : "")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(width: 28, alignment: .trailing)
                    VStack(alignment: .leading) {
                        Text(song.displayTitle)
                        if let a = song.artist { Text(a).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    if song.duration > 0 {
                        Text(clock(song.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
            .foregroundStyle(.primary)
            .queueActions(.files([song.file]), name: song.displayTitle)
                .rowFlash(QueueSource.files([song.file]).rowID)
        }
        .navigationTitle(title)
        .toolbar {
            Menu {
                // Uses the songs already on screen, in the order shown.
                QueueMenuItems(source: .files(songs.map(\.file)), name: title)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .disabled(songs.isEmpty)
        }
        .overlay { LoadOverlay(state: state, isEmpty: songs.isEmpty, emptyText: "No songs found") }
        .task(id: model.connected) {
            guard model.connected else { state = .idle; return }
            state = .loading
            do {
                songs = try await model.client.songs(matching: filters)
                state = .loaded
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }
}

// MARK: Playlists

struct PlaylistListView: View {
    @EnvironmentObject var model: PlayerModel
    @State private var names: [String] = []
    @State private var state: LoadState = .idle

    var body: some View {
        List(names, id: \.self) { name in
            let source = QueueSource.playlist(name)
            NavigationLink(value: LibraryRoute.playlist(name)) {
                Label(name, systemImage: "music.note.list")
            }
            .queueActions(source, name: name)
            .rowFlash(source.rowID)
        }
        .navigationTitle("Playlists")
        .overlay { LoadOverlay(state: state, isEmpty: names.isEmpty, emptyText: "No saved playlists") }
        .task(id: model.connected) {
            guard model.connected else { state = .idle; return }
            state = .loading
            do {
                names = try await model.client.listPlaylists()
                state = .loaded
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }
}

struct PlaylistTracksView: View {
    let name: String

    @EnvironmentObject var model: PlayerModel
    @State private var songs: [MPDSong] = []
    @State private var state: LoadState = .idle

    var body: some View {
        // Playlist order is meaningful, so keep it as stored (no sorting).
        List(Array(songs.enumerated()), id: \.offset) { index, song in
            Button {
                model.enqueue(.files([song.file]), as: .append, name: song.displayTitle)
            } label: {
                HStack {
                    Text(verbatim: "\(index + 1)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(width: 28, alignment: .trailing)
                    VStack(alignment: .leading) {
                        Text(song.displayTitle)
                        if let a = song.artist { Text(a).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    if song.duration > 0 {
                        Text(clock(song.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
            .foregroundStyle(.primary)
            .queueActions(.files([song.file]), name: song.displayTitle)
            .rowFlash(QueueSource.files([song.file]).rowID)
        }
        .navigationTitle(name)
        .toolbar {
            Menu {
                QueueMenuItems(source: .playlist(name), name: name)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .disabled(songs.isEmpty)
        }
        .overlay { LoadOverlay(state: state, isEmpty: songs.isEmpty, emptyText: "This playlist is empty") }
        .task(id: model.connected) {
            guard model.connected else { state = .idle; return }
            state = .loading
            do {
                songs = try await model.client.playlistSongs(name)
                state = .loaded
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }
}

// MARK: - Search

struct SearchView: View {
    @EnvironmentObject var model: PlayerModel
    @EnvironmentObject var store: ProfileStore
    @State private var query = ""
    @State private var results = SearchResults()
    @State private var searching = false
    @State private var added: Set<String> = []
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if !results.artists.isEmpty {
                    Section("Artists") {
                        ForEach(results.artists) { hit in
                            // Tapping an artist shows all of their tracks.
                            NavigationLink(value: LibraryRoute.tracks(title: hit.name, filters: hit.filters)) {
                                Label(hit.name, systemImage: "music.mic")
                            }
                            .queueActions(.filters(hit.filters), name: hit.name)
                            .rowFlash(QueueSource.filters(hit.filters).rowID)
                        }
                    }
                }

                if !results.albums.isEmpty {
                    Section("Albums") {
                        ForEach(results.albums) { hit in
                            // Tapping an album shows its tracks in disc and track order.
                            NavigationLink(value: LibraryRoute.tracks(title: hit.album, filters: hit.filters)) {
                                Label {
                                    VStack(alignment: .leading) {
                                        Text(hit.album)
                                        if let artist = hit.artist {
                                            Text(artist).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                } icon: {
                                    Image(systemName: "square.stack")
                                }
                            }
                            .queueActions(.filters(hit.filters), name: hit.album)
                            .rowFlash(QueueSource.filters(hit.filters).rowID)
                        }
                    }
                }

                if !results.tracks.isEmpty {
                    Section {
                        ForEach(results.tracks) { song in
                            Button {
                                added.insert(song.file)
                                model.enqueue(.files([song.file]), as: .append, name: song.displayTitle)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(song.displayTitle)
                                        Text([song.artist, song.album].compactMap { $0 }.joined(separator: " — "))
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    if added.contains(song.file) {
                                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                    } else {
                                        Image(systemName: "plus.circle").foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .foregroundStyle(.primary)
                            .queueActions(.files([song.file]), name: song.displayTitle)
                            .rowFlash(QueueSource.files([song.file]).rowID)
                        }
                    } header: {
                        Text("Tracks")
                    } footer: {
                        if results.hiddenTracks > 0 {
                            Text(verbatim: "Showing the first \(results.tracks.count) of \(results.tracks.count + results.hiddenTracks) tracks. Type more to narrow it down.")
                        }
                    }
                }
            }
            .overlay {
                if let error {
                    Text(error).foregroundStyle(.red).padding()
                } else if results.isEmpty {
                    if searching {
                        ProgressView()
                    } else if query.trimmingCharacters(in: .whitespaces).isEmpty {
                        ContentUnavailableView("Search your library", systemImage: "magnifyingglass",
                                               description: Text("Find artists, albums and tracks."))
                    } else {
                        ContentUnavailableView.search(text: query)
                    }
                }
            }
            .navigationTitle("Search")
            .navigationDestination(for: LibraryRoute.self) { LibraryDestination(route: $0) }
            .onChange(of: store.selectedID) { _, _ in
                query = ""; results = SearchResults(); added = []; error = nil
            }
            .searchable(text: $query, prompt: "Artist, album or track")
            .task(id: query) {
                let term = query.trimmingCharacters(in: .whitespaces)
                guard term.count >= 2, model.connected else { results = SearchResults(); return }
                try? await Task.sleep(nanoseconds: 300_000_000)   // debounce typing
                if Task.isCancelled { return }
                searching = true
                defer { searching = false }
                do {
                    let songs = try await model.client.search(term)
                    if Task.isCancelled { return }
                    results = SearchResults.group(songs, term: term)
                    error = nil
                } catch {
                    if !Task.isCancelled { self.error = error.localizedDescription }
                }
            }
        }
    }
}

// MARK: - Server picker (Now Playing)

struct ServerMenu: View {
    @EnvironmentObject var model: PlayerModel
    @EnvironmentObject var store: ProfileStore

    var body: some View {
        Menu {
            ForEach(store.profiles) { p in
                Button {
                    store.select(p.id)
                    model.connect(to: p)
                } label: {
                    if p.id == store.selectedID {
                        Label(p.name, systemImage: "checkmark")
                    } else {
                        Text(p.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Circle().fill(model.connected ? Color.green : Color.orange).frame(width: 8, height: 8)
                Text(store.selected?.name ?? "No server").lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2)
            }
            .font(.subheadline)
        }
        .disabled(store.profiles.isEmpty)
    }
}

// MARK: - Output picker (Now Playing)

struct OutputMenu: View {
    @EnvironmentObject var model: PlayerModel

    private var title: String {
        let on = model.outputs.filter(\.enabled)
        switch on.count {
        case 0: return "No output"
        case 1: return on[0].name
        default: return "\(on.count) outputs"
        }
    }

    var body: some View {
        Menu {
            // Tap to switch an output on or off (several can be on at once).
            ForEach(model.outputs) { output in
                Button {
                    model.setOutput(output.id, enabled: !output.enabled)
                } label: {
                    if output.enabled {
                        Label(output.name, systemImage: "checkmark")
                    } else {
                        Text(output.name)
                    }
                }
            }
            if model.outputs.count > 1 {
                Divider()
                Menu("Use only\u{2026}") {
                    ForEach(model.outputs) { output in
                        Button(output.name) { model.useOnlyOutput(output.id) }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "speaker.wave.2.fill").font(.caption)
                Text(title).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2)
            }
            .font(.subheadline)
        }
        .disabled(model.outputs.isEmpty)
    }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject var model: PlayerModel
    @EnvironmentObject var store: ProfileStore
    @State private var editorProfile: ServerProfile?
    @AppStorage("pauseOnCall") private var pauseOnCall = true
    @AppStorage("resumeAfterCall") private var resumeAfterCall = true
    @AppStorage("showAudioInfo") private var showAudioInfo = true
    @AppStorage("volumeControlMode") private var volumeMode = "auto"

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(store.profiles) { p in row(p) }
                        .onDelete(perform: delete)
                    Button {
                        editorProfile = ServerProfile(name: "", host: "")
                    } label: {
                        Label("Add Server", systemImage: "plus")
                    }
                } header: {
                    Text("Servers")
                } footer: {
                    Text(store.profiles.isEmpty
                         ? "Add your MPD server to get started."
                         : "Tap a server to switch to it. Tap \(Image(systemName: "info.circle")) to edit. Swipe to delete.")
                }

                if store.selected != nil {
                    Section("Connection") {
                        HStack {
                            Text("Status")
                            Spacer()
                            Text(model.connected ? "Connected" : "Not connected").foregroundStyle(.secondary)
                        }
                        if let err = model.errorMessage {
                            Text(err).font(.footnote).foregroundStyle(.red)
                        }
                        Button("Reconnect") {
                            if let s = store.selected { model.connect(to: s) }
                        }
                        Button("Disconnect", role: .destructive) { model.disconnect() }
                    }
                }

                if model.connected {
                    Section {
                        if model.outputs.isEmpty {
                            Text("The server reported no outputs.").foregroundStyle(.secondary)
                        }
                        ForEach(model.outputs) { output in
                            Toggle(isOn: Binding(
                                get: { model.outputs.first { $0.id == output.id }?.enabled ?? false },
                                set: { model.setOutput(output.id, enabled: $0) }
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(output.name)
                                    if !output.plugin.isEmpty {
                                        Text(output.plugin).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .contextMenu {
                                Button {
                                    model.useOnlyOutput(output.id)
                                } label: {
                                    Label("Use only this output", systemImage: "speaker.wave.2")
                                }
                            }
                        }
                    } header: {
                        Text("Audio outputs")
                    } footer: {
                        Text("Switch on the outputs MPD should play through. Several can be on at once. Long-press an output to use only that one.")
                    }
                }

                Section {
                    Picker("Volume control", selection: $volumeMode) {
                        Text("Automatic").tag("auto")
                        Text("Always show").tag("always")
                        Text("Always hide").tag("never")
                    }
                    Toggle("Show file type, format and bitrate", isOn: $showAudioInfo)
                } header: {
                    Text("Playing screen")
                } footer: {
                    Text("Automatic hides the volume slider when the server reports no volume control, for example when the output's volume is handled by your DAC or amplifier. The bitrate shown is the server's reading at the last update, so it can vary during a track.")
                }

                Section {
                    Toggle("Pause during phone calls", isOn: $pauseOnCall)
                    Toggle("Resume after call ends", isOn: $resumeAfterCall)
                        .disabled(!pauseOnCall)
                } header: {
                    Text("Phone calls")
                } footer: {
                    Text("Pauses playback when a call starts ringing. Works for cellular, FaceTime and other calls that use the iPhone's call screen. It resumes only if the call is what paused the music.")
                }
            }
            .navigationTitle("Settings")
            .onAppear { model.reloadOutputs() }
            .sheet(item: $editorProfile) { p in
                ServerEditor(profile: p)
                    .environmentObject(store)
                    .environmentObject(model)
            }
        }
    }

    @ViewBuilder
    private func row(_ p: ServerProfile) -> some View {
        HStack {
            Button {
                store.select(p.id)
                model.connect(to: p)
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.name)
                        Text(verbatim: "\(p.host):\(p.port)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if p.id == store.selectedID {
                        Image(systemName: model.connected ? "checkmark.circle.fill" : "circle.dotted")
                            .foregroundStyle(model.connected ? Color.green : Color.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button { editorProfile = p } label: { Image(systemName: "info.circle") }
                .buttonStyle(.borderless)
        }
    }

    private func delete(_ offsets: IndexSet) {
        let before = store.selectedID
        store.delete(at: offsets)
        if store.selectedID != before {          // the active server was removed
            if let s = store.selected { model.connect(to: s) } else { model.disconnect() }
        }
    }
}

// MARK: - Add / edit a server

struct ServerEditor: View {
    @EnvironmentObject var store: ProfileStore
    @EnvironmentObject var model: PlayerModel
    @Environment(\.dismiss) private var dismiss

    @State private var profile: ServerProfile
    @State private var portText: String
    @State private var password = ""

    init(profile: ServerProfile) {
        _profile = State(initialValue: profile)
        _portText = State(initialValue: String(profile.port))
    }

    private var isNew: Bool { !store.profiles.contains { $0.id == profile.id } }
    private var port: Int? {
        guard let p = Int(portText), (1...65535).contains(p) else { return nil }
        return p
    }
    private var host: String { profile.host.trimmingCharacters(in: .whitespaces) }
    private var canSave: Bool { !host.isEmpty && port != nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name (e.g. Home)", text: $profile.name)
                    TextField("Host or IP", text: $profile.host)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Port", text: $portText)
                        .keyboardType(.numberPad)
                    SecureField("Password (optional)", text: $password)
                } footer: {
                    Text(port == nil ? "Port must be between 1 and 65535."
                                     : "The password is stored in the Keychain.")
                }
            }
            .navigationTitle(isNew ? "New Server" : "Edit Server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? "Save & Connect" : "Save") { save() }.disabled(!canSave)
                }
            }
            .onAppear { password = Keychain.get(profile.passwordAccount) ?? "" }
        }
    }

    private func save() {
        guard let port else { return }
        var p = profile
        p.host = host
        p.port = port
        let name = p.name.trimmingCharacters(in: .whitespaces)
        p.name = name.isEmpty ? host : name

        let wasNew = isNew
        let wasActive = store.selectedID == p.id
        store.upsert(p, password: password)

        if wasNew {
            store.select(p.id)
            model.connect(to: p)
        } else if wasActive {
            model.connect(to: p)    // host/port/password may have changed
        }
        dismiss()
    }
}
