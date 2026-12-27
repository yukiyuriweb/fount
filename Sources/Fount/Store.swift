import Foundation

struct Feed: Codable {
    var url: String
    var title: String
    var siteURL: String?
    /// Refreshes in a row that failed as if the feed were gone (see `Fetcher.isPermanent`); nil after a success.
    var failures: Int?

    /// Failures in a row after which a feed is flagged as probably gone.
    static let deadAfter = 3

    var looksDead: Bool { (failures ?? 0) >= Self.deadAfter }
}

struct Article: Codable {
    var id: String
    var feed: String
    var title: String
    var link: String
    var date: Date
    var read: Bool
    var image: String?
    /// Plain text from the feed's summary; nil for articles saved before excerpts were kept.
    var excerpt: String?

    var key: String { feed + "\n" + id }
}

/// Subscriptions and articles, kept in one JSON file under Application Support.
@MainActor
final class Store {
    /// Articles kept per feed beyond those still listed in the feed itself.
    private static let keepPerFeed = 200

    private(set) var feeds: [Feed] = []
    /// Newest first.
    private(set) var articles: [Article] = []
    /// Articles saved to "Save for Later", independent from feed articles. Newest saved first.
    private(set) var savedArticles: [SavedArticle] = []
    private(set) var resurfaceState: ResurfaceState?
    private(set) var unreadCounts: [String: Int] = [:]
    private(set) var totalUnread = 0
    var savedUnreadCount: Int { savedArticles.filter { $0.status == .unread }.count }
    /// Last refresh error per feed URL.
    private(set) var errors: [String: String] = [:]
    private(set) var isRefreshing = false
    var onChange: (() -> Void)?

    let directory: URL
    let savedBodyDirectory: URL
    private let file: URL
    private var pendingSave: DispatchWorkItem?

    private struct State: Codable {
        var feeds: [Feed]
        var articles: [Article]
        var savedArticles: [SavedArticle]?
        var resurfaceState: ResurfaceState?
    }

