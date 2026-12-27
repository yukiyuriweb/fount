import Foundation

/// Normalizes and extracts http/https URLs for the Save for Later list.
/// Only fragments (`#...`) and `utm_*` query parameters are stripped; other query parameters are preserved
/// because many sites use them to identify articles.
enum URLNormalizer {
    static func normalize(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty
        else {
            return nil
        }

        components.scheme = scheme
        components.host = host.lowercased()
        components.fragment = nil

        if let items = components.queryItems {
            let kept = items.filter { !$0.name.lowercased().hasPrefix("utm_") }
            components.queryItems = kept.isEmpty ? nil : kept
        }

        return components.string
    }

    struct ExtractResult: Sendable {
        let urls: [String]
        let invalidCount: Int
    }

    private static let urlRegex = try! NSRegularExpression(pattern: #"https?://[^\s<>"]+"#, options: [.caseInsensitive])

    /// Extracts http/https URLs from multi-line pasted text. Blank lines are ignored; non-blank lines
    /// containing no valid http/https URL are counted as invalid.
    static func extractURLs(from text: String) -> ExtractResult {
        var urls: [String] = []
        var invalidCount = 0

        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            let nsRange = NSRange(line.startIndex..., in: line)
            let matches = urlRegex.matches(in: line, range: nsRange)
            var foundValidOnLine = false

            for match in matches {
                guard let range = Range(match.range, in: line) else { continue }
                let candidate = stripTrailingPunctuation(String(line[range]))
                if normalize(candidate) != nil {
                    urls.append(candidate)
                    foundValidOnLine = true
                }
            }

            if !foundValidOnLine {
                invalidCount += 1
            }
        }

        return ExtractResult(urls: urls, invalidCount: invalidCount)
    }

    private static func stripTrailingPunctuation(_ raw: String) -> String {
        var result = raw
        let trailing = CharacterSet(charactersIn: ".,;:'\")]}〉》」』】）")
        while let last = result.unicodeScalars.last, trailing.contains(last) {
            // Keep balanced closing parentheses in URLs such as Wikipedia links.
            if last == ")" {
                let openCount = result.filter { $0 == "(" }.count
                let closeCount = result.filter { $0 == ")" }.count
                if closeCount <= openCount { break }
            }
            result.removeLast()
        }
        return result
    }
}

/// An article saved to "Save for Later". Stored independently from feed articles so feed refreshes,
/// pruning, and unsubscribing never remove it.
struct SavedArticle: Codable, Sendable, Equatable {
    enum Status: String, Codable, Sendable {
        case unread
        case finished
    }

    enum BodyStatus: String, Codable, Sendable {
        case pending
        case saved
        case failed
    }

    struct ResurfaceEvent: Codable, Sendable, Equatable {
        var shownAt: Date
        var opened: Bool
    }

    var id: String
    var url: String
    var normalizedURL: String
    var title: String
    var feedTitle: String?
    var excerpt: String?
    var savedAt: Date
    var status: Status
    /// Reading position as a fraction in 0...1, or nil if not yet recorded.
    var scrollPosition: Double?
    var bodyStatus: BodyStatus
    var bodyError: String?
    var resurfaceHistory: [ResurfaceEvent]

    var isFinished: Bool { status == .finished }
}

/// Weekly resurfacing state so the same week always shows the same picks across restarts,
/// and no eligible article repeats until every other eligible article has had a turn.
struct ResurfaceState: Codable, Sendable, Equatable {
    var weekStart: Date
    var ids: [String]
    var cycleShownIDs: Set<String>
}

/// Selects weekly resurfaced articles strictly at random without using reading history or interest scores.
enum ResurfacePicker {
    static let minimumAge: TimeInterval = 30 * 24 * 60 * 60
    static let countPerWeek = 3

    static func weekStart(for date: Date, calendar: Calendar = .current) -> Date {
        let components = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
        return calendar.date(from: components) ?? calendar.startOfDay(for: date)
    }

