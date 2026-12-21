import SwiftUI
import UniformTypeIdentifiers

// MARK: - Root

enum AppTab: Hashable { case playing, queue, library, search, settings }

extension View {
    /// Since iPadOS 18 the tab bar floats at the TOP of an iPad screen, and there is no setting to
    /// change that. The system puts it at the bottom whenever the window is "compact" wide (as in
    /// Slide Over), so on iPad we tell the tab view it is compact. iPhones are left alone.
    @ViewBuilder
    func bottomTabBarOnIPad() -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            environment(\.horizontalSizeClass, .compact)
        } else {
            self
        }
    }
}

/// Lets a screen ask the tab bar to switch tabs (used by the swipe gestures).
private struct SwitchTabKey: EnvironmentKey {
    static let defaultValue: (AppTab) -> Void = { _ in }
}

extension EnvironmentValues {
    var switchTab: (AppTab) -> Void {
        get { self[SwitchTabKey.self] }
        set { self[SwitchTabKey.self] = newValue }
    }
}

extension View {
    /// Fires only for horizontal swipes, so vertical scrolling is never mistaken for one.
    /// `easy` accepts shorter, more diagonal swipes (a thumb sweeps in an arc, not a straight line).
    func onHorizontalSwipe(left: (() -> Void)? = nil, right: (() -> Void)? = nil,
                           easy: Bool = false) -> some View {
        let distance: CGFloat = easy ? 45 : 70          // how far the finger must travel sideways
        let slope: CGFloat = easy ? 1.2 : 2             // how much more sideways than up/down
        return simultaneousGesture(
            DragGesture(minimumDistance: easy ? 15 : 25).onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dx) > distance, abs(dx) > abs(dy) * slope else { return }
                if dx < 0 { left?() } else { right?() }
            }
        )
    }
}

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
        .bottomTabBarOnIPad()
        .environment(\.switchTab, { target in tab = target })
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
    @EnvironmentObject var clock: PlaybackClock
    @State private var volume: Double = 0
    @State private var editingVolume = false
    @State private var scrub: Double = 0
    @State private var scrubbing = false
    @State private var showInfoAlert = false

    @AppStorage("volumeControlMode") private var volumeMode = "auto"

    @AppStorage("showAudioInfo") private var showAudioInfo = true

    private var stopped: Bool { model.status.state == "stop" }
    @AppStorage("showLoopButton") private var showLoopButton = true
    @AppStorage("showRandomButton") private var showRandomButton = true
    @AppStorage("showInfoButton") private var showInfoButton = true

    /// The cover from the server, or the music note when the song has none.
    @ViewBuilder private func artworkView(side: CGFloat) -> some View {
        let corner = side * 0.067
        if let art = model.artwork {
            Image(uiImage: art)
                .resizable()
                .scaledToFill()
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: corner))
                .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
        } else {
            Image(systemName: "music.note")
                .font(.system(size: side * 0.375))
                .frame(width: side, height: side)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: corner))
        }
    }

    /// Cover size for this screen: about a third of its height, kept within sensible limits
    /// (small iPhones up to the largest iPad).
    private func artworkSide(for size: CGSize) -> CGFloat {
        max(120, min(size.height * 0.34, min(size.width - 64, 380)))
    }

    @Environment(\.switchTab) private var switchTab

    /// Swipe left = go to the Queue tab. Easy to trigger with a right-hand thumb.
    private func swipesToQueue<V: View>(_ view: V) -> some View {
        view.onHorizontalSwipe(left: { switchTab(.queue) }, easy: true)
    }

    /// Flexible empty space that also responds to swipes. The sliders are deliberately not
    /// part of the swipe area, so dragging them never changes tabs.
    private var swipeZone: some View {
        swipesToQueue(
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        )
    }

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
            Image(systemName: symbol).frame(maxWidth: 52, minHeight: 48)   // shrinks on narrow screens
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

    /// Where the current song lives on the server. MPD reports it relative to its music folder.
    private var trackLocation: (message: String, path: String)? {
        guard let file = model.current?.file else { return nil }
        if file.contains("://") { return ("Stream address:\n\(file)", file) }
        let path = file as NSString
        let folder = path.deletingLastPathComponent
        return ("Folder: \(folder.isEmpty ? "(top of the music folder)" : folder)\nFile: \(path.lastPathComponent)", file)
    }

    private var infoButton: some View {
        Button {
            showInfoAlert = true
        } label: {
            Image(systemName: "info.circle")
                .font(.title3)
                .frame(width: 44, height: 44)
                .foregroundStyle(Color.secondary)
        }
        .disabled(model.current == nil)
        .accessibilityLabel("Track info")
    }

    /// Off -> one song -> all -> off. Grey when off, filled colour when on.
    private var loopButton: some View {
        let mode = model.status.loopMode
        return Button {
            let next = mode.next
            model.perform(toast: next.message) { try await $0.setLoop(next) }
        } label: {
            Image(systemName: mode == .one ? "repeat.1" : "repeat")
                .font(.title3)
                .frame(width: 44, height: 44)
                .foregroundStyle(mode == .off ? Color.secondary : Color.white)
                .background(mode == .off ? Color.clear : Color.accentColor, in: Circle())
        }
        .accessibilityLabel("Loop")
        .accessibilityValue(mode.spokenName)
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
        GeometryReader { geo in
            ScrollView {
                content(in: geo.size)
                    .frame(maxWidth: 560)                                    // readable width on iPad
                    .frame(maxWidth: .infinity, minHeight: geo.size.height)  // fills the screen, centred
                    // Behind everything: any gap between the controls, and the space beside them, swipes too.
                    // Sliders and buttons sit on top, so they keep working normally.
                    .background(swipesToQueue(Color.clear.contentShape(Rectangle())))
            }
            .scrollBounceBehavior(.basedOnSize)   // scrolls only when the screen is too short
            // A strip down the right edge, full height, where a right thumb naturally starts a swipe.
            // It sits clear of the sliders (they end about 32 points from the edge).
            .overlay(alignment: .trailing) {
                swipesToQueue(Color.clear.frame(width: 28).contentShape(Rectangle()))
            }
        }
    }

    private func content(in size: CGSize) -> some View {
        VStack(spacing: size.height < 640 ? 12 : 20) {
            HStack {
                ServerMenu()
                Spacer(minLength: 12)
                OutputMenu()
            }
            swipeZone
            artworkView(side: artworkSide(for: size))
                .contentShape(Rectangle())
                .onHorizontalSwipe(left: { switchTab(.queue) }, easy: true)

            VStack(spacing: 4) {
                Text(model.current?.displayTitle ?? "Nothing playing").font(.title2.bold())
                Text(model.current?.artist ?? "").foregroundStyle(.secondary)
                Text(model.current?.album ?? "").font(.subheadline).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .contentShape(Rectangle())
            .onHorizontalSwipe(left: { switchTab(.queue) }, easy: true)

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
                    Text(fmt(scrubbing ? scrub : clock.elapsed))
                    Spacer()
                    Text(fmt(model.status.duration))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal)

            HStack(spacing: 6) {
                transportButton("gobackward.10", label: "Back 10 seconds", enabled: !stopped) {
                    model.skip(by: -10)
                }
                transportButton("backward.fill", label: "Previous track") {
                    model.perform { try await $0.previous() }
                }
                transportButton("stop.fill", label: "Stop", enabled: !stopped) {
                    model.perform { try await $0.stop() }
                }
                transportButton(model.status.isPlaying ? "pause.fill" : "play.fill",
                                label: model.status.isPlaying ? "Pause" : "Play") {
                    model.togglePlayPause()
                }
                transportButton("forward.fill", label: "Next track") {
                    model.perform { try await $0.next() }
                }
                transportButton("goforward.10", label: "Forward 10 seconds", enabled: !stopped) {
                    model.skip(by: 10)
                }
            }
            .font(.title)
            .frame(maxWidth: 360)

            if showInfoButton || showLoopButton || showRandomButton {
                HStack(spacing: 28) {
                    if showInfoButton { infoButton }          // left of loop and random
                    if showLoopButton { loopButton }
                    if showRandomButton { randomButton }
                }
            }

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
            swipeZone
        }
        .padding()
        .alert("Track location", isPresented: $showInfoAlert) {
            Button("Copy path") {
                if let path = trackLocation?.path { UIPasteboard.general.string = path }
            }
            Button("Done", role: .cancel) { }
        } message: {
            Text(trackLocation?.message ?? "")
        }
        .onAppear {
            volume = Double(model.status.volume ?? 0)
            scrub = clock.elapsed
        }
        .onChange(of: model.status.volume) { _, new in
            if !editingVolume, let new { volume = Double(new) }
        }
        .onChange(of: clock.elapsed) { _, new in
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
    @State private var showSaveSheet = false
    @Environment(\.switchTab) private var switchTab

    private var clearMessage: String {            // String, so no locale grouping of the count
        model.queue.count == 1 ? "This removes the song from the queue."
                               : "This removes all \(model.queue.count) songs from the queue."
    }

    /// "Queue (2:34:10)": the total running time of everything in the queue.
    private var queueTitle: String {
        guard !model.queue.isEmpty else { return "Queue" }
        let total = Int(model.queue.reduce(0) { $0 + $1.duration })
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        let text = h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
        return "Queue (\(text))"
    }

    /// Row id of the song MPD is playing (or paused on), if it's in the queue.
    private var currentRowID: String? {
        guard let songID = model.status.songID else { return nil }
        return model.queue.first { $0.queueID == songID }?.id
    }

    private func dragPreview(_ song: MPDSong, _ index: Int) -> some View {
        Text(verbatim: "\(index + 1)  \(song.displayTitle)")
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    ForEach(Array(model.queue.enumerated()), id: \.element.id) { index, song in
                        let isCurrent = song.queueID == model.status.songID
                        HStack(spacing: 8) {
                            // The queue number is the drag handle: long-press it, then drag to reorder.
                            Text(verbatim: "\(index + 1)")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 48, alignment: .trailing)
                                .contentShape(Rectangle())
                                .draggable(QueueDragItem(queueID: song.queueID ?? -1)) {
                                    dragPreview(song, index)
                                }

                            // Tap the song to play it. Long-press it for Play next / Remove.
                            Button {
                                if let id = song.queueID {
                                    model.perform(flash: "q|\(song.id)") { try await $0.playID(id) }
                                }
                            } label: {
                                HStack {
                                    VStack(alignment: .leading) {
                                        HStack(spacing: 8) {
                                            Text(song.displayTitle)
                                                .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                                                .lineLimit(1)
                                            Spacer(minLength: 4)
                                            if song.duration > 0 {
                                                Text(clock(song.duration))
                                                    .font(.caption.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                                    .fixedSize()
                                            }
                                        }
                                        Text([song.artist, song.album].compactMap { $0 }.joined(separator: " — "))
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    if isCurrent {
                                        Image(systemName: "speaker.wave.2.fill")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button {
                                    model.playNextInQueue(song)
                                } label: {
                                    Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward")
                                }
                                Button(role: .destructive) {
                                    model.removeFromQueue(song)
                                } label: {
                                    Label("Remove track", systemImage: "trash")
                                }
                            }
                        }
                        .rowFlash("q|\(song.id)")
                    }
                    // Reordering. Without this, the list never opens a gap for the dragged row and
                    // the drop is rejected (the row snaps back). The drag itself still starts only
                    // from the queue number.
                    .onMove { from, to in
                        guard let i = from.first, let id = model.queue[i].queueID else { return }
                        model.moveQueueItem(id: id, toInsertionIndex: to)
                    }
                    // Drop target for rows dragged by their number
                    .dropDestination(for: QueueDragItem.self) { items, index in
                        guard let item = items.first else { return }
                        model.moveQueueItem(id: item.queueID, toInsertionIndex: index)
                    }
                }
                .onHorizontalSwipe(left: { switchTab(.library) }, right: { switchTab(.playing) }, easy: true)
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
                    #if compiler(>=6.2)
                    if #available(iOS 26.0, *) {
                        ToolbarSpacer(.fixed, placement: .topBarLeading)
                    }
                    #endif
                    ToolbarItem(placement: .topBarLeading) {
                        QueueSortMenu(enabled: model.queue.count >= 2) { model.sortQueue(by: $0) }
                            .equatable()
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            showSaveSheet = true
                        } label: {
                            Image(systemName: "square.and.arrow.down")
                        }
                        .disabled(model.queue.isEmpty)
                        .accessibilityLabel("Save queue as playlist")
                    }
                    // iOS 26 merges neighbouring toolbar buttons into one pill; keep them apart.
                    #if compiler(>=6.2)
                    if #available(iOS 26.0, *) {
                        ToolbarSpacer(.fixed, placement: .topBarTrailing)
                    }
                    #endif
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Clear", role: .destructive) { confirmClear = true }
                            .disabled(model.queue.isEmpty)
                    }
                }
                .sheet(isPresented: $showSaveSheet) {
                    SavePlaylistSheet()
                        .environmentObject(model)
                        .presentationDetents([.medium, .large])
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

/// The sort menu. It only redraws when `enabled` changes: the queue screen re-renders every half
/// second while a song plays (the elapsed-time clock), and redrawing an open menu made it flicker.
struct QueueSortMenu: View, Equatable {
    let enabled: Bool
    let sort: (QueueSortKey) -> Void

    static func == (l: QueueSortMenu, r: QueueSortMenu) -> Bool { l.enabled == r.enabled }

    var body: some View {
        Menu {
            Section("Sort queue by") {
                Button { sort(.artist) } label: { Label("Artist", systemImage: "music.mic") }
                Button { sort(.title) } label: { Label("Song Title", systemImage: "textformat") }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
        }
        .disabled(!enabled)
        .accessibilityLabel("Sort queue")
    }
}

// MARK: - Save queue as playlist

struct SavePlaylistSheet: View {
    @EnvironmentObject var model: PlayerModel
    @Environment(\.dismiss) private var dismiss

    @State private var names: [String] = []
    @State private var loading = true
    @State private var showNewAlert = false
    @State private var newName = ""
    @State private var target: String?          // an existing playlist waiting for Add / Replace
    @State private var working = false
    @State private var errorText: String?

    private var songCount: String {
        model.queue.count == 1 ? "1 song" : "\(model.queue.count) songs"
    }

    var body: some View {
        NavigationStack {
            List {
                if let errorText {
                    Section { Text(errorText).foregroundStyle(.red) }
                }

                Section {
                    Button {
                        newName = ""
                        showNewAlert = true
                    } label: {
                        Label("New playlist\u{2026}", systemImage: "plus")
                    }
                }

                Section {
                    if loading {
                        ProgressView()
                    } else if names.isEmpty {
                        Text("No saved playlists yet").foregroundStyle(.secondary)
                    }
                    ForEach(names, id: \.self) { name in
                        Button {
                            target = name
                        } label: {
                            Label(name, systemImage: "music.note.list")
                        }
                        .foregroundStyle(.primary)
                    }
                } header: {
                    Text("Save to existing playlist")
                }
            }
            .disabled(working)
            .navigationTitle("Save Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .alert("New Playlist", isPresented: $showNewAlert) {
                TextField("Playlist name", text: $newName)
                Button("Save") { saveNew() }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("Saves the \(songCount) in the queue.")
            }
            .confirmationDialog(
                "Save to \u{201C}\(target ?? "")\u{201D}",
                isPresented: Binding(get: { target != nil }, set: { if !$0 { target = nil } }),
                titleVisibility: .visible,
                presenting: target
            ) { name in
                Button("Add to end of playlist") { save(name, mode: .append) }
                Button("Replace playlist", role: .destructive) { save(name, mode: .replace) }
                Button("Cancel", role: .cancel) { }
            } message: { _ in
                Text("What should happen to the songs already in this playlist?")
            }
            .task {
                do { names = try await model.client.listPlaylists() }
                catch { errorText = error.localizedDescription }
                loading = false
            }
        }
    }

    private func validationError(_ name: String) -> String? {
        if name.isEmpty { return "Enter a name for the playlist." }
        if name.contains("/") || name.contains("\n") { return "Playlist names can\u{2019}t contain \u{201C}/\u{201D} or line breaks." }
        return nil
    }

    private func saveNew() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = validationError(name) { errorText = problem; return }
        errorText = nil
        if names.contains(name) {
            // That name exists already: ask whether to add to it or replace it.
            Task {
                try? await Task.sleep(nanoseconds: 400_000_000)   // let the alert finish closing
                target = name
            }
        } else {
            save(name, mode: .new)
        }
    }

    private func save(_ name: String, mode: PlaylistSaveMode) {
        working = true
        errorText = nil
        Task {
            do {
                try await model.client.saveQueue(as: name, mode: mode)
                model.showToast(mode == .append ? "Added to \u{201C}\(name)\u{201D}" : "Saved \u{201C}\(name)\u{201D}")
                dismiss()
            } catch {
                errorText = error.localizedDescription
                working = false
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
    @Environment(\.switchTab) private var switchTab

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
            .onHorizontalSwipe(right: { switchTab(.queue) }, easy: true)   // top-level list only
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
                            // Tapping an artist shows their albums; tapping an album shows its tracks.
                            NavigationLink(value: LibraryRoute.albums(title: hit.name, filters: hit.filters)) {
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
    @State private var stats: [(String, String)] = []
    @State private var statsExpanded = false
    @AppStorage("pauseOnCall") private var pauseOnCall = true
    @AppStorage("resumeAfterCall") private var resumeAfterCall = true
    @AppStorage("showAlbumArt") private var showAlbumArt = true
    @AppStorage("showLoopButton") private var showLoopButton = true
    @AppStorage("showRandomButton") private var showRandomButton = true
    @AppStorage("showInfoButton") private var showInfoButton = true
    @AppStorage("cacheAlbumArt") private var cacheAlbumArt = true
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
                    Toggle("Show track info button", isOn: $showInfoButton)
                    Toggle("Show loop button", isOn: $showLoopButton)
                    Toggle("Show random button", isOn: $showRandomButton)
                } header: {
                    Text("Playing screen")
                } footer: {
                    Text("Automatic hides the volume slider when the server reports no volume control, for example when the output's volume is handled by your DAC or amplifier. The bitrate shown is the server's reading at the last update, so it can vary during a track.")
                }

                Section {
                    AppIconPicker()
                } header: {
                    Text("App icon")
                } footer: {
                    Text("iOS shows a short confirmation when the icon changes.")
                }

                Section {
                    Toggle("Show album art", isOn: $showAlbumArt)
                    Toggle("Cache album art", isOn: $cacheAlbumArt)
                } header: {
                    Text("Album art")
                } footer: {
                    Text("Covers come from your MPD server and appear on the Playing tab only. Turning the cache off deletes the saved images, and covers are then fetched again each time.")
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

                Section {
                    if statsExpanded {
                        if stats.isEmpty {
                            Text(model.connected ? "Loading\u{2026}" : "Not connected.")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(Array(stats.enumerated()), id: \.offset) { _, pair in
                            HStack {
                                Text(Self.statLabel(pair.0))
                                Spacer()
                                Text(verbatim: Self.statValue(pair.0, pair.1)).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    // Tapping the heading opens or closes the section; stats are fetched only when opened.
                    Button {
                        withAnimation { statsExpanded.toggle() }
                        if statsExpanded { loadStats() }
                    } label: {
                        HStack {
                            Text("Stats")
                            Spacer()
                            Image(systemName: "chevron.right")
                                .rotationEffect(.degrees(statsExpanded ? 90 : 0))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stats")
                    .accessibilityValue(statsExpanded ? "Expanded" : "Collapsed")
                }
            }
            .navigationTitle("Settings")
            .onAppear { model.reloadOutputs() }
            .onChange(of: model.connected) { _, _ in if statsExpanded { loadStats() } }
            .onChange(of: showAlbumArt) { _, _ in model.reloadArtwork() }
            .onChange(of: cacheAlbumArt) { _, on in if !on { ArtCache.shared.clear() } }
            .sheet(item: $editorProfile) { p in
                ServerEditor(profile: p)
                    .environmentObject(store)
                    .environmentObject(model)
            }
        }
    }

    // MARK: Stats

    private func loadStats() {
        guard model.connected else { stats = []; return }
        Task {
            if let result = try? await model.client.stats() { stats = result }
        }
    }

    private static func statLabel(_ key: String) -> String {
        switch key {
        case "artists": return "Artists"
        case "albums": return "Albums"
        case "songs": return "Songs"
        case "uptime": return "Uptime"
        case "playtime": return "Play time"
        case "db_playtime": return "Database play time"
        case "db_update": return "Database updated"
        default: return key
        }
    }

    private static func statValue(_ key: String, _ value: String) -> String {
        guard let n = Double(value) else { return value }
        switch key {
        case "uptime", "playtime", "db_playtime":
            let t = Int(n)
            let d = t / 86400, h = (t % 86400) / 3600, m = (t % 3600) / 60, sec = t % 60
            if d > 0 { return "\(d)d \(h)h \(m)m" }
            if h > 0 { return "\(h)h \(m)m \(sec)s" }
            return "\(m)m \(sec)s"
        case "db_update":
            return Date(timeIntervalSince1970: n).formatted(date: .abbreviated, time: .shortened)
        default:
            return Int(n).formatted(.number)      // counts with thousands separators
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

// MARK: - App icon picker

struct AppIconPicker: View {
    /// name == nil is the icon the app ships with; the others are alternates from the asset catalog.
    /// The titles are not shown on screen; they are only read aloud by VoiceOver.
    private let options: [(name: String?, title: String, preview: String)] = [
        (nil, "Minimal", "IconPreviewMinimal"),
        ("AppIconPsychedelic", "Psychedelic", "IconPreviewTrippy")
    ]

    @State private var current: String? = UIApplication.shared.alternateIconName
    @State private var errorText: String?

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 32) {
                ForEach(options, id: \.title) { option in
                    let selected = current == option.name
                    Button {
                        choose(option.name)
                    } label: {
                        Image(option.preview)
                            .resizable()
                            .frame(width: 76, height: 76)
                            .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 17, style: .continuous)
                                    .stroke(selected ? Color.accentColor : Color.secondary.opacity(0.3),
                                            lineWidth: selected ? 3 : 1)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(option.title) icon")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .frame(maxWidth: .infinity)

            if let errorText {
                Text(errorText).font(.footnote).foregroundStyle(.red)
            }
        }
        .padding(.vertical, 6)
        .onAppear { current = UIApplication.shared.alternateIconName }
    }

    private func choose(_ name: String?) {
        guard name != current else { return }
        guard UIApplication.shared.supportsAlternateIcons else {
            errorText = "This device doesn\u{2019}t support changing the app icon."
            return
        }
        Task { @MainActor in
            do {
                try await UIApplication.shared.setAlternateIconName(name)
                current = name
                errorText = nil
            } catch {
                errorText = error.localizedDescription
            }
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
