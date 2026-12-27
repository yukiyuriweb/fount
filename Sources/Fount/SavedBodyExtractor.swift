import Foundation
import WebKit

/// Extracts and persists article bodies for Save for Later items using `ObsidianClipper.extractPage`.
/// Runs one extraction at a time. When a page is already loaded in the visible web view it extracts
/// directly from it; otherwise it loads the URL in an offscreen `WKWebView` with a 30-second timeout.
@MainActor
final class SavedBodyExtractor: NSObject, WKNavigationDelegate {
    private static let timeoutSeconds: TimeInterval = 30

    struct Job {
        let id: String
        let url: String
        let liveWebView: WKWebView?
    }

    private let store: Store
    private var queue: [Job] = []
    private var activeIDs: Set<String> = []
    private var isProcessing = false
    private var hiddenWebView: WKWebView?
    private var loadContinuation: CheckedContinuation<Void, Error>?
    private var timeoutWorkItem: DispatchWorkItem?

    init(store: Store) {
        self.store = store
        super.init()
    }

    func enqueue(id: String, url: String, liveWebView: WKWebView? = nil) {
        guard !activeIDs.contains(id) else { return }
        activeIDs.insert(id)
        queue.append(Job(id: id, url: url, liveWebView: liveWebView))
        processNextIfNeeded()
    }

    /// Cancels a queued job for a removed article. An in-flight job checks whether the article still
    /// exists before saving its result.
    func cancel(id: String) {
        queue.removeAll { $0.id == id }
        activeIDs.remove(id)
    }

    private func processNextIfNeeded() {
        guard !isProcessing, !queue.isEmpty else { return }
        let job = queue.removeFirst()
        isProcessing = true

        Task { [weak self] in
            guard let self else { return }
            await self.run(job)
            self.activeIDs.remove(job.id)
            self.isProcessing = false
            self.processNextIfNeeded()
        }
    }

    private func run(_ job: Job) async {
        // The user may have unsaved the article while it sat in the queue.
        guard store.savedArticle(id: job.id) != nil else { return }
        guard let targetURL = URL(string: job.url),
              let scheme = targetURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            store.markSavedBodyFailed(id: job.id, error: String(localized: "Invalid URL."))
            return
        }

        do {
            let extracted: ExtractedPage
            if let liveWebView = job.liveWebView,
               Self.matchesLoadedPage(liveWebView, url: targetURL) {
                extracted = try await ObsidianClipper.extractPage(from: liveWebView)
            } else {
                extracted = try await extractInHiddenWebView(url: targetURL)
            }

            // Re-check after async work in case the user removed or undid the save meanwhile.
            guard store.savedArticle(id: job.id) != nil else { return }

            let record = SavedBodyRecord(
                url: extracted.url.isEmpty ? job.url : extracted.url,
                title: extracted.title,
                author: extracted.author,
                published: extracted.published,
                content: extracted.content,
                savedAt: Date()
            )
            try await SavedBodyStore.save(record, id: job.id, in: store.savedBodyDirectory)

            guard store.savedArticle(id: job.id) != nil else {
                await SavedBodyStore.delete(id: job.id, in: store.savedBodyDirectory)
                return
            }

            let title = extracted.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let excerpt = extracted.description.trimmingCharacters(in: .whitespacesAndNewlines)
            store.markSavedBodySaved(
                id: job.id,
                title: title.isEmpty ? nil : title,
                excerpt: excerpt.isEmpty ? nil : excerpt
            )
        } catch {
            guard store.savedArticle(id: job.id) != nil else { return }
            store.markSavedBodyFailed(id: job.id, error: error.localizedDescription)
        }
    }

    private static func matchesLoadedPage(_ webView: WKWebView, url: URL) -> Bool {
        guard !webView.isLoading,
              let loadedURL = webView.url,
              let loadedNorm = URLNormalizer.normalize(loadedURL.absoluteString),
              let targetNorm = URLNormalizer.normalize(url.absoluteString)
        else { return false }
        return loadedNorm == targetNorm
    }

    private func extractInHiddenWebView(url: URL) async throws -> ExtractedPage {
        let webView = makeHiddenWebView()
        hiddenWebView = webView
        defer {
            cancelPendingLoad()
            webView.stopLoading()
            webView.navigationDelegate = nil
            hiddenWebView = nil
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.loadContinuation = continuation
            let timeout = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    self?.finishLoad(with: .failure(ExtractionError.timeout))
                }
            }
            self.timeoutWorkItem = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.timeoutSeconds, execute: timeout)
            webView.load(URLRequest(url: url, timeoutInterval: Self.timeoutSeconds))
        }

        // Wait briefly for client-rendered content to settle, matching a real page load, while staying
        // bounded by a short timeout on the extraction itself.
        return try await withThrowingTaskGroup(of: ExtractedPage.self) { group in
            group.addTask { @MainActor in
                try await ObsidianClipper.extractPage(from: webView)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(Self.timeoutSeconds))
                throw ExtractionError.timeout
            }
            guard let result = try await group.next() else {
                throw ExtractionError.empty
            }
            group.cancelAll()
            return result
        }
    }

    private func makeHiddenWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: configuration)
        webView.navigationDelegate = self
        return webView
    }

    private func finishLoad(with result: Result<Void, Error>) {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        guard let continuation = loadContinuation else { return }
        loadContinuation = nil
        continuation.resume(with: result)
    }

    private func cancelPendingLoad() {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        if let continuation = loadContinuation {
            loadContinuation = nil
            continuation.resume(throwing: CancellationError())
        }
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === hiddenWebView else { return }
        finishLoad(with: .success(()))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === hiddenWebView else { return }
        finishLoad(with: .failure(error))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard webView === hiddenWebView else { return }
        finishLoad(with: .failure(error))
    }

    enum ExtractionError: LocalizedError {
        case timeout
        case empty

        var errorDescription: String? {
            switch self {
            case .timeout: return String(localized: "Timed out while saving the article body.")
            case .empty: return String(localized: "Couldn’t extract the article body.")
            }
        }
    }
}