    static func eligibleArticles(from saved: [SavedArticle], now: Date) -> [SavedArticle] {
        saved.filter { item in
            item.status == .unread && now.timeIntervalSince(item.savedAt) >= minimumAge
        }
    }

    static func select<R: RandomNumberGenerator>(
        from saved: [SavedArticle],
        current: ResurfaceState?,
        now: Date = Date(),
        calendar: Calendar = .current,
        using rng: inout R
    ) -> ResurfaceState {
        let thisWeek = weekStart(for: now, calendar: calendar)
        let eligible = eligibleArticles(from: saved, now: now)
        let eligibleIDs = Set(eligible.map(\.id))

        if let current, current.weekStart == thisWeek {
            // Keep the current week's picks stable across restarts; drop any that are no longer eligible.
            let stillEligible = current.ids.filter { eligibleIDs.contains($0) }
            let prunedCycle = current.cycleShownIDs.intersection(eligibleIDs)
            return ResurfaceState(weekStart: thisWeek, ids: stillEligible, cycleShownIDs: prunedCycle)
        }

        var shown = (current?.cycleShownIDs ?? []).intersection(eligibleIDs)
        var pool = eligible.map(\.id).filter { !shown.contains($0) }

        if pool.isEmpty && !eligible.isEmpty {
            shown.removeAll()
            pool = eligible.map(\.id)
        }

        // Fisher-Yates shuffle with the injected generator for deterministic tests.
        if pool.count > 1 {
            for i in stride(from: pool.count - 1, through: 1, by: -1) {
                let j = Int.random(in: 0...i, using: &rng)
                pool.swapAt(i, j)
            }
        }

        let picked = Array(pool.prefix(countPerWeek))
        shown.formUnion(picked)
        return ResurfaceState(weekStart: thisWeek, ids: picked, cycleShownIDs: shown)
    }
}

/// Extracted article body stored outside `state.json`, one file per saved article under
/// `~/Library/Application Support/Fount/saved/`.
struct SavedBodyRecord: Codable, Sendable, Equatable {
    var url: String
    var title: String
    var author: String
    var published: String
    var content: String
    var savedAt: Date
}

enum SavedBodyStore {
    static let defaultDirectory: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Fount/saved", isDirectory: true)

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    static func fileURL(for id: String, in directory: URL = defaultDirectory) -> URL {
        let safeID = id.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "..", with: "_")
        return directory.appendingPathComponent("\(safeID).json")
    }

    static func save(_ record: SavedBodyRecord, id: String, in directory: URL = defaultDirectory) async throws {
        try await Task.detached(priority: .utility) {
            try saveSync(record, id: id, in: directory)
        }.value
    }

    static func saveRaw(_ data: Data, id: String, in directory: URL = defaultDirectory) async throws {
        try await Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = fileURL(for: id, in: directory)
            try data.write(to: url, options: .atomic)
        }.value
    }

    static func loadRaw(id: String, in directory: URL = defaultDirectory) async -> Data? {
        await Task.detached(priority: .utility) {
            try? Data(contentsOf: fileURL(for: id, in: directory))
        }.value
    }

    static func load(id: String, in directory: URL = defaultDirectory) async -> SavedBodyRecord? {
        await Task.detached(priority: .utility) {
            loadSync(id: id, in: directory)
        }.value
    }

    static func delete(id: String, in directory: URL = defaultDirectory) async {
        await Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: fileURL(for: id, in: directory))
        }.value
    }

    static func saveSync(_ record: SavedBodyRecord, id: String, in directory: URL = defaultDirectory) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try encoder.encode(record)
        try data.write(to: fileURL(for: id, in: directory), options: .atomic)
    }

    static func loadSync(id: String, in directory: URL = defaultDirectory) -> SavedBodyRecord? {
        guard let data = try? Data(contentsOf: fileURL(for: id, in: directory)) else { return nil }
        return try? decoder.decode(SavedBodyRecord.self, from: data)
    }

    static func deleteSync(id: String, in directory: URL = defaultDirectory) {
        try? FileManager.default.removeItem(at: fileURL(for: id, in: directory))
    }
}
