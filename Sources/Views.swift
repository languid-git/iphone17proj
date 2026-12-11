import SwiftUI

// MARK: - Root

struct ContentView: View {
    @EnvironmentObject var model: PlayerModel
    @EnvironmentObject var store: ProfileStore

    var body: some View {
        TabView {
            NowPlayingView().tabItem { Label("Playing", systemImage: "play.circle") }
            QueueView().tabItem { Label("Queue", systemImage: "list.number") }
            // .id(...) throws away cached folders/results when the active server changes
            NavigationStack { LibraryView(path: "") }
                .id(store.selectedID)
                .tabItem { Label("Library", systemImage: "music.note.list") }
            SearchView()
                .id(store.selectedID)
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
            SettingsView().tabItem { Label("Settings", systemImage: "gear") }
        }
    }
}

// MARK: - Now Playing

struct NowPlayingView: View {
    @EnvironmentObject var model: PlayerModel
    @State private var volume: Double = 0
    @State private var editingVolume = false
    @State private var scrub: Double = 0
    @State private var scrubbing = false

    private func fmt(_ s: Double) -> String {
        let t = Int(max(0, s))
        return String(format: "%d:%02d", t / 60, t % 60)
    }

    var body: some View {
        VStack(spacing: 24) {
            HStack {
                ServerMenu()
                Spacer()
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

            HStack(spacing: 40) {
                Button { model.perform { try await $0.previous() } } label: {
                    Image(systemName: "backward.fill")
                }
                Button { model.togglePlayPause() } label: {
                    Image(systemName: model.status.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 64))
                }
                Button { model.perform { try await $0.next() } } label: {
                    Image(systemName: "forward.fill")
                }
            }
            .font(.title)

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

            if let err = model.errorMessage {
                Text(err).font(.footnote).foregroundStyle(.red)
            } else if !model.connected {
                Text("Not connected. Check Settings.").font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding()
        .onAppear {
            volume = Double(model.status.volume)
            scrub = model.elapsed
        }
        .onChange(of: model.status.volume) { _, new in
            if !editingVolume { volume = Double(new) }
        }
        .onChange(of: model.elapsed) { _, new in
            if !scrubbing { scrub = new }
        }
    }
}

// MARK: - Queue

struct QueueView: View {
    @EnvironmentObject var model: PlayerModel

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.queue) { song in
                    Button {
                        if let id = song.queueID { model.perform { try await $0.playID(id) } }
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(song.displayTitle)
                                Text(song.artist ?? "").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if song.queueID == model.status.songID {
                                Image(systemName: "speaker.wave.2.fill").foregroundStyle(.tint)
                            }
                        }
                    }
                    .foregroundStyle(.primary)
                }
                .onDelete { offsets in
                    let ids = offsets.compactMap { model.queue[$0].queueID }
                    model.perform { c in for id in ids { try await c.deleteID(id) } }
                }
            }
            .navigationTitle("Queue")
            .toolbar {
                Button("Clear", role: .destructive) { model.perform { try await $0.clearQueue() } }
            }
        }
    }
}

// MARK: - Library (folder browser)

struct LibraryView: View {
    @EnvironmentObject var model: PlayerModel
    let path: String
    @State private var entries: [LibraryEntry] = []
    @State private var error: String?

    var body: some View {
        List(entries) { entry in
            switch entry {
            case .directory(let dir):
                NavigationLink(value: dir) {
                    Label((dir as NSString).lastPathComponent, systemImage: "folder")
                }
                .contextMenu {
                    Button("Add to queue", systemImage: "plus") { model.perform { try await $0.add(dir) } }
                }
            case .song(let song):
                Button {
                    model.perform { try await $0.add(song.file) }
                } label: {
                    VStack(alignment: .leading) {
                        Text(song.displayTitle)
                        if let a = song.artist { Text(a).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                .foregroundStyle(.primary)
            case .playlist(let name):
                Label(name, systemImage: "music.note.list")
            }
        }
        .navigationTitle(path.isEmpty ? "Library" : (path as NSString).lastPathComponent)
        .navigationDestination(for: String.self) { LibraryView(path: $0) }
        .task(id: model.connected) {
            guard model.connected else { return }
            do { entries = try await model.client.listDirectory(path) }
            catch { self.error = error.localizedDescription }
        }
        .overlay { if let error { Text(error).foregroundStyle(.red) } }
    }
}

// MARK: - Search

struct SearchView: View {
    @EnvironmentObject var model: PlayerModel
    @State private var query = ""
    @State private var results: [MPDSong] = []
    @State private var searching = false
    @State private var added: Set<String> = []
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List(results) { song in
                Button {
                    added.insert(song.file)
                    model.perform { try await $0.add(song.file) }
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(song.displayTitle)
                            Text([song.artist, song.album].compactMap { $0 }.joined(separator: " — "))
                                .font(.caption).foregroundStyle(.secondary)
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
            }
            .overlay {
                if let error {
                    Text(error).foregroundStyle(.red)
                } else if results.isEmpty && !searching {
                    if query.trimmingCharacters(in: .whitespaces).isEmpty {
                        ContentUnavailableView("Search your library", systemImage: "magnifyingglass",
                                               description: Text("Matches title, artist, album and file name."))
                    } else {
                        ContentUnavailableView.search(text: query)
                    }
                }
            }
            .navigationTitle("Search")
            .searchable(text: $query, prompt: "Title, artist, album")
            .task(id: query) {
                let term = query.trimmingCharacters(in: .whitespaces)
                guard term.count >= 2, model.connected else { results = []; return }
                try? await Task.sleep(nanoseconds: 300_000_000)   // debounce typing
                if Task.isCancelled { return }
                searching = true
                defer { searching = false }
                do {
                    results = Array(try await model.client.search(term).prefix(200))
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
                Text(store.selected?.name ?? "No server")
                Image(systemName: "chevron.down").font(.caption2)
            }
            .font(.subheadline)
        }
        .disabled(store.profiles.isEmpty)
    }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject var model: PlayerModel
    @EnvironmentObject var store: ProfileStore
    @State private var editorProfile: ServerProfile?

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
            }
            .navigationTitle("Settings")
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
                        Text("\(p.host):\(p.port)").font(.caption).foregroundStyle(.secondary)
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
