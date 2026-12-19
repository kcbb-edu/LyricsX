// LyricsXBridge — LyricsKit's Kugou token drops the search row's title/album,
// and its KRC reader takes only the first candidate. Keep the upstream decoder.
import Foundation
import LyricsKit

public struct BridgeKugou: LyricsProvider {
    public init() {}
    public var isAuthorized: Bool { true }

    public func lyrics(for request: LyricsSearchRequest) -> AsyncThrowingStream<Lyrics, Error> {
        guard case let .info(title, artist) = request.searchTerm,
              let originalTitle = request.userInfo["LyricsXBridgeTitle"], request.duration >= 0 else {
            return LyricsProviders.Service.kugou.create().lyrics(for: request)
        }
        let recording = BridgeRecording(title: originalTitle, artist: artist,
                                        album: request.userInfo["LyricsXBridgeAlbum"], duration: request.duration)
        let client = Client(recording: recording, title: title)
        let provider = LyricsProviders.Service.kugou.create(httpClient: client)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    repeat {
                        try Task.checkCancellation()
                        for try await lyric in provider.lyrics(for: request) {
                            try Task.checkCancellation()
                            guard let length = lyric.length, length.isFinite, length > 0, length <= 3600,
                                  !lyric.lines.isEmpty, lyric.lines.allSatisfy({ line in
                                let start = line.position - lyric.timeDelay
                                let span = line.attachments.timetag?.duration ?? 0
                                return recording.validSegment(start: start, span: span, length: length)
                            }) else { continue }
                            continuation.yield(lyric)
                            continuation.finish()
                            return
                        }
                    } while await client.advance()
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // Per search only. A second KRC reuses both metadata responses.
    private actor Client: HTTPClient {
        typealias Response = (Data, HTTPURLResponse)
        let recording: BridgeRecording
        let title: String
        var song: Response?
        var alternative: Response?
        var retry = false
        var songLength: Double?

        init(recording: BridgeRecording, title: String) {
            self.recording = recording
            self.title = title
        }

        func advance() -> Bool {
            guard !retry, alternative != nil else { return false }
            retry = true
            return true
        }

        func data(for request: URLRequest) async throws -> Response {
            let host = request.url?.host
            if host == "mobilecdn.kugou.com", let song { return song }
            if host == "krcs.kugou.com", retry, let alternative { return alternative }
            let response = try await URLSessionHTTPClient.shared.data(for: request)
            guard host == "mobilecdn.kugou.com" || host == "krcs.kugou.com" else { return response }
            guard var body = try JSONSerialization.jsonObject(with: response.0) as? [String: Any] else {
                throw URLError(.cannotParseResponse)
            }
            let alias = ResolvedTrackName(title: title, artist: recording.artist)
            if host == "mobilecdn.kugou.com" {
                guard var data = body["data"] as? [String: Any], let rows = data["info"] as? [[String: Any]] else {
                    throw URLError(.cannotParseResponse)
                }
                // Select before the KRC endpoint strips “Live” or “解說版”.
                let best = rows.compactMap { row -> (Double, [String: Any])? in
                    guard let length = row["duration"] as? Double else { return nil }
                    let rank = recording.lyricRank(title: row["songname"] as? String, artist: row["singername"] as? String,
                                                  album: row["album_name"] as? String, length: length,
                                                  resolved: alias)
                    return rank.map { ($0, row) }
                }.min { $0.0 < $1.0 }
                songLength = best?.1["duration"] as? Double
                data["info"] = best.map { [$0.1] } ?? []
                body["data"] = data
                let filtered = (try JSONSerialization.data(withJSONObject: body), response.1)
                song = filtered
                return filtered
            }
            let rows = body["candidates"] as? [[String: Any]] ?? []
            let matches = rows.compactMap { row -> (Double, [String: Any])? in
                guard let ms = row["duration"] as? Double, let songLength, abs(songLength - ms / 1000) <= 3 else { return nil }
                let rank = recording.lyricRank(title: row["song"] as? String, artist: row["singer"] as? String,
                                              album: nil, length: ms / 1000, resolved: alias)
                return rank.map { ($0, row) }
            }.sorted { $0.0 < $1.0 }.map { $0.1 }
            if matches.count > 1 {
                body["candidates"] = [matches[1]]
                alternative = (try JSONSerialization.data(withJSONObject: body), response.1)
            }
            body["candidates"] = Array(matches.prefix(1))
            return (try JSONSerialization.data(withJSONObject: body), response.1)
        }
    }
}