    init(directory: URL? = nil) {
        let dir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Fount")
        self.directory = dir
        self.savedBodyDirectory = dir.appendingPathComponent("saved", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("state.json")
        if let data = try? Data(contentsOf: file), let state = try? JSONDecoder().decode(State.self, from: data) {
            feeds = state.feeds
            articles = state.articles
            savedArticles = (state.savedArticles ?? []).sorted { $0.savedAt > $1.savedAt }
            resurfaceState = state.resurfaceState
        }
        recount()
    }

    func feed(_ url: String) -> Feed? { feeds.first { $0.url == url } }

    // MARK: Changes

    /// Returns false if the feed is already subscribed.
    @discardableResult
    func add(_ url: String, _ parsed: ParsedFeed) -> Bool {
        guard feed(url) == nil else { return false }
        feeds.append(Feed(url: url, title: parsed.title.isEmpty ? url : parsed.title, siteURL: parsed.siteURL))
        merge(parsed, into: url)
        changed()
        return true
    }

    /// Adds feeds without fetching them; the next refresh fills them in.
    func importFeeds(_ list: [(url: String, title: String)]) {
        for entry in list where feed(entry.url) == nil {
            feeds.append(Feed(url: entry.url, title: entry.title))
        }
        changed()
    }

    func remove(_ url: String) {
        feeds.removeAll { $0.url == url }
        articles.removeAll { $0.feed == url }
        errors[url] = nil
        changed()
    }

    func setRead(_ key: String, _ read: Bool) {
        guard let i = articles.firstIndex(where: { $0.key == key }), articles[i].read != read else { return }
        articles[i].read = read
        changed()
    }

    /// Marks the given articles read in one change.
    func markRead(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        var any = false
        for i in articles.indices where !articles[i].read && keys.contains(articles[i].key) {
            articles[i].read = true
            any = true
        }
        if any { changed() }
    }

    /// Marks every article read, or only those of `feed`.
    func markAllRead(feed: String?) {
        for i in articles.indices where feed == nil || articles[i].feed == feed {
            articles[i].read = true
        }
        changed()
    }

    // MARK: Refresh

    func refresh() {
        guard !isRefreshing, !feeds.isEmpty else { return }
        isRefreshing = true
        onChange?()
        let urls = feeds.map(\.url)
        Task {
            await withTaskGroup(of: (String, Result<ParsedFeed, Error>).self) { group in
                for url in urls {
                    group.addTask {
                        do {
                            guard let u = URL(string: url) else { throw FeedError.notFound }
                            return (url, .success(try await Fetcher.fetch(u)))
                        } catch {
                            return (url, .failure(error))
                        }
                    }
                }
                for await (url, result) in group {
                    guard let i = feeds.firstIndex(where: { $0.url == url }) else { continue }  // removed meanwhile
                    switch result {
                    case .success(let parsed):
                        if !parsed.title.isEmpty { feeds[i].title = parsed.title }
                        feeds[i].siteURL = parsed.siteURL ?? feeds[i].siteURL
                        feeds[i].failures = nil
                        errors[url] = nil
                        merge(parsed, into: url)
                    case .failure(let error):
                        // Brief outages neither count nor break the run.
                        if Fetcher.isPermanent(error) { feeds[i].failures = (feeds[i].failures ?? 0) + 1 }
                        errors[url] = error.localizedDescription
                    }
                    changed()
                }
            }
            isRefreshing = false
            onChange?()
        }
    }

    func merge(_ parsed: ParsedFeed, into url: String) {
        let now = Date()
        var index: [String: Int] = [:]
        for (i, a) in articles.enumerated() where a.feed == url { index[a.id] = i }
        for item in parsed.items {
            let date = item.date ?? item.updated
            if let i = index[item.id] {
                articles[i].title = item.title
                articles[i].link = item.link
                articles[i].image = item.image
                articles[i].excerpt = item.excerpt
                if let date { articles[i].date = date }
            } else {
                index[item.id] = articles.count
                articles.append(Article(id: item.id, feed: url, title: item.title, link: item.link,
                                        date: date ?? now, read: false, image: item.image, excerpt: item.excerpt))
            }
        }
        articles.sort { $0.date > $1.date }
        // Drop the oldest articles, but never one the feed still lists: it would come back as unread.
        let current = Set(parsed.items.map(\.id))
        var kept = 0
        articles.removeAll { a in
            guard a.feed == url, !current.contains(a.id) else { return false }
            kept += 1
            return kept > Self.keepPerFeed
        }
    }

    /// Every subscription as an OPML document, for importing into another reader.
    func opml() -> Data {
        func escape(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        var xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <opml version="2.0">
            <head><title>Fount</title></head>
            <body>

            """
        for feed in feeds {
            let title = escape(feed.title)
            let site = feed.siteURL.map { " htmlUrl=\"\(escape($0))\"" } ?? ""
            xml += "<outline type=\"rss\" text=\"\(title)\" title=\"\(title)\" xmlUrl=\"\(escape(feed.url))\"\(site)/>\n"
        }
        xml += "</body>\n</opml>\n"
        return Data(xml.utf8)
    }

    // MARK: Save for Later

    func savedArticle(id: String) -> SavedArticle? {
        savedArticles.first { $0.id == id }
    }

    func savedArticle(forURL rawURL: String) -> SavedArticle? {
        guard let normalized = URLNormalizer.normalize(rawURL) else { return nil }
        return savedArticles.first { $0.normalizedURL == normalized }
    }

    /// Saves a feed article into Save for Later. Returns the newly created entry, or nil if it was
    /// already saved or its URL is not http/https.
    @discardableResult
    func saveArticle(_ article: Article, feedTitle: String?, now: Date = Date()) -> SavedArticle? {
        guard let normalized = URLNormalizer.normalize(article.link),
              !savedArticles.contains(where: { $0.normalizedURL == normalized })
        else { return nil }
        let entry = SavedArticle(
            id: UUID().uuidString,
            url: article.link,
            normalizedURL: normalized,
            title: article.title,
            feedTitle: feedTitle,
            excerpt: article.excerpt,
            savedAt: now,
            status: .unread,
            scrollPosition: nil,
            bodyStatus: .pending,
            bodyError: nil,
            resurfaceHistory: []
        )
        savedArticles.insert(entry, at: 0)
        savedArticles.sort { $0.savedAt > $1.savedAt }
        changed()
        return entry
    }

    /// Imports raw URL strings into Save for Later, deduplicating by normalized URL.
    func addSavedURLs(_ rawURLs: [String], now: Date = Date()) -> (added: [SavedArticle], duplicateCount: Int, invalidCount: Int) {
        var existing = Set(savedArticles.map(\.normalizedURL))
        var added: [SavedArticle] = []
        var duplicates = 0
        var invalid = 0

        for raw in rawURLs {
            guard let normalized = URLNormalizer.normalize(raw) else {
                invalid += 1
                continue
            }
            if existing.contains(normalized) {
                duplicates += 1
                continue
            }
            existing.insert(normalized)
            let entry = SavedArticle(
                id: UUID().uuidString,
                url: raw.trimmingCharacters(in: .whitespacesAndNewlines),
                normalizedURL: normalized,
                title: "",
                feedTitle: nil,
                excerpt: nil,
                savedAt: now,
                status: .unread,
                scrollPosition: nil,
                bodyStatus: .pending,
                bodyError: nil,
                resurfaceHistory: []
            )
            added.append(entry)
        }

        if !added.isEmpty {
            savedArticles.insert(contentsOf: added, at: 0)
            savedArticles.sort { $0.savedAt > $1.savedAt }
            changed()
        }
        return (added, duplicates, invalid)
    }

    @discardableResult
    func removeSaved(id: String) -> SavedArticle? {
        guard let i = savedArticles.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = savedArticles.remove(at: i)
        if let state = resurfaceState, state.ids.contains(id) {
            resurfaceState?.ids.removeAll { $0 == id }
        }
        changed()
        return removed
    }

    func restoreSaved(_ item: SavedArticle) {
        guard !savedArticles.contains(where: { $0.id == item.id || $0.normalizedURL == item.normalizedURL }) else { return }
        savedArticles.append(item)
        savedArticles.sort { $0.savedAt > $1.savedAt }
        changed()
    }

    func setSavedStatus(id: String, _ status: SavedArticle.Status) {
        guard let i = savedArticles.firstIndex(where: { $0.id == id }), savedArticles[i].status != status else { return }
        savedArticles[i].status = status
        changed()
    }

    func setSavedScrollPosition(id: String, _ position: Double) {
        guard let i = savedArticles.firstIndex(where: { $0.id == id }) else { return }
        let clamped = min(1, max(0, position))
        guard savedArticles[i].scrollPosition != clamped else { return }
        savedArticles[i].scrollPosition = clamped
        changed()
    }

    func markSavedBodySaved(id: String, title: String?, excerpt: String?) {
        guard let i = savedArticles.firstIndex(where: { $0.id == id }) else { return }
        savedArticles[i].bodyStatus = .saved
        savedArticles[i].bodyError = nil
        if savedArticles[i].title.isEmpty, let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            savedArticles[i].title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if (savedArticles[i].excerpt ?? "").isEmpty, let excerpt, !excerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            savedArticles[i].excerpt = String(excerpt.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        }
        changed()
    }

    func markSavedBodyFailed(id: String, error: String) {
        guard let i = savedArticles.firstIndex(where: { $0.id == id }) else { return }
        savedArticles[i].bodyStatus = .failed
        savedArticles[i].bodyError = error
        changed()
    }

    func markSavedBodyPending(id: String) {
        guard let i = savedArticles.firstIndex(where: { $0.id == id }) else { return }
        savedArticles[i].bodyStatus = .pending
        savedArticles[i].bodyError = nil
        changed()
    }

    @discardableResult
    func refreshResurface(now: Date = Date(), calendar: Calendar = .current) -> [SavedArticle] {
        var rng = SystemRandomNumberGenerator()
        return refreshResurface(now: now, calendar: calendar, using: &rng)
    }

    @discardableResult
    func refreshResurface<R: RandomNumberGenerator>(
        now: Date = Date(),
        calendar: Calendar = .current,
        using rng: inout R
    ) -> [SavedArticle] {
        let previous = resurfaceState
        let updated = ResurfacePicker.select(
            from: savedArticles,
            current: previous,
            now: now,
            calendar: calendar,
            using: &rng
        )
        let isNewWeek = previous?.weekStart != updated.weekStart
        let changedState = previous != updated
        resurfaceState = updated

        if isNewWeek {
            for id in updated.ids {
                if let i = savedArticles.firstIndex(where: { $0.id == id }) {
                    savedArticles[i].resurfaceHistory.append(
                        SavedArticle.ResurfaceEvent(shownAt: now, opened: false)
                    )
                }
            }
        }
        if changedState || isNewWeek {
            changed()
        }
        return resurfacedArticles()
    }

    func resurfacedArticles() -> [SavedArticle] {
        guard let ids = resurfaceState?.ids, !ids.isEmpty else { return [] }
        return ids.compactMap { id in
            guard let item = savedArticles.first(where: { $0.id == id }), item.status == .unread else { return nil }
            return item
        }
    }

    func markResurfaceOpened(id: String, at date: Date = Date()) {
        guard let i = savedArticles.firstIndex(where: { $0.id == id }) else { return }
        if let lastIndex = savedArticles[i].resurfaceHistory.indices.last {
            savedArticles[i].resurfaceHistory[lastIndex].opened = true
        } else {
            savedArticles[i].resurfaceHistory.append(
                SavedArticle.ResurfaceEvent(shownAt: date, opened: true)
            )
        }
        changed()
    }

    // MARK: Saving

    private func changed() {
        recount()
        onChange?()
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.save() }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func recount() {
        unreadCounts = [:]
        for a in articles where !a.read { unreadCounts[a.feed, default: 0] += 1 }
        totalUnread = unreadCounts.values.reduce(0, +)
    }

    func save() {
        pendingSave?.cancel()
        pendingSave = nil
        let state = State(
            feeds: feeds,
            articles: articles,
            savedArticles: savedArticles.isEmpty ? nil : savedArticles,
            resurfaceState: resurfaceState
        )
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: file, options: .atomic)
        }
    }
}
