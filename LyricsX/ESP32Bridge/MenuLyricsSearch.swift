import AppKit
import LyricsXFoundation
import MusicPlayer

/// LyricsXBridge：菜单栏菜单里的「其他歌詞」。
/// 打开菜单时搜索目前这首歌（同一首歌只搜一次），列出前几个结果；滑到一项会展开预览（目前播放位置附近的几句），
/// 点「使用這份歌詞」就换掉目前的歌词（跟「搜尋歌詞」视窗的「使用」一样）。不改 LyricsX 原本的搜索。
@MainActor
final class MenuLyricsSearch: NSObject {
    static let shared = MenuLyricsSearch()

    private static let maxResults = 6
    private static let previewBefore = 3, previewAfter = 9
    private static let previewWidth: CGFloat = 320

    private weak var menu: NSMenu?
    private var added: [NSMenuItem] = []
    private var trackID: String?
    private var results: [Lyrics] = []
    private var searching = false
    private var task: Task<Void, Never>?

    func attach(to menu: NSMenu) {
        self.menu = menu
        NotificationCenter.default.addObserver(self, selector: #selector(menuDidOpen),
                                               name: NSMenu.didBeginTrackingNotification, object: menu)
    }

    @objc private func menuDidOpen() {
        let track = selectedPlayer.currentTrack
        if track?.id != trackID {
            task?.cancel()
            trackID = track?.id
            results = []
            searching = false
            if let track { search(track) }
        }
        rebuild()
    }

    // MARK: - 搜索

    private func search(_ track: MusicTrack) {
        let id = track.id
        let request = LyricsSearchRequest(searchTerm: .info(title: track.title ?? "", artist: track.artist ?? ""),
                                          duration: track.duration ?? 0, limit: 8)
        searching = true
        task = Task { [weak self] in
            do {
                // 跟自动搜索一样：先用中文名，搜不到再用原名
                for try await lyrics in LyricsXBridgeSearch.lyrics(provider: AppController.shared.lyricsManager,
                                                                   original: request, onRequest: { _ in }) {
                    guard let self, self.trackID == id else { return }
                    self.received(lyrics)
                }
            } catch {}
            guard let self, self.trackID == id else { return }
            self.searching = false
            self.rebuild()
        }
    }

    private func received(_ lyrics: Lyrics) {
        lyrics.filtrate()
        lyrics.recognizeLanguage()
        lyrics.metadata.needsPersist = true
        let index = results.firstIndex { lyricsHasHigherPriority(lyrics, over: $0) } ?? results.count
        results.insert(lyrics, at: index)
        rebuild() // 菜单开着时也会马上出现
    }

    @objc private func useLyrics(_ sender: NSMenuItem) {
        guard let lyrics = sender.representedObject as? Lyrics,
              let track = selectedPlayer.currentTrack, track.id == trackID else { return }
        defaults[.noSearchingTrackIds].removeAll { $0 == track.id }
        defaults[.noSearchingAlbumNames].removeAll { $0 == (track.album ?? "") }
        AppController.shared.searchTask?.cancel() // 自动搜索还在收结果的话，不要再盖掉选好的
        lyrics.associateWithTrack(track)
        AppController.shared.currentLyrics = lyrics
        if defaults[.writeToiTunesAutomatically] {
            AppController.shared.writeToiTunes(overwrite: true)
        }
    }

    // MARK: - 菜单

