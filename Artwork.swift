import CryptoKit
import Foundation
import ImageIO
import UIKit

// MARK: - Where a cover came from

enum ArtSource {
    case folder      // MPD "albumart": cover.jpg / cover.png next to the music (shared by the whole folder)
    case embedded    // MPD "readpicture": a picture stored inside the audio file (belongs to that file)
}

// MARK: - Fetching (its own MPD connection)

/// Loads covers over a dedicated MPD connection so big image downloads never hold up
/// play / pause / seek commands.
actor ArtService {
    private let client = MPDClient()
    private var host = ""
    private var port: UInt16 = 6600
    private var password = ""
    private var connected = false
    private var missing: Set<String> = []        // songs already known to have no art (this session)

    func configure(host: String, port: UInt16, password: String) async {
        self.host = host
        self.port = port
        self.password = password
        missing.removeAll()
        connected = false
        await client.disconnect()
    }

    func disconnect() async {
        connected = false
        await client.disconnect()
    }

    /// Looks for folder art first, then art embedded in the file. Returns raw image bytes.
    func fetch(uri: String) async -> (data: Data, source: ArtSource)? {
        guard !host.isEmpty, !missing.contains(uri) else { return nil }
        // Two attempts: MPD closes idle connections, so the first try may hit a dead socket.
        for attempt in 0..<2 {
            do {
                try await ensureConnected()
                if let data = try await client.albumArt(uri) { return (data, .folder) }
                if let data = try await client.embeddedArt(uri) { return (data, .embedded) }
                missing.insert(uri)
                return nil
            } catch {
                connected = false
                await client.disconnect()
                if attempt == 1 || Task.isCancelled { return nil }
            }
        }
        return nil
    }

    private func ensureConnected() async throws {
        if connected { return }
        try await client.connect(host: host, port: port, password: password)
        await client.setBinaryLimit(262_144)      // bigger pieces = far fewer round trips per cover
        connected = true
    }
}

// MARK: - Cache (memory + disk)

/// Keeps decoded covers in memory and a downsized copy of each on disk (Caches folder).
final class ArtCache: @unchecked Sendable {
    static let shared = ArtCache()

    private let memory = NSCache<NSString, UIImage>()
    private let directory: URL
    private let fm = FileManager.default
    private let ioQueue = DispatchQueue(label: "ArtCache.io")
    private let maxBytes = 150 * 1024 * 1024
    private var writesSinceTrim = 0

    init() {
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        directory = base.appendingPathComponent("AlbumArt", isDirectory: true)
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        memory.countLimit = 60
    }

    func memoryImage(_ key: String) -> UIImage? {
        memory.object(forKey: key as NSString)
    }

    func diskImage(_ key: String) async -> UIImage? {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                let url = self.fileURL(key)
                guard let data = try? Data(contentsOf: url), let image = UIImage(data: data) else {
                    continuation.resume(returning: nil)
                    return
                }
                try? self.fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)  // recently used
                self.memory.setObject(image, forKey: key as NSString)
                continuation.resume(returning: image)
            }
        }
    }

    func store(_ image: UIImage, data: Data, key: String) {
        memory.setObject(image, forKey: key as NSString)
        let url = fileURL(key)
        ioQueue.async {
            try? data.write(to: url, options: .atomic)
            self.writesSinceTrim += 1
            if self.writesSinceTrim >= 20 {
                self.writesSinceTrim = 0
                self.trim()
            }
        }
    }

    /// Deletes every saved cover (memory and disk).
    func clear() {
        memory.removeAllObjects()
        ioQueue.async {
            let files = (try? self.fm.contentsOfDirectory(at: self.directory, includingPropertiesForKeys: nil)) ?? []
            for file in files { try? self.fm.removeItem(at: file) }
        }
    }

    // MARK: helpers

    private func fileURL(_ key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest)
    }

    /// Keeps the folder under the size limit by deleting the least recently used covers.
    private func trim() {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        var entries: [(url: URL, size: Int, date: Date)] = files.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.size }
        guard total > maxBytes else { return }
        entries.sort { $0.date < $1.date }
        for entry in entries where total > maxBytes * 3 / 4 {
            try? fm.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    /// Turns raw image bytes into an image no bigger than `maxPixels`, plus the bytes to save.
    /// Big covers (some are several MB) are shrunk so they don't waste memory or disk.
    static func decode(_ data: Data, maxPixels: Int = 1000) -> (image: UIImage, data: Data)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }

        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let w = props[kCGImagePropertyPixelWidth] as? Int,
           let h = props[kCGImagePropertyPixelHeight] as? Int,
           max(w, h) <= maxPixels,
           let image = UIImage(data: data) {
            return (image, data)                           // already small: keep as is
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let image = UIImage(cgImage: cg)
        guard let jpeg = image.jpegData(compressionQuality: 0.85) else { return nil }
        return (image, jpeg)
    }
}
