import AVFoundation

/// Plays the MPD "httpd" output stream on this phone.
///
/// The stream is live, so it is only played while MPD is playing: pausing MPD stops it at once
/// (otherwise the few seconds already buffered would keep playing), and resuming reconnects.
/// Because this is real audio from the app, the iOS AirPlay button on the lock screen and in
/// Control Center can send it to AirPlay speakers.
@MainActor
final class LocalStream {
    private var player: AVPlayer?
    private var playingURL: URL?

    /// Starts, restarts or stops playback so it matches `url` (nil = should not be playing).
    func sync(url: URL?) {
        guard let url else { stop(); return }
        // Restart if the address changed, or the system paused us (phone call, route change).
        if let player, playingURL == url, player.timeControlStatus != .paused { return }
        stop()
        let item = AVPlayerItem(url: url)
        let p = AVPlayer(playerItem: item)
        p.automaticallyWaitsToMinimizeStalling = true
        p.play()
        player = p
        playingURL = url
    }

    func stop() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        playingURL = nil
    }
}