    /// 放在「歌詞」子菜单（没有就「搜尋歌詞…」）下面
    private func insertionIndex(in menu: NSMenu) -> Int {
        if let i = menu.items.firstIndex(where: { $0.tag == 202 }) { return i + 1 }
        if let i = menu.items.firstIndex(where: { $0.action == #selector(AppDelegate.searchLyrics(_:)) }) { return i + 1 }
        return menu.numberOfItems
    }

    private func rebuild() {
        guard let menu else { return }
        added.forEach(menu.removeItem)
        added = []
        guard trackID != nil else { return }

        var items: [NSMenuItem] = [.separator(), header("其他歌詞")]
        let shown = Array(results.prefix(Self.maxResults))
        let checked = currentIndex(in: shown)
        items += shown.enumerated().map { resultItem($1, checked: $0 == checked) }
        if searching {
            items.append(disabled("搜尋中…"))
        } else if results.isEmpty {
            items.append(disabled("找不到歌詞"))
        }
        let start = insertionIndex(in: menu)
        for (offset, item) in items.enumerated() {
            menu.insertItem(item, at: start + offset)
        }
        added = items
    }

    private func header(_ title: String) -> NSMenuItem {
        if #available(macOS 14, *) { return .sectionHeader(title: title) }
        return disabled(title)
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    /// 「歌名 - 歌手  來源」，滑过去展开预览；目前用的那份打勾
    /// 目前用的是哪一份（只勾一个）：不同来源常有一样的歌词，先找同一个物件（从菜单选的），再找同来源、同内容
    private func currentIndex(in shown: [Lyrics]) -> Int? {
        guard let current = AppController.shared.currentLyrics else { return nil }
        if let i = shown.firstIndex(where: { $0 === current }) { return i }
        let content = current.lines.map(\.content)
        let same = shown.indices.filter { shown[$0].lines.map(\.content) == content }
        return same.first { shown[$0].metadata.service == current.metadata.service } ?? same.first
    }

    private func resultItem(_ lyrics: Lyrics, checked: Bool) -> NSMenuItem {
        let title = [lyrics.idTags[.title], lyrics.idTags[.artist]].compactMap { $0 }.joined(separator: " - ")
        let item = NSMenuItem(title: title.isEmpty ? "（沒有名稱）" : title, action: nil, keyEquivalent: "")
        let text = NSMutableAttributedString(string: item.title, attributes: [.font: NSFont.menuFont(ofSize: 0)])
        if let service = lyrics.metadata.service {
            text.append(NSAttributedString(string: "  \(service)", attributes: [
                .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]))
        }
        item.attributedTitle = text
        if checked { item.state = .on }

        let submenu = NSMenu()
        let use = NSMenuItem(title: "使用這份歌詞", action: #selector(useLyrics(_:)), keyEquivalent: "")
        use.target = self
        use.representedObject = lyrics
        submenu.addItem(use)
        submenu.addItem(.separator())
        let preview = NSMenuItem()
        preview.view = previewView(lyrics)
        submenu.addItem(preview)
        item.submenu = submenu
        return item
    }

    /// 目前播放位置附近的几句，目前一句粗体
    private func previewView(_ lyrics: Lyrics) -> NSView {
        let lines = lyrics.lines
        let text = NSMutableAttributedString()
        if lines.isEmpty {
            text.append(NSAttributedString(string: "（沒有內容）"))
        } else {
            let now = lyrics[selectedPlayer.playbackTime + lyrics.adjustedTimeDelay].0 ?? 0
            let range = max(0, now - Self.previewBefore)...min(lines.count - 1, now + Self.previewAfter)
            for i in range {
                let size = NSFont.systemFontSize
                text.append(NSAttributedString(string: lines[i].content + (i == range.upperBound ? "" : "\n"), attributes: [
                    .font: i == now ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size),
                    .foregroundColor: i == now ? NSColor.labelColor : NSColor.secondaryLabelColor,
                ]))
            }
        }
        let label = NSTextField(labelWithAttributedString: text)
        label.maximumNumberOfLines = 0
        label.preferredMaxLayoutWidth = Self.previewWidth
        let size = label.fittingSize
        let inset: CGFloat = 14
        let view = NSView(frame: NSRect(x: 0, y: 0, width: Self.previewWidth + inset * 2, height: size.height + 8))
        label.frame = NSRect(x: inset, y: 4, width: Self.previewWidth, height: size.height)
        view.addSubview(label)
        return view
    }
}
