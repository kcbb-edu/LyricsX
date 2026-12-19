// LyricsXBridge — keep the unmodified recording separate from provider search terms.
import Foundation

public struct BridgeRecording: Sendable {
    public let title: String
    public let artist: String
    public let album: String
    public let duration: TimeInterval

    public init(title: String, artist: String, album: String?, duration: TimeInterval) {
        self.title = title
        self.artist = artist
        self.album = album ?? ""
        self.duration = duration
    }

    struct Item: Decodable, Sendable {
        var kind: String?
        var trackName: String?
        var artistName: String?
        var artistId: Int?
        var collectionName: String?
        var trackTimeMillis: Double?
    }

    private static func simplified(_ text: String) -> String {
        text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text
    }

    static func key(_ text: String) -> String {
        simplified(text.precomposedStringWithCompatibilityMapping).lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func albumKey(_ text: String) -> String {
        key(text.replacingOccurrences(of: #"(?i)\s+-\s+(Single|EP)$"#, with: "", options: .regularExpression))
    }

    private static let markers = [
        "live|现场|演唱会", "instrumental|karaoke|伴奏|纯音乐|off vocal", "piano version|piano cover|piano ver|钢琴版|钢琴演奏版",
        "remix|混音", "acoustic|不插电", "demo|样本", "radio edit|sped up|slowed|加速|慢速", "解说版|commentary", "翻唱|cover version"
    ].map { try! NSRegularExpression(pattern: "(?<![a-z])(" + $0 + ")(?![a-z])") }

    private static func versions(_ text: String) -> [Int] {
        let text = simplified(text).lowercased()
        let range = NSRange(text.startIndex..., in: text)
        return markers.indices.filter { markers[$0].firstMatch(in: text, range: range) != nil }
    }

    private func eligible(_ item: Item) -> Bool {
        guard duration > 0, item.kind ?? "song" == "song",
              let name = item.trackName, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let singer = item.artistName, !singer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let ms = item.trackTimeMillis, abs(ms / 1000 - duration) <= 3 else { return false }
        return Self.versions(name + " " + (item.collectionName ?? "")) == Self.versions(title + " " + album)
    }

    func match(_ rows: [Item]) -> (name: ResolvedTrackName, verify: Int?)? {
        let sourceTitle = Self.key(title), sourceArtist = Self.key(artist), sourceAlbum = Self.albumKey(album)
        guard !sourceTitle.isEmpty, !sourceArtist.isEmpty else { return nil }
        let candidates = rows.filter { row in
            guard eligible(row), let name = row.trackName, let singer = row.artistName else { return false }
            return (TrackNameResolver.containsCJK(name) || TrackNameResolver.containsCJK(singer))
                && (!TrackNameResolver.containsCJK(title) || Self.key(name) == sourceTitle)
                && (!TrackNameResolver.containsCJK(artist) || Self.key(singer) == sourceArtist)
        }
        let exact = candidates.filter { !sourceAlbum.isEmpty && Self.albumKey($0.collectionName ?? "") == sourceAlbum }
        let pool = exact.isEmpty ? candidates : exact
        guard let row = pool.first, let name = row.trackName, let singer = row.artistName else { return nil }
        let t = Self.key(name), a = Self.key(singer)
        let times = pool.compactMap(\.trackTimeMillis)
        let ids = Set(pool.compactMap(\.artistId).filter { $0 > 0 })
        guard t != sourceTitle || a != sourceArtist, ids.count <= 1,
              let hi = times.max(), let lo = times.min(), hi - lo <= 1000,
              pool.allSatisfy({ Self.key($0.trackName ?? "") == t && Self.key($0.artistName ?? "") == a }) else { return nil }
        let albums = Set(pool.map { Self.key($0.collectionName ?? "") })
        var verify: Int?
        if exact.isEmpty, t != sourceTitle, a != sourceArtist {
            guard let id = ids.first else { return nil }
            if albums.subtracting([""]).count < 2 { verify = id }
        }
        return (ResolvedTrackName(title: name, artist: singer, album: albums.count == 1 ? row.collectionName : nil), verify)
    }

    // Search aliases are disposable. They must never replace the local file key.
    public func queries(resolved: ResolvedTrackName?, originalTitle: String) -> [(title: String, artist: String)] {
        var terms = [(originalTitle, artist)]
        if let resolved { terms.insert((resolved.title, resolved.artist), at: 0) }
        let first = terms[0]
        if terms.count > 1, terms[0] == terms[1] { terms.removeFirst() }
        for transform in ["Traditional-Simplified", "Simplified-Traditional"] where terms.count < 3 {
            let conversion = StringTransform(transform)
            let pair = (first.0.applyingTransform(conversion, reverse: false) ?? first.0,
                        first.1.applyingTransform(conversion, reverse: false) ?? first.1)
            if !terms.contains(where: { $0 == pair }) { terms.append(pair) }
        }
        return terms
    }

    func validSegment(start: Double, span: Double) -> Bool {
        start >= 0 && span >= 0 && start + span <= duration + 10
    }

    public func accepts(title name: String?, artist singer: String?, album release: String?, length: Double?,
                        resolved: ResolvedTrackName?) -> Bool {
        guard let name, let singer, let length, length > 0, abs(duration - length) <= 3,
              Self.versions(name + " " + (release ?? "")) == Self.versions(title + " " + album) else { return false }
        let t = Self.key(name), a = Self.key(singer)
        guard Self.key(title) == t || resolved.map({ Self.key($0.title) == t }) == true else { return false }
        if Self.key(artist) == a || resolved.map({ Self.key($0.artist) == a }) == true { return true }
        let credits = artist.components(separatedBy: " & ")
        return credits.count > 1 && !credits[1].isEmpty && Self.key(credits[0]) == a
            && abs(duration - length) <= 1 && !Self.albumKey(album).isEmpty
            && Self.albumKey(album) == Self.albumKey(release ?? "")
    }
}
