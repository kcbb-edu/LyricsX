// LyricsXBridge — the app installs this only for Apple Music with Route B enabled.
import Foundation
import LyricsKit
import MusicKit

public struct BridgeAppleRecovery: LyricsSearchRequestPlugin {
    public init() {}

    public func additionalRequests(for request: LyricsSearchRequest) async -> [LyricsSearchRequest] {
        let upstream = AppleMusicNameRecoveryPlugin()
        guard let title = request.userInfo["LyricsXBridgeTitle"] else {
            return await upstream.additionalRequests(for: request)
        }
        // Run recovery once, alongside the original query. Never prompt for access.
        guard request.origin == .original, MusicAuthorization.currentStatus == .authorized,
              case let .info(_, artist) = request.searchTerm else { return [] }
        let track = BridgeRecording(title: title, artist: artist, album: request.userInfo["LyricsXBridgeAlbum"],
                                    duration: request.duration)
        let catalog = AppleMusicCatalog()
        do {
            var source = request
            let idKey = AppleMusicNameRecoveryPlugin.adamIDUserInfoKey
            if source.userInfo[idKey] == nil {
                let country = try await catalog.storefront()
                let term = BridgeRecording.searchTitle(title) + " " + artist
                let songs = try await catalog.search(term: term, storefront: country)
                let candidates = songs.compactMap { song -> BridgeRecording.Item? in
                    guard let id = Int(song.id), song.isrc?.isEmpty == false else { return nil }
                    return .init(trackName: song.name, artistName: song.artistName, trackId: id,
                                 collectionName: song.albumName, trackTimeMillis: song.durationInMillis.map(Double.init))
                }
                guard let id = track.uniqueSongID(candidates) else { return [] }
                source.userInfo[idKey] = String(id)
            }
            try Task.checkCancellation()
            // LyricsKit resolves the verified catalog ID to ISRC and looks up native names.
            return await upstream.additionalRequests(for: source).filter { candidate in
                guard case let .info(name, singer) = candidate.searchTerm else { return false }
                return track.compatibleAlias(title: name, artist: singer)
            }
        } catch {
            return []
        }
    }
}
