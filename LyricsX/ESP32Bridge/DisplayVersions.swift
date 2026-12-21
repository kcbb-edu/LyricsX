// LyricsXBridge — compare only with the release list bundled before signing.
import Foundation

enum DisplayVersions {
    static let releases = Bundle.main.object(forInfoDictionaryKey: "LXDisplayVersions") as? [String: String] ?? [:]

    static var mac: String? {
        guard let core = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let revision = Bundle.main.object(forInfoDictionaryKey: "LXBridgeRevision") as? String else { return nil }
        return "\(core)-esp32.\(revision)"
    }

    static func firmware(_ version: String?) -> String {
        let key = version?.hasSuffix("-bath") == true ? "bathroom" : "firmware"
        return status(version, latest: releases[key])
    }

    static func status(_ version: String?, latest: String?) -> String {
        let pattern = #/[0-9]+\.[0-9]+\.[0-9]+(?:(-bath)|(-esp32\.)[0-9]+)?/#
        guard let version, let latest,
              let current = version.wholeMatch(of: pattern),
              let target = latest.wholeMatch(of: pattern),
              current.1 == target.1, current.2 == target.2 else { return "無法確認" }
        switch version.compare(latest, options: .numeric) {
        case .orderedSame: return "已是隨附最新版"
        case .orderedAscending: return "有更新 · \(latest)"
        case .orderedDescending: return "較隨附版本新"
        }
    }
}
