// LyricsXBridge — keep the unmodified recording separate from provider search terms.
import Foundation

public struct BridgeRecording: Sendable {
    public let title: String
    public let artist: String
    public let album: String
    public let duration: TimeInterval
    public let catalogID: Int?

    public init(title: String, artist: String, album: String?, duration: TimeInterval, catalogID: Int? = nil) {
        self.title = title
        self.artist = artist
        self.album = album ?? ""
        self.duration = duration
        self.catalogID = catalogID
    }

    struct Item: Decodable, Sendable {
        var kind: String?
        var trackName: String?
        var artistName: String?
        var artistId: Int?
        var trackId: Int?
        var artworkUrl100: String?
        var collectionName: String?
        var trackTimeMillis: Double?
    }

    private static func simplified(_ text: String) -> String {
        text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text
    }

    static func key(_ text: String) -> String {
        simplified(text.precomposedStringWithCompatibilityMapping).lowercased().filter { $0.isLetter || $0.isNumber }
    }

    // Never interpret a local persistentID, a playlist or an album ID as a song.
    public static func appleSongID(_ url: URL?) -> Int? {
        guard let url, url.absoluteString.hasPrefix("https://music.apple.com/"),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.percentEncodedPath.range(of: #"^/[a-zA-Z]{2}/(song|album)/(?:[^/]+/)?[1-9][0-9]{0,18}/?$"#,
                                              options: .regularExpression) != nil else { return nil }
        let ids = (parts.queryItems ?? []).filter { $0.name == "i" }
        if url.pathComponents[2] == "song" {
            guard ids.isEmpty || (ids.count == 1 && ids[0].value == url.lastPathComponent) else { return nil }
            return Int(url.lastPathComponent)
        }
        guard ids.count == 1, let id = ids[0].value,
              id.range(of: #"^[1-9][0-9]{0,18}$"#, options: .regularExpression) != nil else { return nil }
        return Int(id)
    }

    // A bracket can be part of the title. Only drop a complete promotional suffix.
    public static func searchTitle(_ title: String) -> String {
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let end = text.last, let open = [")": "(", "）": "（", "]": "[", "】": "【"][String(end)],
              let split = text.dropLast().lastIndex(of: Character(open)) else { return title }
        let base = text[..<split].trimmingCharacters(in: .whitespaces)
        let note = text[text.index(after: split)...].dropLast().trimmingCharacters(in: .whitespaces)
        let pattern = #"(?i)^(?:(?:电影|电视剧|剧集|动画|动漫|影集|网剧|电视|广告|《|「|【).*?(?:主题曲|主题歌|片头曲|片尾曲|插曲|宣传曲)|from\s+(?:the\s+motion\s+picture\s+)?(?:"[^"]+"|“[^”]+”|‘[^’]+’|'[^']+'))$"#
        let normalized = simplified(note)
        guard !base.isEmpty, normalized.range(of: pattern, options: .regularExpression) != nil,
              versions(note).isEmpty, normalized.range(of: #"(?i)feat\b|featuring\b|\bft\b|合唱|对唱"#,
                                                     options: .regularExpression) == nil else { return title }
        return base
    }

    static func titleKey(_ text: String) -> String { key(searchTitle(text)) }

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

    func eligible(_ item: Item) -> Bool {
        guard duration > 0, item.kind ?? "song" == "song",
              let name = item.trackName, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let singer = item.artistName, !singer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let ms = item.trackTimeMillis, abs(ms / 1000 - duration) <= 3 else { return false }
        return Self.versions(name + " " + (item.collectionName ?? "")) == Self.versions(title + " " + album)
    }

    // The storefront search has no trustworthy identity unless the original
    // credits and version agree. Never pick an ISRC by nearest duration.
    func uniqueSongID(_ items: [Item]) -> Int? {
        let songs = items.filter {
            eligible($0) && Self.titleKey($0.trackName ?? "") == Self.titleKey(title)
                && Self.key($0.artistName ?? "") == Self.key(artist)
        }
        let exact = songs.filter { !album.isEmpty && Self.albumKey($0.collectionName ?? "") == Self.albumKey(album) }
        let ids = Set((exact.isEmpty ? songs : exact).compactMap(\.trackId).filter { $0 > 0 })
        return ids.count == 1 ? ids.first : nil
    }

    func compatibleAlias(title name: String, artist singer: String) -> Bool {
        let bare = Self.searchTitle(title)
        return !name.isEmpty && !singer.isEmpty && Self.versions(name) == Self.versions(title)
            && (!TrackNameResolver.containsCJK(bare) || Self.titleKey(name) == Self.titleKey(bare))
            && (!TrackNameResolver.containsCJK(artist) || Self.key(singer) == Self.key(artist))
    }

    func coverURL(_ rows: [Item], resolved: ResolvedTrackName? = nil) -> URL? {
        let identified = rows.filter { catalogID != nil && $0.trackId == catalogID }
        let urls = Set((identified.isEmpty ? rows : identified).filter { item in
            guard eligible(item) else { return false }
            let sameTitle = Self.titleKey(item.trackName ?? "") == Self.titleKey(title)
            let sameArtist = Self.key(item.artistName ?? "") == Self.key(artist)
            if !identified.isEmpty {
                return (!TrackNameResolver.containsCJK(Self.searchTitle(title)) || sameTitle)
                    && (!TrackNameResolver.containsCJK(artist) || sameArtist)
            }
            let release = Self.albumKey(item.collectionName ?? "")
            if sameTitle && sameArtist { return album.isEmpty || release == Self.albumKey(album) }
            guard let resolved, let localizedAlbum = resolved.album, !localizedAlbum.isEmpty else { return false }
            return release == Self.albumKey(localizedAlbum) && Self.titleKey(item.trackName ?? "") == Self.titleKey(resolved.title)
                && Self.key(item.artistName ?? "") == Self.key(resolved.artist)
        }.compactMap(\.artworkUrl100))
        guard urls.count == 1, let value = urls.first, let url = URL(string: value), url.scheme == "https",
              url.host?.hasSuffix(".mzstatic.com") == true else { return nil }
        return URL(string: value.replacingOccurrences(of: "100x100", with: "600x600"))
    }

    func match(_ rows: [Item]) -> (name: ResolvedTrackName, verify: Int?)? {
        let bare = Self.searchTitle(title)
        let sourceTitle = Self.key(bare), sourceArtist = Self.key(artist), sourceAlbum = Self.albumKey(album)
        guard !sourceTitle.isEmpty, !sourceArtist.isEmpty else { return nil }
        let identified = rows.filter { catalogID != nil && $0.trackId == catalogID }
        let candidates = (identified.isEmpty ? rows : identified).filter { row in
            guard eligible(row), let name = row.trackName, let singer = row.artistName else { return false }
            return (TrackNameResolver.containsCJK(Self.searchTitle(name)) || TrackNameResolver.containsCJK(singer))
                && (!TrackNameResolver.containsCJK(bare) || Self.titleKey(name) == sourceTitle)
                && (!TrackNameResolver.containsCJK(artist) || Self.key(singer) == sourceArtist)
        }
        let exact = candidates.filter { !sourceAlbum.isEmpty && Self.albumKey($0.collectionName ?? "") == sourceAlbum }
        let pool = exact.isEmpty ? candidates : exact
        guard let row = pool.first, let name = row.trackName, let singer = row.artistName else { return nil }
        let t = Self.titleKey(name), a = Self.key(singer)
        let times = pool.compactMap(\.trackTimeMillis)
        let ids = Set(pool.compactMap(\.artistId).filter { $0 > 0 })
        guard t != sourceTitle || a != sourceArtist, ids.count <= 1,
              let hi = times.max(), let lo = times.min(), hi - lo <= 1000,
              pool.allSatisfy({ Self.titleKey($0.trackName ?? "") == t && Self.key($0.artistName ?? "") == a }) else { return nil }
        let albums = Set(pool.map { Self.key($0.collectionName ?? "") })
        var verify: Int?
        if identified.isEmpty, exact.isEmpty, t != sourceTitle, a != sourceArtist {
            guard let id = ids.first else { return nil }
            if albums.subtracting([""]).count < 2 { verify = id }
        }
        return (ResolvedTrackName(title: name, artist: singer, album: albums.count == 1 ? row.collectionName : nil), verify)
    }

    // Search aliases are disposable. They must never replace the local file key.
    public func queries(resolved: ResolvedTrackName?, originalTitle: String) -> [(title: String, artist: String)] {
        let bare = Self.searchTitle(title)
        var terms = [(bare == title ? originalTitle : bare, artist)]
        if bare != title { terms.append((title, artist)) }
        if let resolved { terms.insert((Self.searchTitle(resolved.title), resolved.artist), at: 0) }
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

    func validSegment(start: Double, span: Double, length: Double? = nil) -> Bool {
        start >= 0 && span >= 0 && start + span <= (length ?? duration) + 10
    }

    // A weaker lyric match must never authorize Apple aliases, artwork or a catalog ID.
    public func lyricRank(title name: String?, artist singer: String?, album release: String?,
                          length: Double?, resolved: ResolvedTrackName?) -> Double? {
        guard let name, let singer, duration.isFinite, duration >= 0, duration <= 3600 else { return nil }
        // QQMusic may omit the length tag. Only consider it after timed candidates.
        if let length, !length.isFinite || length <= 0 || length > 3600 { return nil }
        if accepts(title: name, artist: singer, album: release, length: length, resolved: resolved) { return 0 }
        let delta = length.map { abs(duration - $0) }
        if let delta, duration > 0, delta > 15 { return nil }
        guard Self.versions(name + " " + (release ?? "")) == Self.versions(title + " " + album) else { return nil }
        let t = Self.titleKey(name), a = Self.key(singer)
        guard !t.isEmpty, !a.isEmpty,
              Self.titleKey(title) == t || resolved.map({ Self.titleKey($0.title) == t }) == true,
              Self.key(artist) == a || resolved.map({ Self.key($0.artist) == a }) == true else { return nil }
        guard let delta else { return duration > 0 ? 16 : nil }
        if duration > 0 { return delta }
        let albumKey = Self.albumKey(album)
        return !albumKey.isEmpty && albumKey == Self.albumKey(release ?? "") ? 1 : 2
    }

    public func accepts(title name: String?, artist singer: String?, album release: String?, length: Double?,
                        resolved: ResolvedTrackName?) -> Bool {
        guard let name, let singer, let length, length > 0, abs(duration - length) <= 3,
              Self.versions(name + " " + (release ?? "")) == Self.versions(title + " " + album) else { return false }
        let t = Self.titleKey(name), a = Self.key(singer)
        guard Self.titleKey(title) == t || resolved.map({ Self.titleKey($0.title) == t }) == true else { return false }
        if Self.key(artist) == a || resolved.map({ Self.key($0.artist) == a }) == true { return true }
        let credits = artist.components(separatedBy: " & ")
        return credits.count > 1 && !credits[1].isEmpty && Self.key(credits[0]) == a
            && abs(duration - length) <= 1 && !Self.albumKey(album).isEmpty
            && Self.albumKey(album) == Self.albumKey(release ?? "")
    }
}
