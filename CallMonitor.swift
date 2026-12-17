import CallKit
import Foundation

/// Pauses MPD while a phone call is ringing or active, and optionally resumes afterwards.
///
/// Uses CXCallObserver, which needs no permission or entitlement. It sees cellular calls,
/// FaceTime and other apps' calls that integrate with CallKit. Calls from apps that don't
/// use CallKit are invisible to it.
///
/// Settings (UserDefaults, edited on the Settings tab):
///   pauseOnCall     - pause when a call starts ringing / dialing
///   resumeAfterCall - resume afterwards, but only if this monitor was what paused playback
@MainActor
final class CallMonitor: NSObject, CXCallObserverDelegate {
    private let observer = CXCallObserver()
    private weak var model: PlayerModel?
    private var activeCalls: Set<UUID> = []
    private var pausedByCall = false

    init(model: PlayerModel) {
        self.model = model
        UserDefaults.standard.register(defaults: ["pauseOnCall": true, "resumeAfterCall": true])
        super.init()
        // A call that was already going when the app launched: remember it, don't react to it.
        activeCalls = Set(observer.calls.filter { !$0.hasEnded }.map(\.uuid))
        observer.setDelegate(self, queue: .main)
    }

    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        let id = call.uuid
        let ended = call.hasEnded
        Task { @MainActor [weak self] in self?.handle(id: id, ended: ended) }
    }

    private func handle(id: UUID, ended: Bool) {
        let wasInCall = !activeCalls.isEmpty
        if ended { activeCalls.remove(id) } else { activeCalls.insert(id) }
        let inCall = !activeCalls.isEmpty

        if !wasInCall && inCall { callBegan() }
        else if wasInCall && !inCall { callEnded() }
    }

    private func callBegan() {
        guard UserDefaults.standard.bool(forKey: "pauseOnCall"),
              let model, model.connected, model.status.isPlaying else { return }
        pausedByCall = true
        model.pausePlayback()
    }

    private func callEnded() {
        defer { pausedByCall = false }
        guard pausedByCall,
              UserDefaults.standard.bool(forKey: "resumeAfterCall"),
              let model, model.connected else { return }
        model.resume()
    }
}
