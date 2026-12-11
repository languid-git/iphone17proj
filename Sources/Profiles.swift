import Foundation

// MARK: - Model

struct ServerProfile: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var host: String
    var port: Int = 6600

    /// Keychain account for this profile's password (passwords never go in UserDefaults).
    var passwordAccount: String { "mpd-password-\(id.uuidString)" }
}

// MARK: - Store

@MainActor
final class ProfileStore: ObservableObject {
    @Published private(set) var profiles: [ServerProfile] = []
    @Published private(set) var selectedID: UUID?

    private let profilesKey = "serverProfiles"
    private let selectedKey = "selectedServerID"

    init() {
        load()
        migrateLegacySettings()
    }

    var selected: ServerProfile? { profiles.first { $0.id == selectedID } }

    func select(_ id: UUID?) {
        selectedID = id
        save()
    }

    /// Adds or updates a profile and stores its password in the Keychain.
    func upsert(_ profile: ServerProfile, password: String) {
        if let i = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[i] = profile
        } else {
            profiles.append(profile)
        }
        Keychain.set(password, for: profile.passwordAccount)
        if selectedID == nil { selectedID = profile.id }
        save()
    }

    func delete(at offsets: IndexSet) {
        for i in offsets { Keychain.set("", for: profiles[i].passwordAccount) }  // empty = delete
        profiles.remove(atOffsets: offsets)
        if !profiles.contains(where: { $0.id == selectedID }) { selectedID = profiles.first?.id }
        save()
    }

    // MARK: persistence

    private func load() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: profilesKey),
           let list = try? JSONDecoder().decode([ServerProfile].self, from: data) {
            profiles = list
        }
        if let s = d.string(forKey: selectedKey), let id = UUID(uuidString: s),
           profiles.contains(where: { $0.id == id }) {
            selectedID = id
        } else {
            selectedID = profiles.first?.id
        }
    }

    private func save() {
        let d = UserDefaults.standard
        if let data = try? JSONEncoder().encode(profiles) { d.set(data, forKey: profilesKey) }
        d.set(selectedID?.uuidString, forKey: selectedKey)
    }

    /// Carries over the single host/port/password from the previous version of the app.
    private func migrateLegacySettings() {
        guard profiles.isEmpty else { return }
        let d = UserDefaults.standard
        guard let host = d.string(forKey: "host"), !host.isEmpty else { return }
        let port = (d.object(forKey: "port") as? Int) ?? 6600
        let p = ServerProfile(name: host, host: host, port: port)
        Keychain.set(Keychain.get("mpd-password") ?? "", for: p.passwordAccount)
        Keychain.set("", for: "mpd-password")
        d.removeObject(forKey: "host")
        d.removeObject(forKey: "port")
        profiles = [p]
        selectedID = p.id
        save()
    }
}

// MARK: - Convenience

extension PlayerModel {
    func connect(to profile: ServerProfile) {
        connect(host: profile.host, port: profile.port,
                password: Keychain.get(profile.passwordAccount) ?? "")
    }
}
