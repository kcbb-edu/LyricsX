// LyricsXBridge — 不属于 LyricsX 原本的代码，见 docs/design.md。
//
// 香港区 Apple Music 常把中文歌名 / 歌手显示成英文（例如 "Sunny Day" / "Jay Chou"），
// 歌词网站用英文名搜不到。这里用 iTunes Search API 在香港区查同一首歌，拿回中文名（晴天 / 周杰倫）。

import Foundation

public struct ResolvedTrackName: Codable, Sendable, Equatable {
    public var title: String
    public var artist: String
    public var album: String?

    public init(title: String, artist: String, album: String? = nil) {
        self.title = title
        self.artist = artist
        self.album = album
    }
}

public actor TrackNameResolver {
    public static let shared = TrackNameResolver()

    public static let enabledKey = "LyricsXBridgeNameResolverEnabled"

    /// 中文名修正开关（默认开启），在「歌词屏幕」设定页里切换
    public nonisolated var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.enabledKey) }
    }

    /// 清除记住的歌名（包括查不到的记录）
    public nonisolated func clearCache() {
        cache.removeAll()
    }

    /// iTunes 商店地区，香港区的结果是中文名
    public nonisolated let storefront = "hk"

    private struct CacheEntry: Codable {
        var result: ResolvedTrackName?
        var date: Date
    }

    /// 只缓存成功返回的空结果，网络或解码失败不写入
    private static let negativeCacheLifetime: TimeInterval = 5 * 60
    private let cache: Cache
    private var inFlight: [String: Task<ResolvedTrackName?, Error>] = [:]
    private let session: URLSession

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        session = URLSession(configuration: configuration)
        cache = Cache()
    }

    /// 只查缓存（同步），给手动搜索窗口预填用。返回 nil 表示没有中文名可用。
    public nonisolated func cachedName(title: String, artist: String, album: String?, duration: TimeInterval, catalogID: Int? = nil) -> ResolvedTrackName? {
        guard isEnabled else { return nil }
        return cache.get(Self.cacheKey(title: title, artist: artist, album: album, duration: duration, catalogID: catalogID))?.result
    }

    /// 查中文名。返回 nil 表示不需要改名、查不到或出错 —— 这时照原本名字搜歌词即可。
    public func resolve(title: String, artist: String, album: String?, duration: TimeInterval, catalogID: Int? = nil) async -> ResolvedTrackName? {
        guard isEnabled, !title.isEmpty, !artist.isEmpty, duration.isFinite, duration > 0 else { return nil }
        // 歌名和歌手都已经有中日韩文字，不用处理
        if Self.containsCJK(BridgeRecording.searchTitle(title)), Self.containsCJK(artist) { return nil }

        let key = Self.cacheKey(title: title, artist: artist, album: album, duration: duration, catalogID: catalogID)
        if let entry = cache.get(key) {
            if entry.result != nil || Date().timeIntervalSince(entry.date) < Self.negativeCacheLifetime {
                return entry.result
            }
        }
        if let task = inFlight[key] {
            return try? await task.value
        }

        let track = BridgeRecording(title: title, artist: artist, album: album, duration: duration, catalogID: catalogID)
        let task = Task { try await self.lookup(track) }
        inFlight[key] = task
        defer { inFlight[key] = nil }
        do {
            let result = try await task.value
            if !Task.isCancelled {
                cache.set(key, CacheEntry(result: result, date: Date()))
            }
            return result
        } catch {
            return nil
        }
    }

    private struct SearchResponse: Decodable {
        var results: [BridgeRecording.Item]
    }

    private func search(_ term: String, entity: String, limit: Int) async throws -> [BridgeRecording.Item] {
        var parts = URLComponents(string: "https://itunes.apple.com/search")!
        parts.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "country", value: storefront),
            URLQueryItem(name: "entity", value: entity),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        guard let url = parts.url else { throw URLError(.badURL) }
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(SearchResponse.self, from: data).results
    }

    // Artwork and name resolution can start at the same time. Only share the
    // public response, never the decision to accept a name or a particular cover.
    private var pending: [String: Task<[BridgeRecording.Item], Error>] = [:]
    private var last: (term: String, date: Date, items: [BridgeRecording.Item])?

    func songs(_ term: String) async throws -> [BridgeRecording.Item] {
        if let last, last.term == term, Date().timeIntervalSince(last.date) < 30 { return last.items }
        if let task = pending[term] { return try await task.value }
        let task = Task { try await search(term, entity: "song", limit: 10) }
        pending[term] = task
        defer { pending[term] = nil }
        let items = try await task.value
        last = (term, Date(), items)
        return items
    }

    private func lookup(_ track: BridgeRecording) async throws -> ResolvedTrackName? {
        let bare = BridgeRecording.searchTitle(track.title)
        let rows = try await songs("\(bare) \(track.artist)")
        var candidate = track.match(rows)
        if candidate == nil, bare != track.title {
            candidate = track.match(try await songs("\(track.title) \(track.artist)"))
        }
        guard let match = candidate else { return nil }
        if let id = match.verify {
            let artists = try await search(track.artist, entity: "musicArtist", limit: 1)
            guard artists.first?.artistId == id else { return nil }
        }
        return match.name
    }

    private static func cacheKey(title: String, artist: String, album: String?, duration: TimeInterval, catalogID: Int? = nil) -> String {
        // Separate the old nearest-duration cache, including incorrect positive entries.
        ["v3", title, artist, album ?? "", String((duration * 10).rounded()), catalogID.map(String.init) ?? ""].joined(separator: "\u{1F}")
    }

    /// 有没有中日韩文字（汉字、假名、韩文）
    public static func containsCJK(_ string: String) -> Bool {
        string.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3040...0x30FF, // 假名
                 0x3400...0x4DBF, // 汉字扩展 A
                 0x4E00...0x9FFF, // 汉字
                 0xAC00...0xD7AF, // 韩文
                 0xF900...0xFAFF, // 兼容汉字
                 0x20000...0x2FA1F: // 汉字扩展 B 以后
                return true
            default:
                return false
            }
        }
    }

    // MARK: - 磁盘缓存

    /// 存在 ~/Library/Application Support/<bundle id>/LyricsXBridge/name-cache.json
    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: CacheEntry] = [:]
        private let fileURL: URL?

        init() {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            let bundleID = Bundle.main.bundleIdentifier ?? "LyricsX"
            let directory = base?.appendingPathComponent(bundleID).appendingPathComponent("LyricsXBridge")
            if let directory {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            fileURL = directory?.appendingPathComponent("name-cache.json")
            if let fileURL, let data = try? Data(contentsOf: fileURL) {
                entries = (try? JSONDecoder().decode([String: CacheEntry].self, from: data)) ?? [:]
            }
        }

        func removeAll() {
            lock.lock()
            entries.removeAll()
            lock.unlock()
            if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
        }

        func get(_ key: String) -> CacheEntry? {
            lock.lock()
            defer { lock.unlock() }
            return entries[key]
        }

        func set(_ key: String, _ entry: CacheEntry) {
            lock.lock()
            entries[key] = entry
            let data = try? JSONEncoder().encode(entries)
            lock.unlock()
            if let fileURL, let data {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }
}
