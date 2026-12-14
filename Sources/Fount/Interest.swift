import Foundation

/// Guesses which articles the reader is likely to open, from what they opened and scrolled past before
/// (`History.decisions`). An article's score is the log-odds of opening it: its feed's open rate, shrunk toward
/// the overall rate, adjusted by how often the words in its title and excerpt were opened. Words count against
/// the overall rate, and their sum is damped by the square root of their number, so a long title doesn't
/// outweigh the feed.
///
/// Tried on the first 17 days of history (about 3,000 decisions, a quarter of them opens): trained on the
/// older 60% and checked on the rest, the articles marked (12%) were opened 58% of the time.
struct InterestModel: Sendable {
    /// Fewer decisions than this on either side make too noisy a model to show.
    static let minimumDecisions = 50
    /// Pseudo-decisions at the overall rate added to every feed and word, so that rare ones stay near it.
    private static let feedPrior = 4.0
    private static let wordPrior = 5.0
    /// Words seen fewer times than this are ignored.
    private static let minimumWordCount = 3
    private static let wordWeight = 0.5
    /// Marked articles are those more likely opened than not.
    private static let threshold = 0.0
    /// Only the start of the excerpt, where it says what the article is about.
    private static let excerptLength = 100

    private let base: Double
    private let feeds: [String: Double]
    private let words: [String: Double]

    init?(_ decisions: [History.Decision]) {
        let opened = decisions.filter(\.opened).count
        let skipped = decisions.count - opened
        guard opened >= Self.minimumDecisions, skipped >= Self.minimumDecisions else { return nil }
        let rate = Double(opened) / Double(decisions.count)
        base = log(Double(opened) / Double(skipped))

        func logOdds(_ counts: Counts, prior: Double) -> Double {
            log((Double(counts.opened) + prior * rate) / (Double(counts.skipped) + prior * (1 - rate)))
        }
        var feedCounts: [String: Counts] = [:]
        var wordCounts: [String: Counts] = [:]
        for d in decisions {
            feedCounts[d.feed, default: Counts()].add(d.opened)
            for w in Self.words(d.title, d.excerpt) { wordCounts[w, default: Counts()].add(d.opened) }
        }
        feeds = feedCounts.mapValues { logOdds($0, prior: Self.feedPrior) }
        let base = base
        words = wordCounts.filter { $0.value.opened + $0.value.skipped >= Self.minimumWordCount }
            .mapValues { logOdds($0, prior: Self.wordPrior) - base }
    }

    func score(_ article: Article) -> Double {
        var score = feeds[article.feed] ?? base
        let known = Self.words(article.title, article.excerpt).compactMap { words[$0] }
        if !known.isEmpty { score += Self.wordWeight * known.reduce(0, +) / Double(known.count).squareRoot() }
        return score
    }

    func isLikely(_ article: Article) -> Bool { score(article) >= Self.threshold }

    /// Latin words, and runs of katakana or kanji: Japanese has no spaces, and hiragana runs are mostly
    /// grammar.
    private static let pattern = try! NSRegularExpression(
        pattern: "[A-Za-z][A-Za-z0-9.+#]*[A-Za-z0-9+#]|[ァ-ヶー]{2,}|[一-龥々]{2,}")

    static func words(_ title: String, _ excerpt: String?) -> Set<String> {
        let text = title + " " + (excerpt?.prefix(excerptLength) ?? "")
        let range = NSRange(text.startIndex..., in: text)
        return Set(pattern.matches(in: text, range: range).compactMap {
            Range($0.range, in: text).map { text[$0].lowercased() }
        })
    }

    /// Reads the history off the main thread; nil until there is enough of it.
    static func load() async -> InterestModel? {
        await Task.detached(priority: .utility) {
            (try? History.decisions()).flatMap(InterestModel.init)
        }.value
    }
}

private struct Counts {
    var opened = 0
    var skipped = 0

    mutating func add(_ wasOpened: Bool) {
        if wasOpened { opened += 1 } else { skipped += 1 }
    }
}
