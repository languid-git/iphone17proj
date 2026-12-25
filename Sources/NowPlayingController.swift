import AVFoundation
import MediaPlayer
import UIKit

/// Lock screen / Control Center integration.
///
/// iOS only shows Now Playing info and routes remote commands to the app that
/// owns an active audio session. Because MPD plays the audio (not this phone),
/// we loop a silent buffer to become the "Now Playing app" and to stay alive
/// in the background. Requires the "Audio" background mode.
@MainActor
final class NowPlayingController {
    private var player: AVAudioPlayer?
    private var commandsConfigured = false
    private var interruptionObserver: NSObjectProtocol?
    private let placeholder = NowPlayingController.makeArtwork()
    private var coverImage: UIImage?
    private var coverArtwork: MPMediaItemArtwork?

    // MARK: remote commands

    func configureRemoteCommands(model: PlayerModel) {
        guard !commandsConfigured else { return }
        commandsConfigured = true
        let c = MPRemoteCommandCenter.shared()

        c.playCommand.addTarget { [weak model] _ in
            Task { @MainActor in model?.resume() }
            return .success
        }
        c.pauseCommand.addTarget { [weak model] _ in
            Task { @MainActor in model?.pausePlayback() }
            return .success
        }
        c.togglePlayPauseCommand.addTarget { [weak model] _ in
            Task { @MainActor in model?.togglePlayPause() }
            return .success
        }
        c.nextTrackCommand.addTarget { [weak model] _ in
            Task { @MainActor in model?.perform { try await $0.next() } }
            return .success
        }
        c.previousTrackCommand.addTarget { [weak model] _ in
            Task { @MainActor in model?.perform { try await $0.previous() } }
            return .success
        }
        c.changePlaybackPositionCommand.addTarget { [weak model] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let t = e.positionTime
            Task { @MainActor in model?.perform { try await $0.seek(to: t) } }
            return .success
        }
    }

    // MARK: lifecycle

    func start() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
            if interruptionObserver == nil {
                // Phone calls (and alarms, Siri...) interrupt our audio session. When the
                // interruption ends, take the session back so lock-screen controls keep working.
                interruptionObserver = NotificationCenter.default.addObserver(
                    forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
                ) { [weak self] note in
                    let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                    guard raw == AVAudioSession.InterruptionType.ended.rawValue else { return }
                    Task { @MainActor in self?.reactivate() }
                }
            }
            if player == nil {
                let p = try AVAudioPlayer(data: Self.silentWAV())
                p.numberOfLoops = -1
                p.prepareToPlay()
                player = p
            }
        } catch {
            // Not fatal: the app still works, there just won't be lock-screen controls.
        }
    }

    private func reactivate() {
        guard player != nil else { return }      // not connected: nothing to restore
        try? AVAudioSession.sharedInstance().setActive(true)
        player?.play()
    }

    func stop() {
        player?.stop()
        player = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: updates

    func update(status: MPDStatus, song: MPDSong?, queueCount: Int, cover: UIImage?) {
        let center = MPNowPlayingInfoCenter.default()

        guard status.state != "stop", let song else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            player?.pause()
            return
        }

        if player?.isPlaying == false { player?.play() }

        // The lock screen has no spare fields, so the queue position and audio format ride along
        // in the album line (the album name goes last so that it is what gets cut off if it is long).
        var details: [String] = []
        if let pos = status.songPos, queueCount > 0 { details.append("\(pos + 1) of \(queueCount)") }
        let ext = (song.file as NSString).pathExtension.uppercased()
        var format: [String] = []
        if !ext.isEmpty, ext.count <= 5 { format.append(ext) }
        if let f = status.audioFormat { format.append(f) }
        if !format.isEmpty { details.append(format.joined(separator: " "))}
        if let album = song.album, !album.isEmpty { details.append(album) }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: song.displayTitle,
            MPMediaItemPropertyArtist: song.artist ?? "",
            MPMediaItemPropertyAlbumTitle: details.joined(separator: " · "),
            MPMediaItemPropertyPlaybackDuration: status.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: status.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: status.isPlaying ? 1.0 : 0.0,
            MPMediaItemPropertyArtwork: artwork(for: cover)
        ]
        if let pos = status.songPos, queueCount > 0 {
            info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = pos
            info[MPNowPlayingInfoPropertyPlaybackQueueCount] = queueCount
        }
        center.nowPlayingInfo = info
        center.playbackState = status.isPlaying ? .playing : .paused
    }

    /// The real cover when there is one, otherwise the music note. Rebuilt only when the cover changes.
    private func artwork(for cover: UIImage?) -> MPMediaItemArtwork {
        guard let cover else { return placeholder }
        if coverImage !== cover {
            coverImage = cover
            coverArtwork = MPMediaItemArtwork(boundsSize: cover.size) { _ in cover }
        }
        return coverArtwork ?? placeholder
    }

    // MARK: helpers

    /// Music note icon used as artwork on the lock screen.
    private static func makeArtwork() -> MPMediaItemArtwork {
        let size = CGSize(width: 600, height: 600)
        let image = UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor.darkGray.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let cfg = UIImage.SymbolConfiguration(pointSize: 260, weight: .regular)
            if let sym = UIImage(systemName: "music.note", withConfiguration: cfg)?
                .withTintColor(.white, renderingMode: .alwaysOriginal) {
                let s = sym.size
                sym.draw(in: CGRect(x: (size.width - s.width) / 2, y: (size.height - s.height) / 2,
                                    width: s.width, height: s.height))
            }
        }
        return MPMediaItemArtwork(boundsSize: size) { _ in image }
    }

    /// One second of silent 8 kHz mono 16-bit PCM, as an in-memory WAV file.
    private static func silentWAV(seconds: Int = 1, sampleRate: Int = 8000) -> Data {
        let dataSize = seconds * sampleRate * 2
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(Data("RIFF".utf8)); u32(UInt32(36 + dataSize))
        d.append(Data("WAVE".utf8))
        d.append(Data("fmt ".utf8)); u32(16); u16(1); u16(1)
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        d.append(Data("data".utf8)); u32(UInt32(dataSize))
        d.append(Data(count: dataSize))
        return d
    }
}
