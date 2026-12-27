import Foundation
import XCTest
@testable import Fount

private struct FixedRNG: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}

final class SaveForLaterTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FountTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // 1. Old state.json without new fields loads cleanly.
    @MainActor
    func testLoadsLegacyStateJSON() throws {
        let now = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let legacy: [String: Any] = [
            "feeds": [
                ["url": "https://example.com/feed.xml", "title": "Example"]
            ],
            "articles": [
                [
                    "id": "a1",
                    "feed": "https://example.com/feed.xml",
                    "title": "Legacy Article",
                    "link": "https://example.com/1",
                    "date": now.timeIntervalSinceReferenceDate,
                    "read": false
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: legacy)
        try data.write(to: tempDir.appendingPathComponent("state.json"))

        let store = Store(directory: tempDir)
        XCTAssertEqual(store.feeds.count, 1)
        XCTAssertEqual(store.articles.count, 1)
        XCTAssertEqual(store.articles[0].title, "Legacy Article")
        XCTAssertTrue(store.savedArticles.isEmpty)
        XCTAssertNil(store.resurfaceState)
    }

    // 2. Saved articles survive feed merge pruning and unsubscribing.
    @MainActor
    func testSavedArticleSurvivesMergePruningAndUnsubscribe() throws {
        let store = Store(directory: tempDir)
        let feedURL = "https://example.com/feed.xml"
        let oldDate = Date(timeIntervalSince1970: 1_700_000_000)
        let firstItem = ParsedItem(
            id: "old-1",
            title: "Keep Me",
            link: "https://example.com/keep-me",
            date: oldDate,
            updated: nil,
            image: nil,
            excerpt: "Important excerpt"
        )
        store.add(feedURL, ParsedFeed(title: "Example", siteURL: "https://example.com", items: [firstItem]))
        let article = try XCTUnwrap(store.articles.first)
        let saved = try XCTUnwrap(store.saveArticle(article, feedTitle: "Example", now: oldDate))

        // Push 205 older items and then refresh with a different item so `merge` prunes `old-1`
        // (merge keeps up to 200 items no longer listed in the feed).
        let intermediateItems = (1...205).map { i in
            ParsedItem(
                id: "mid-\(i)",
                title: "Mid \(i)",
                link: "https://example.com/mid-\(i)",
                date: oldDate.addingTimeInterval(Double(i)),
                updated: nil,
                image: nil,
                excerpt: nil
            )
        }
        store.merge(ParsedFeed(title: "Example", siteURL: "https://example.com", items: intermediateItems), into: feedURL)
        let latestItem = ParsedItem(
            id: "latest",
            title: "Latest",
            link: "https://example.com/latest",
            date: oldDate.addingTimeInterval(300),
            updated: nil,
            image: nil,
            excerpt: nil
        )
        store.merge(ParsedFeed(title: "Example", siteURL: "https://example.com", items: [latestItem]), into: feedURL)
        XCTAssertFalse(store.articles.contains(where: { $0.id == "old-1" }), "Original article should be pruned")
        XCTAssertNotNil(store.savedArticle(id: saved.id), "Saved article must survive pruning")

        // Unsubscribe from the feed.
        store.remove(feedURL)
        XCTAssertTrue(store.feeds.isEmpty)
        XCTAssertTrue(store.articles.isEmpty)
        XCTAssertNotNil(store.savedArticle(id: saved.id), "Saved article must survive unsubscribing")
    }

    // 3. Articles saved over a year ago are never deleted.
    @MainActor
    func testSavedArticleOverOneYearOldIsNotDeleted() throws {
        let store = Store(directory: tempDir)
        let oneYearAgo = Date().addingTimeInterval(-400 * 24 * 60 * 60)
        let result = store.addSavedURLs(["https://example.com/old"], now: oneYearAgo)
        XCTAssertEqual(result.added.count, 1)
        let id = result.added[0].id
        store.save()

        let reloaded = Store(directory: tempDir)
        XCTAssertNotNil(reloaded.savedArticle(id: id))
        XCTAssertEqual(reloaded.savedArticles.count, 1)
    }

    // 4. Resurfacing selects only unread items >= 30 days old, stays stable within a week,
    // and cycles through all eligible items before repeating.
    func testResurfaceEligibilityStabilityAndCycle() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 27, hour: 12))!
        let oldEnough = now.addingTimeInterval(-35 * 24 * 60 * 60)
        let tooNew = now.addingTimeInterval(-10 * 24 * 60 * 60)

        func makeSaved(_ id: String, savedAt: Date, status: SavedArticle.Status = .unread) -> SavedArticle {
            SavedArticle(
                id: id,
                url: "https://example.com/\(id)",
                normalizedURL: "https://example.com/\(id)",
                title: id,
                feedTitle: nil,
                excerpt: nil,
                savedAt: savedAt,
                status: status,
                scrollPosition: nil,
                bodyStatus: .saved,
                bodyError: nil,
                resurfaceHistory: []
            )
        }

        let items = [
            makeSaved("a", savedAt: oldEnough),
            makeSaved("b", savedAt: oldEnough),
            makeSaved("c", savedAt: oldEnough),
            makeSaved("d", savedAt: oldEnough),
            makeSaved("e", savedAt: oldEnough),
            makeSaved("recent", savedAt: tooNew),
            makeSaved("finished", savedAt: oldEnough, status: .finished),
        ]

        var rng = FixedRNG(seed: 42)
        let week1 = ResurfacePicker.select(from: items, current: nil, now: now, calendar: calendar, using: &rng)
        XCTAssertEqual(week1.ids.count, 3)
        XCTAssertTrue(Set(week1.ids).isSubset(of: ["a", "b", "c", "d", "e"]))

        // Same week must keep identical picks even with a different RNG.
        var otherRNG = FixedRNG(seed: 999)
        let sameWeek = ResurfacePicker.select(from: items, current: week1, now: now, calendar: calendar, using: &otherRNG)
        XCTAssertEqual(sameWeek.ids, week1.ids)

        // Next week must pick the remaining 2 unseen items without repeating week 1.
        let nextWeek = calendar.date(byAdding: .day, value: 7, to: now)!
        let week2 = ResurfacePicker.select(from: items, current: week1, now: nextWeek, calendar: calendar, using: &rng)
        XCTAssertEqual(week2.ids.count, 2)
        XCTAssertTrue(Set(week1.ids).isDisjoint(with: Set(week2.ids)))
        XCTAssertEqual(Set(week1.ids).union(week2.ids), ["a", "b", "c", "d", "e"])

        // Week 3 resets the cycle and picks 3 items again.
        let thirdWeek = calendar.date(byAdding: .day, value: 14, to: now)!
        let week3 = ResurfacePicker.select(from: items, current: week2, now: thirdWeek, calendar: calendar, using: &rng)
        XCTAssertEqual(week3.ids.count, 3)
    }

    // 5. Resurface selection does not depend on reading history or InterestModel.
    func testResurfaceIgnoresHistoryAndInterest() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 27, hour: 12))!
        let oldDate = now.addingTimeInterval(-45 * 24 * 60 * 60)

        let items = (1...6).map { i in
            SavedArticle(
                id: "item-\(i)",
                url: "https://example.com/\(i)",
                normalizedURL: "https://example.com/\(i)",
                title: "Swift Topic \(i)",
                feedTitle: "Feed \(i)",
                excerpt: nil,
                savedAt: oldDate,
                status: .unread,
                scrollPosition: nil,
                bodyStatus: .saved,
                bodyError: nil,
                resurfaceHistory: []
            )
        }

        // Different resurfaceHistory values do not affect random selection.
        var itemsWithHistory = items
        itemsWithHistory[0].resurfaceHistory = [SavedArticle.ResurfaceEvent(shownAt: oldDate, opened: true)]
        itemsWithHistory[1].resurfaceHistory = [SavedArticle.ResurfaceEvent(shownAt: oldDate, opened: false)]

        var rng1 = FixedRNG(seed: 12345)
        var rng2 = FixedRNG(seed: 12345)
        let pick1 = ResurfacePicker.select(from: items, current: nil, now: now, calendar: calendar, using: &rng1)
        let pick2 = ResurfacePicker.select(from: itemsWithHistory, current: nil, now: now, calendar: calendar, using: &rng2)
        XCTAssertEqual(pick1.ids, pick2.ids)
    }

    // 6. URL normalization strips only `#` fragments and `utm_*` query parameters, keeping others.
    @MainActor
    func testURLNormalizationAndDeduplication() {
        let a = URLNormalizer.normalize("https://example.com/article?id=42&utm_source=twitter&utm_medium=social#section-2")
        let b = URLNormalizer.normalize("https://example.com/article?id=42")
        let c = URLNormalizer.normalize("https://example.com/article?id=99&utm_campaign=weekly")
        XCTAssertEqual(a, "https://example.com/article?id=42")
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, c)
        XCTAssertNil(URLNormalizer.normalize("ftp://example.com/file"))

        let pasted = """
            https://example.com/article?id=42&utm_source=x#top
            Check out https://example.com/article?id=42
            https://example.com/article?id=99
            not a url at all

            mailto:test@example.com
            """
        let extracted = URLNormalizer.extractURLs(from: pasted)
        XCTAssertEqual(extracted.urls.count, 3)
        XCTAssertEqual(extracted.invalidCount, 2)

        let store = Store(directory: tempDir)
        let result = store.addSavedURLs(extracted.urls)
        XCTAssertEqual(result.added.count, 2)
        XCTAssertEqual(result.duplicateCount, 1)
        XCTAssertEqual(result.invalidCount, 0)
    }

    // 7. Failing to save the article body leaves the saved entry intact and retryable.
    @MainActor
    func testBodyFailureKeepsSavedArticle() throws {
        let store = Store(directory: tempDir)
        let result = store.addSavedURLs(["https://example.com/broken"])
        let saved = try XCTUnwrap(result.added.first)
        store.markSavedBodyFailed(id: saved.id, error: "Network error")

        let afterFail = try XCTUnwrap(store.savedArticle(id: saved.id))
        XCTAssertEqual(afterFail.bodyStatus, .failed)
        XCTAssertEqual(afterFail.bodyError, "Network error")

        store.markSavedBodyPending(id: saved.id)
        XCTAssertEqual(store.savedArticle(id: saved.id)?.bodyStatus, .pending)
        XCTAssertNil(store.savedArticle(id: saved.id)?.bodyError)
    }

    // 8. Removing a saved article and restoring it also restores its saved body file.
    @MainActor
    func testUndoRemovalRestoresBody() async throws {
        let store = Store(directory: tempDir)
        let result = store.addSavedURLs(["https://example.com/with-body"])
        let saved = try XCTUnwrap(result.added.first)

        let body = SavedBodyRecord(
            url: saved.url,
            title: "Sample",
            author: "Author",
            published: "2026-12-27",
            content: "# Hello\n\n```swift\nprint(1)\n```",
            savedAt: Date()
        )
        try await SavedBodyStore.save(body, id: saved.id, in: store.savedBodyDirectory)

        let fileURL = SavedBodyStore.fileURL(for: saved.id, in: store.savedBodyDirectory)
        let backup = try Data(contentsOf: fileURL)

        let removed = try XCTUnwrap(store.removeSaved(id: saved.id))
        await SavedBodyStore.delete(id: saved.id, in: store.savedBodyDirectory)
        XCTAssertNil(store.savedArticle(id: saved.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        store.restoreSaved(removed)
        try await SavedBodyStore.saveRaw(backup, id: removed.id, in: store.savedBodyDirectory)

        XCTAssertNotNil(store.savedArticle(id: saved.id))
        let restoredBody = await SavedBodyStore.load(id: saved.id, in: store.savedBodyDirectory)
        XCTAssertEqual(restoredBody?.content, body.content)
        XCTAssertEqual(restoredBody?.title, body.title)
    }
}
