import Foundation

// MARK: - Search hits

struct ArtistHit: Identifiable, Hashable {
    let name: String
    let tag: String                      // "Artist" or "AlbumArtist": the tag to filter on
    var id: String { "\(tag)|\(name)" }
    var filters: [TagFilter] { [TagFilter(tag: tag, value: name)] }
}

struct AlbumHit: Identifiable, Hashable {
    let album: String
    let albumArtist: String?             // tells apart albums that share a title
    let artist: String?                  // shown under the album title
    var id: String { "\(albumArtist ?? "")|\(album)" }
    var filters: [TagFilter] {
        [TagFilter(tag: "Album", value: album)]
            + (albumArtist.map { [TagFilter(tag: "AlbumArtist", value: $0)] } ?? [])
    }
}

/// Search results split into artists, albums and individual tracks.
struct SearchResults {
    var artists: [ArtistHit] = []
    var albums: [AlbumHit] = []
    var tracks: [MPDSong] = []
    var hiddenTracks = 0                 // matches beyond the display limit

    var isEmpty: Bool { artists.isEmpty && albums.isEmpty && tracks.isEmpty }

    /// Sorts the songs MPD returned for `search any <term>` into groups:
    /// - artists: artist / album-artist names containing the term
    /// - albums: album titles containing the term
    /// - tracks: songs whose title contains the term
    static func group(_ songs: [MPDSong], term: String, trackLimit: Int = 200) -> SearchResults {
        var artistMap: [String: ArtistHit] = [:]     // keyed by lowercased name
        var albumMap: [String: AlbumHit] = [:]
        var tracks: [MPDSong] = []

        for song in songs {
            for name in song.artistList where contains(name, term) {
                artistMap[name.lowercased()] = ArtistHit(name: name, tag: "Artist")   // Artist tag wins
            }
            if let aa = song.albumArtist, contains(aa, term), artistMap[aa.lowercased()] == nil {
                artistMap[aa.lowercased()] = ArtistHit(name: aa, tag: "AlbumArtist")
            }
            if let album = song.album, contains(album, term) {
                let hit = AlbumHit(album: album, albumArtist: song.albumArtist,
                                   artist: song.albumArtist ?? song.artist)
                if albumMap[hit.id] == nil { albumMap[hit.id] = hit }
            }
            if contains(song.displayTitle, term) { tracks.append(song) }
        }

        var out = SearchResults()
        // Names that start with the search term come first, then alphabetical.
        out.artists = artistMap.values.sorted {
            (rank($0.name, term), $0.name.lowercased()) < (rank($1.name, term), $1.name.lowercased())
        }
        out.albums = albumMap.values.sorted {
            (rank($0.album, term), $0.album.lowercased()) < (rank($1.album, term), $1.album.lowercased())
        }
        let sorted = tracks.sorted {
            (rank($0.displayTitle, term), $0.displayTitle.lowercased())
                < (rank($1.displayTitle, term), $1.displayTitle.lowercased())
        }
        out.tracks = Array(sorted.prefix(trackLimit))
        out.hiddenTracks = max(0, sorted.count - trackLimit)
        return out
    }

    private static func contains(_ text: String?, _ term: String) -> Bool {
        guard let text else { return false }
        return text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    private static func rank(_ text: String, _ term: String) -> Int {
        text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) != nil ? 0 : 1
    }
}
