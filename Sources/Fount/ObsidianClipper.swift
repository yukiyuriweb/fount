import AppKit
import Foundation
import ImageIO
import WebKit

/// Settings for clipping articles into an Obsidian vault, stored in UserDefaults.
struct ObsidianSettings: Sendable {
    var vaultPath: String
    var folder: String
    var downloadImages: Bool

    private static let vaultPathKey = "obsidianVaultPath"
    private static let folderKey = "obsidianClipFolder"
    private static let downloadImagesKey = "obsidianDownloadImages"
    static let defaultFolder = "Clippings"

    static func load() -> ObsidianSettings {
        let defaults = UserDefaults.standard
        let vaultPath = defaults.string(forKey: vaultPathKey) ?? ""
        let folder = defaults.string(forKey: folderKey) ?? defaultFolder
        let downloadImages = defaults.object(forKey: downloadImagesKey) as? Bool ?? true
        return ObsidianSettings(vaultPath: vaultPath, folder: folder, downloadImages: downloadImages)
    }

    func save() {
        let defaults = UserDefaults.standard
        defaults.set(vaultPath, forKey: Self.vaultPathKey)
        defaults.set(folder, forKey: Self.folderKey)
        defaults.set(downloadImages, forKey: Self.downloadImagesKey)
    }

    var vaultURL: URL? {
        let trimmed = vaultPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(fileURLWithPath: trimmed, isDirectory: true).standardizedFileURL
    }

    var normalizedFolder: String {
        folder
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}

/// Subset of `.obsidian/app.json` relevant to where attachments go and how they are linked.
struct ObsidianVaultConfig: Sendable {
    let attachmentFolderPath: String
    let useMarkdownLinks: Bool
    let newLinkFormat: String

    static func load(from vaultURL: URL) -> ObsidianVaultConfig {
        let configURL = vaultURL.appendingPathComponent(".obsidian/app.json")
        guard let data = try? Data(contentsOf: configURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return ObsidianVaultConfig(attachmentFolderPath: "", useMarkdownLinks: false, newLinkFormat: "shortest")
        }
        return ObsidianVaultConfig(
            attachmentFolderPath: json["attachmentFolderPath"] as? String ?? "",
            useMarkdownLinks: json["useMarkdownLinks"] as? Bool ?? false,
            newLinkFormat: json["newLinkFormat"] as? String ?? "shortest"
        )
    }

    /// Resolves Obsidian's `attachmentFolderPath` setting into a directory inside the vault.
    func attachmentDirectory(vaultURL: URL, noteDirectory: URL) -> URL {
        let raw = attachmentFolderPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate: URL
        if raw.isEmpty || raw == "/" {
            candidate = vaultURL
        } else if raw == "." || raw == "./" {
            candidate = noteDirectory
        } else if raw.hasPrefix("./") {
            let sub = String(raw.dropFirst(2)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            candidate = sub.isEmpty ? noteDirectory : noteDirectory.appendingPathComponent(sub, isDirectory: true)
        } else {
            let sub = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            candidate = sub.isEmpty ? vaultURL : vaultURL.appendingPathComponent(sub, isDirectory: true)
        }
        let resolved = candidate.standardizedFileURL
        guard Self.isInside(resolved, directory: vaultURL.standardizedFileURL) else {
            return noteDirectory
        }
        return resolved
    }

    /// Formats a Markdown or Wikilink image reference matching Obsidian's link preferences.
    func imageLink(for fileURL: URL, alt: String, vaultURL: URL, noteDirectory: URL) -> String {
        let fileName = fileURL.lastPathComponent
        let vaultRelative = Self.relativePath(from: vaultURL.standardizedFileURL, to: fileURL.standardizedFileURL)
        let noteRelative = Self.relativePath(from: noteDirectory.standardizedFileURL, to: fileURL.standardizedFileURL)

        if useMarkdownLinks {
            let target = newLinkFormat == "absolute" ? vaultRelative : noteRelative
            let encoded = Self.encodeMarkdownPath(target)
            let safeAlt = alt.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "]", with: "\\]")
            return "![\(safeAlt)](\(encoded))"
        }

        let target: String
        switch newLinkFormat {
        case "absolute": target = vaultRelative
        case "relative": target = noteRelative
        default: target = fileName
        }
        return "![[\(target)]]"
    }

    static func isInside(_ url: URL, directory: URL) -> Bool {
        let base = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        return url.path == directory.path || url.path.hasPrefix(base)
    }

    static func relativePath(from base: URL, to target: URL) -> String {
        let baseParts = base.standardizedFileURL.pathComponents
        let targetParts = target.standardizedFileURL.pathComponents
        var common = 0
        while common < baseParts.count && common < targetParts.count && baseParts[common] == targetParts[common] {
            common += 1
        }
        let up = Array(repeating: "..", count: baseParts.count - common)
        let down = targetParts[common...]
        return (up + down).joined(separator: "/")
    }

    private static func encodeMarkdownPath(_ path: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: " ()<>[]")
        return path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
    }
}

/// Output produced by Defuddle running in the page's WebView.
struct ExtractedPage: Decodable, Sendable {
    let title: String
    let author: String
    let published: String
    let description: String
    let site: String
    let image: String
    let url: String
    let content: String
}

/// Finds Markdown images and inline HTML `<img>` tags outside code blocks and inline code spans,
/// then rewrites them using downloaded local paths.
enum MarkdownImageRewriter {
    struct Match: Sendable {
        let range: Range<String.Index>
        let url: String
        let alt: String
    }

    /// Scans `markdown` and returns all image references whose URL is http(s)://, in document order.
    static func findImages(in markdown: String) -> [Match] {
        var matches: [Match] = []
        var i = markdown.startIndex
        let end = markdown.endIndex
        var atLineStart = true
        var activeFence: (char: Character, count: Int)?

        while i < end {
            if atLineStart {
                // Allow up to 3 leading spaces before a fenced code block delimiter.
                var j = i
                var spaces = 0
                while j < end && markdown[j] == " " && spaces < 3 {
                    j = markdown.index(after: j)
                    spaces += 1
                }
                if j < end && (markdown[j] == "`" || markdown[j] == "~") {
                    let fenceChar = markdown[j]
                    var count = 0
                    var k = j
                    while k < end && markdown[k] == fenceChar {
                        k = markdown.index(after: k)
                        count += 1
                    }
                    if count >= 3 {
                        if let fence = activeFence {
                            if fence.char == fenceChar && count >= fence.count {
                                // Closing fence must only have trailing whitespace until newline.
                                var rest = k
                                while rest < end && markdown[rest] != "\n" && markdown[rest].isWhitespace {
                                    rest = markdown.index(after: rest)
                                }
                                if rest == end || markdown[rest] == "\n" {
                                    activeFence = nil
                                    i = rest < end ? markdown.index(after: rest) : end
                                    atLineStart = true
                                    continue
                                }
                            }
                        } else {
                            // Opening backtick fence cannot contain backticks in its info string.
                            var lineEnd = k
                            var hasBacktick = false
                            while lineEnd < end && markdown[lineEnd] != "\n" {
                                if fenceChar == "`" && markdown[lineEnd] == "`" { hasBacktick = true }
                                lineEnd = markdown.index(after: lineEnd)
                            }
                            if !hasBacktick {
                                activeFence = (fenceChar, count)
                                i = lineEnd < end ? markdown.index(after: lineEnd) : end
                                atLineStart = true
                                continue
                            }
                        }
                    }
                }
            }

            if activeFence != nil {
                if markdown[i] == "\n" {
                    atLineStart = true
                } else {
                    atLineStart = false
                }
                i = markdown.index(after: i)
                continue
            }

            let ch = markdown[i]
            if ch == "\n" {
                atLineStart = true
                i = markdown.index(after: i)
                continue
            }
            atLineStart = false

            // Skip backslash escapes; a trailing `\` before `\n` is a Markdown hard break, so the next char starts a new line.
            if ch == "\\" {
                let next = markdown.index(after: i)
                if next < end {
                    atLineStart = markdown[next] == "\n"
                    i = markdown.index(after: next)
                } else {
                    i = end
                }
                continue
            }

            // Skip inline code spans (`...`).
            if ch == "`" {
                var ticks = 0
                var k = i
                while k < end && markdown[k] == "`" {
                    k = markdown.index(after: k)
                    ticks += 1
                }
                if let closeEnd = findClosingBackticks(in: markdown, from: k, count: ticks) {
                    i = closeEnd
                    continue
                }
                i = k
                continue
            }

            // Markdown image: ![alt](url "optional title")
            if ch == "!" {
                let next = markdown.index(after: i)
                if next < end && markdown[next] == "[",
                   let parsed = parseMarkdownImage(in: markdown, from: i) {
                    if isHTTPURL(parsed.url) {
                        matches.append(parsed)
                    }
                    i = parsed.range.upperBound
                    continue
                }
            }

            // Raw HTML <img ...> tag that Defuddle occasionally preserves (e.g. inside tables).
            if ch == "<", let parsed = parseHTMLImage(in: markdown, from: i) {
                if isHTTPURL(parsed.url) {
                    matches.append(parsed)
                }
                i = parsed.range.upperBound
                continue
            }

            i = markdown.index(after: i)
        }

        return matches
    }

    static func rewrite(_ markdown: String, replacements: [(Range<String.Index>, String)]) -> String {
        guard !replacements.isEmpty else { return markdown }
        var output = ""
        var cursor = markdown.startIndex
        for (range, replacement) in replacements {
            output.append(contentsOf: markdown[cursor..<range.lowerBound])
            output.append(replacement)
            cursor = range.upperBound
        }
        output.append(contentsOf: markdown[cursor..<markdown.endIndex])
        return output
    }

    private static func findClosingBackticks(in s: String, from start: String.Index, count: Int) -> String.Index? {
        var i = start
        let end = s.endIndex
        while i < end {
            if s[i] == "`" {
                var k = i
                var run = 0
                while k < end && s[k] == "`" {
                    k = s.index(after: k)
                    run += 1
                }
                if run == count { return k }
                i = k
            } else {
                i = s.index(after: i)
            }
        }
        return nil
    }

    private static func parseMarkdownImage(in s: String, from start: String.Index) -> Match? {
        let end = s.endIndex
        let altStart = s.index(start, offsetBy: 2)  // after "!["
        var i = altStart
        var bracketDepth = 1
        while i < end && bracketDepth > 0 {
            let c = s[i]
            if c == "\\" {
                let next = s.index(after: i)
                i = next < end ? s.index(after: next) : end
                continue
            }
            if c == "[" { bracketDepth += 1 }
            else if c == "]" { bracketDepth -= 1 }
            if bracketDepth > 0 { i = s.index(after: i) }
        }
        guard bracketDepth == 0, i < end else { return nil }
        let alt = String(s[altStart..<i])
        let afterBracket = s.index(after: i)
        guard afterBracket < end, s[afterBracket] == "(" else { return nil }

        var j = s.index(after: afterBracket)
        while j < end && s[j].isWhitespace { j = s.index(after: j) }
        guard j < end else { return nil }

        let url: String
        if s[j] == "<" {
            let urlStart = s.index(after: j)
            var k = urlStart
            while k < end && s[k] != ">" && s[k] != "\n" {
                if s[k] == "\\" {
                    let next = s.index(after: k)
                    k = next < end ? s.index(after: next) : end
                    continue
                }
                k = s.index(after: k)
            }
            guard k < end, s[k] == ">" else { return nil }
            url = String(s[urlStart..<k]).trimmingCharacters(in: .whitespacesAndNewlines)
            j = s.index(after: k)
        } else {
            let urlStart = j
            var parenDepth = 0
            while j < end {
                let c = s[j]
                if c == "\\" {
                    let next = s.index(after: j)
                    j = next < end ? s.index(after: next) : end
                    continue
                }
                if c.isWhitespace { break }
                if c == "(" {
                    parenDepth += 1
                } else if c == ")" {
                    if parenDepth == 0 { break }
                    parenDepth -= 1
                }
                j = s.index(after: j)
            }
            url = String(s[urlStart..<j])
        }

        while j < end && s[j].isWhitespace { j = s.index(after: j) }
        // Optional title: "..." or '...' or (...)
        if j < end && (s[j] == "\"" || s[j] == "'" || s[j] == "(") {
            let closeChar: Character = s[j] == "(" ? ")" : s[j]
            j = s.index(after: j)
            while j < end && s[j] != closeChar {
                if s[j] == "\\" {
                    let next = s.index(after: j)
                    j = next < end ? s.index(after: next) : end
                    continue
                }
                j = s.index(after: j)
            }
            guard j < end, s[j] == closeChar else { return nil }
            j = s.index(after: j)
            while j < end && s[j].isWhitespace { j = s.index(after: j) }
        }

        guard j < end, s[j] == ")" else { return nil }
        let rangeEnd = s.index(after: j)
        guard !url.isEmpty else { return nil }
        let cleanedURL = decodeBasicEntities(unescapeMarkdownDestination(url))
        return Match(range: start..<rangeEnd, url: cleanedURL, alt: alt)
    }

    private static func parseHTMLImage(in s: String, from start: String.Index) -> Match? {
        let end = s.endIndex
        let remaining = s[start..<end]
        guard remaining.prefix(4).lowercased() == "<img",
              let afterName = s.index(start, offsetBy: 4, limitedBy: end),
              afterName < end,
              s[afterName].isWhitespace || s[afterName] == "/" || s[afterName] == ">"
        else {
            return nil
        }

        // Find the closing `>` respecting quoted attribute values.
        var i = afterName
        var quote: Character?
        while i < end {
            let c = s[i]
            if let q = quote {
                if c == q { quote = nil }
            } else if c == "\"" || c == "'" {
                quote = c
            } else if c == ">" {
                break
            }
            i = s.index(after: i)
        }
        guard i < end, s[i] == ">" else { return nil }
        let tagEnd = s.index(after: i)
        let tag = String(s[start..<tagEnd])
        guard let src = extractHTMLAttribute("src", from: tag), !src.isEmpty else { return nil }
        let alt = extractHTMLAttribute("alt", from: tag) ?? ""
        return Match(range: start..<tagEnd, url: decodeBasicEntities(src), alt: decodeBasicEntities(alt))
    }

    private static func extractHTMLAttribute(_ name: String, from tag: String) -> String? {
        let pattern = "(?i)(?:^|[\\s/])\(NSRegularExpression.escapedPattern(for: name))\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+?)(?=\\s|/?>))"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag))
        else { return nil }
        for group in 1...3 {
            if let range = Range(match.range(at: group), in: tag) {
                return String(tag[range])
            }
        }
        return nil
    }

    private static func unescapeMarkdownDestination(_ value: String) -> String {
        let punctuation = CharacterSet(charactersIn: "!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~")
        var result = ""
        result.reserveCapacity(value.count)
        var i = value.startIndex
        let end = value.endIndex
        while i < end {
            if value[i] == "\\" {
                let next = value.index(after: i)
                if next < end,
                   value[next].unicodeScalars.count == 1,
                   let scalar = value[next].unicodeScalars.first,
                   punctuation.contains(scalar) {
                    result.append(value[next])
                    i = value.index(after: next)
                    continue
                }
            }
            result.append(value[i])
            i = value.index(after: i)
        }
        return result
    }

    private static func decodeBasicEntities(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }

    private static func isHTTPURL(_ value: String) -> Bool {
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }
}

/// Clips the article shown in a `WKWebView` into Obsidian using Defuddle, optionally downloading
/// external images into the vault's attachment folder before opening the created note in Obsidian.
@MainActor
final class ObsidianClipper {
    enum ClipError: LocalizedError {
        case noPage
        case missingBundle
        case extractionFailed(String)
        case invalidVault
        case obsidianNotOpened(notePath: String)
        case obsidianNotOpenedFromClipboard

        var errorDescription: String? {
            switch self {
            case .noPage:
                return String(localized: "There is no web page open to clip.")
            case .missingBundle:
                return String(localized: "Defuddle script was not found in the app bundle.")
            case .extractionFailed(let detail):
                return String(localized: "Couldn’t extract the article (\(detail)).")
            case .invalidVault:
                return String(localized: "The configured Obsidian vault folder couldn’t be found.")
            case .obsidianNotOpened(let notePath):
                return String(localized: "The note was saved to \(notePath), but Obsidian couldn’t be opened.")
            case .obsidianNotOpenedFromClipboard:
                return String(localized: "The article was copied to the clipboard, but Obsidian couldn’t be opened.")
            }
        }
    }

    private static var cachedDefuddleScript: String?
    private(set) var isClipping = false
    var onStateChange: (() -> Void)?

    func clip(webView: WKWebView, fallbackArticle: Article?, in window: NSWindow) {
        guard !isClipping else { return }
        guard let pageURL = webView.url, let scheme = pageURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            showError(ClipError.noPage, in: window)
            return
        }

        let settings = ObsidianSettings.load()
        if settings.vaultURL == nil {
            showSettings(in: window, forFirstClip: true) { [weak self] saved in
                guard let self, saved else { return }
                self.performClip(webView: webView, pageURL: pageURL, fallbackArticle: fallbackArticle, settings: ObsidianSettings.load(), in: window)
            }
            return
        }

        performClip(webView: webView, pageURL: pageURL, fallbackArticle: fallbackArticle, settings: settings, in: window)
    }

    func showSettings(in window: NSWindow, forFirstClip: Bool = false, completion: ((Bool) -> Void)? = nil) {
        let current = ObsidianSettings.load()
        var chosenPath = current.vaultPath

        let alert = NSAlert()
        alert.messageText = String(localized: "Obsidian Settings")
        alert.informativeText = forFirstClip
            ? String(localized: "Choose your Obsidian vault folder to save clipped notes and download their images automatically.")
            : String(localized: "Fount saves clipped notes into your Obsidian vault and opens them in Obsidian.")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 118))

        let vaultLabel = NSTextField(labelWithString: String(localized: "Vault:"))
        vaultLabel.alignment = .right
        vaultLabel.frame = NSRect(x: 0, y: 88, width: 76, height: 22)

        let vaultPathField = NSTextField(labelWithString: Self.displayPath(chosenPath))
        vaultPathField.lineBreakMode = .byTruncatingMiddle
        vaultPathField.textColor = chosenPath.isEmpty ? .secondaryLabelColor : .labelColor
        vaultPathField.frame = NSRect(x: 84, y: 88, width: 204, height: 22)

        let chooseButton = NSButton(title: String(localized: "Choose…"), target: nil, action: nil)
        chooseButton.bezelStyle = .rounded
        chooseButton.frame = NSRect(x: 294, y: 85, width: 86, height: 28)

        let folderLabel = NSTextField(labelWithString: String(localized: "Folder:"))
        folderLabel.alignment = .right
        folderLabel.frame = NSRect(x: 0, y: 50, width: 76, height: 22)

        let folderField = NSTextField(frame: NSRect(x: 84, y: 48, width: 296, height: 24))
        folderField.placeholderString = ObsidianSettings.defaultFolder
        folderField.stringValue = current.folder

        let downloadCheckbox = NSButton(
            checkboxWithTitle: String(localized: "Download images into the vault"),
            target: nil, action: nil
        )
        downloadCheckbox.state = current.downloadImages ? .on : .off
        downloadCheckbox.frame = NSRect(x: 84, y: 12, width: 296, height: 22)

        let pickerHandler = ClosureAction {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = String(localized: "Select Vault")
            if !chosenPath.isEmpty {
                panel.directoryURL = URL(fileURLWithPath: chosenPath, isDirectory: true)
            }
            if panel.runModal() == .OK, let url = panel.url {
                chosenPath = url.path
                vaultPathField.stringValue = Self.displayPath(chosenPath)
                vaultPathField.textColor = .labelColor
            }
        }
        chooseButton.target = pickerHandler
        chooseButton.action = #selector(ClosureAction.invoke)
        objc_setAssociatedObject(chooseButton, &ClosureAction.key, pickerHandler, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        for view in [vaultLabel, vaultPathField, chooseButton, folderLabel, folderField, downloadCheckbox] {
            container.addSubview(view)
        }
        alert.accessoryView = container

        let primaryTitle = forFirstClip ? String(localized: "Save and Clip") : String(localized: "Save")
        alert.addButton(withTitle: primaryTitle)
        alert.addButton(withTitle: String(localized: "Cancel"))

        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                guard response == .alertFirstButtonReturn else {
                    completion?(false)
                    return
                }
                let updated = ObsidianSettings(
                    vaultPath: chosenPath,
                    folder: folderField.stringValue,
                    downloadImages: downloadCheckbox.state == .on
                )
                updated.save()
                completion?(true)
            }
        }
    }

    private func performClip(webView: WKWebView, pageURL: URL, fallbackArticle: Article?, settings: ObsidianSettings, in window: NSWindow) {
        isClipping = true
        onStateChange?()

        Task {
            defer {
                isClipping = false
                onStateChange?()
            }
            do {
                let extracted = try await Self.extractPage(from: webView)
                let fallbackTitle = fallbackArticle?.link == pageURL.absoluteString ? fallbackArticle?.title : nil
                let fallbackDate = fallbackArticle?.link == pageURL.absoluteString ? fallbackArticle?.date : nil

                if let vaultURL = settings.vaultURL {
                    var isDir: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: vaultURL.path, isDirectory: &isDir), isDir.boolValue else {
                        throw ClipError.invalidVault
                    }
                    let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
                    let userAgent = webView.customUserAgent
                    let filterAds = ContentBlocker.shared.isEnabled
                    let noteURL = try await Self.writeToVault(
                        extracted: extracted,
                        pageURL: pageURL,
                        fallbackTitle: fallbackTitle,
                        fallbackDate: fallbackDate,
                        vaultURL: vaultURL,
                        folder: settings.normalizedFolder,
                        downloadImages: settings.downloadImages,
                        filterAds: filterAds,
                        cookies: cookies,
                        userAgent: userAgent
                    )
                    guard Self.openInObsidian(noteURL: noteURL) else {
                        throw ClipError.obsidianNotOpened(notePath: noteURL.path)
                    }
                } else {
                    // Fallback when the user clears the vault path: use obsidian://new with clipboard.
                    let body = ContentBlocker.shared.isEnabled
                        ? Self.stripAdImages(from: extracted.content, pageURL: pageURL)
                        : extracted.content
                    let note = Self.buildNote(
                        extracted: extracted,
                        pageURL: pageURL,
                        fallbackTitle: fallbackTitle,
                        fallbackDate: fallbackDate,
                        body: body
                    )
                    let fileName = Self.safeFileName(note.title)
                    let filePath = settings.normalizedFolder.isEmpty ? fileName : "\(settings.normalizedFolder)/\(fileName)"
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(note.markdown, forType: .string)
                    guard Self.openNewInObsidian(filePath: filePath) else {
                        throw ClipError.obsidianNotOpenedFromClipboard
                    }
                }
            } catch {
                showError(error, in: window)
            }
        }
    }

    nonisolated static let extractScript = """
        const marked = [];
        // Tag ad elements temporarily with `data-ad-wrapper`, which Defuddle's EXACT_SELECTORS
        // strips unconditionally from its internal clone while keeping `document` live so
        // `findSmallImages`, mobile styles, and `flattenShadowRoots` all work normally.
        const markRemove = (el) => {
          if (!el || el.hasAttribute("data-ad-wrapper")) return;
          if (el.matches("html, body, article, main")) return;
          el.setAttribute("data-ad-wrapper", "");
          marked.push(el);
        };
        const pageHost = location.hostname.toLowerCase();
        const isAdHost = (rawUrl) => {
          if (!rawUrl) return false;
          try {
            const u = new URL(rawUrl, location.href);
            const p = u.pathname.toLowerCase();
            if (p.includes("/pagead/") || p.includes("/adsense/") || p.includes("/doubleclick/")) return true;
            const host = u.hostname.toLowerCase();
            if (host === pageHost) return false;
            for (const d of adDomains) {
              if (host === d || host.endsWith("." + d)) return true;
            }
          } catch {}
          return false;
        };
        const lazyAttrs = ["data-src", "data-original", "data-lazy-src", "data-srcset", "data-lazy-srcset", "data-actualsrc", "srcset"];
        const hasLazySource = (img) =>
          lazyAttrs.some((attr) => Boolean((img.getAttribute(attr) || "").trim()))
          || Boolean(img.closest("picture")?.querySelector("source[srcset]"));
        try {
          if (filterAds) {
            // 1. Mark all elements matched by the content blocker's ad selectors.
            for (const sel of hideSelectors) {
              try {
                for (const el of document.querySelectorAll(sel)) markRemove(el);
              } catch {}
            }
            // 2. Mark ad iframes and tracking pixels / ad-hosted images (without removing lazy-load placeholders).
            for (const iframe of document.querySelectorAll("iframe")) {
              if (isAdHost(iframe.src) || /google_ads|doubleclick|adframe/i.test(iframe.id + " " + iframe.name)) {
                markRemove(iframe);
              }
            }
            for (const img of document.querySelectorAll("img")) {
              const lazy = hasLazySource(img);
              const w = img.naturalWidth || Number(img.getAttribute("width")) || 0;
              const h = img.naturalHeight || Number(img.getAttribute("height")) || 0;
              const isPixel = !lazy && (w > 0 && w <= 3 && h > 0 && h <= 3);
              const realSrc = img.getAttribute("data-src") || img.getAttribute("data-original")
                || img.getAttribute("data-lazy-src") || img.currentSrc || img.getAttribute("src");
              if (isPixel || isAdHost(realSrc)) {
                markRemove(img);
              }
            }
            // 3. Mark affiliate banner links pointing to ad/affiliate networks.
            for (const a of document.querySelectorAll("a[href]")) {
              if (!isAdHost(a.getAttribute("href"))) continue;
              const textLen = (a.textContent || "").trim().length;
              if (a.querySelector("img") || textLen <= 80) {
                markRemove(a);
              }
            }
            // 4. Mark small self-contained containers explicitly labeled as ads/sponsored.
            // Avoid ambiguous two-letter abbreviations (like PR / AD) that appear in tech articles.
            const adLabelRe = /^(?:広告|スポンサー|スポンサーリンク|Sponsored|Advertisement|Promoted)$/i;
            for (const el of document.querySelectorAll("span, div, p, small, strong, label")) {
              if (el.children.length > 0) continue;
              const label = (el.textContent || "").trim();
              if (!adLabelRe.test(label)) continue;
              const box = el.parentElement?.closest("aside, section, div, figure");
              if (box && !box.matches("article, main, body, html") && !box.querySelector("article, main")) {
                const boxTextLen = (box.textContent || "").trim().length;
                if (boxTextLen < 250) markRemove(box);
              }
            }
          }
          const defuddle = new Defuddle(document, {
            url: location.href,
            markdown: true,
            useAsync: true
          });
          const result = await defuddle.parseAsync();
          return JSON.stringify({
            title: result.title || document.title || "",
            author: result.author || "",
            published: result.published || "",
            description: result.description || "",
            site: result.site || "",
            image: result.image || "",
            url: location.href,
            content: result.content || ""
          });
        } finally {
          for (const el of marked) el.removeAttribute("data-ad-wrapper");
        }
        """

    static func extractPage(from webView: WKWebView) async throws -> ExtractedPage {
        let defuddleJS = try Self.loadDefuddleScript()
        // Load Defuddle into the isolated content world once per document load.
        let loaded = try await webView.evaluateJavaScript("typeof globalThis.Defuddle === 'function'", in: nil, contentWorld: .defaultClient) as? Bool
        if loaded != true {
            _ = try await webView.evaluateJavaScript(defuddleJS, in: nil, contentWorld: .defaultClient)
        }

        let raw = try await webView.callAsyncJavaScript(
            Self.extractScript,
            arguments: [
                "filterAds": ContentBlocker.shared.isEnabled,
                "adDomains": ContentBlocker.adDomains,
                "hideSelectors": ContentBlocker.hideSelectors,
            ],
            in: nil,
            contentWorld: .defaultClient
        )
        guard let jsonString = raw as? String, let data = jsonString.data(using: .utf8) else {
            throw ClipError.extractionFailed("empty result")
        }
        return try JSONDecoder().decode(ExtractedPage.self, from: data)
    }

    private static func loadDefuddleScript() throws -> String {
        if let cached = cachedDefuddleScript { return cached }
        guard let url = Bundle.main.url(forResource: "defuddle.full", withExtension: "js"),
              let script = try? String(contentsOf: url, encoding: .utf8)
        else {
            throw ClipError.missingBundle
        }
        cachedDefuddleScript = script
        return script
    }

    // MARK: - Nonisolated Vault Write & Image Download

    private nonisolated static func writeToVault(
        extracted: ExtractedPage,
        pageURL: URL,
        fallbackTitle: String?,
        fallbackDate: Date?,
        vaultURL: URL,
        folder: String,
        downloadImages: Bool,
        filterAds: Bool,
        cookies: [HTTPCookie],
        userAgent: String?
    ) async throws -> URL {
        let noteDirectory: URL
        if folder.isEmpty {
            noteDirectory = vaultURL
        } else {
            let candidate = vaultURL.appendingPathComponent(folder, isDirectory: true).standardizedFileURL
            noteDirectory = ObsidianVaultConfig.isInside(candidate, directory: vaultURL) ? candidate : vaultURL
        }
        try FileManager.default.createDirectory(at: noteDirectory, withIntermediateDirectories: true)

        var body = extracted.content
        if filterAds {
            body = stripAdImages(from: body, pageURL: pageURL)
        }
        if downloadImages {
            let vaultConfig = ObsidianVaultConfig.load(from: vaultURL)
            let attachmentDir = vaultConfig.attachmentDirectory(vaultURL: vaultURL, noteDirectory: noteDirectory)
            body = await downloadAndRewriteImages(
                in: body,
                referer: pageURL,
                vaultURL: vaultURL,
                noteDirectory: noteDirectory,
                attachmentDir: attachmentDir,
                vaultConfig: vaultConfig,
                filterAds: filterAds,
                cookies: cookies,
                userAgent: userAgent
            )
        }

        let note = buildNote(
            extracted: extracted,
            pageURL: pageURL,
            fallbackTitle: fallbackTitle,
            fallbackDate: fallbackDate,
            body: body
        )
        let baseName = safeFileName(note.title)
        let noteURL = uniqueNoteURL(in: noteDirectory, baseName: baseName)
        try note.markdown.write(to: noteURL, atomically: true, encoding: .utf8)
        return noteURL
    }

    nonisolated static func stripAdImages(from markdown: String, pageURL: URL? = nil) -> String {
        let matches = MarkdownImageRewriter.findImages(in: markdown)
        let removals = matches
            .filter { ContentBlocker.isAdURL($0.url, pageURL: pageURL) }
            .map { ($0.range, "") }
        return MarkdownImageRewriter.rewrite(markdown, replacements: removals)
    }

    private nonisolated static func downloadAndRewriteImages(
        in markdown: String,
        referer: URL,
        vaultURL: URL,
        noteDirectory: URL,
        attachmentDir: URL,
        vaultConfig: ObsidianVaultConfig,
        filterAds: Bool,
        cookies: [HTTPCookie],
        userAgent: String?
    ) async -> String {
        let matches = MarkdownImageRewriter.findImages(in: markdown)
        guard !matches.isEmpty else { return markdown }

        var uniqueURLs: [String] = []
        var seen: Set<String> = []
        for match in matches where seen.insert(match.url).inserted {
            uniqueURLs.append(match.url)
        }

        // Use an ephemeral URLSession populated with the WebView's cookies so Foundation handles
        // RFC 6265 scoping (host-only, path boundaries, Secure, expiry, and cross-domain redirects).
        let session = makeImageSession(cookies: cookies)
        defer { session.finishTasksAndInvalidate() }

        // Download up to 5 images concurrently without blocking the main thread.
        enum FetchOutcome: Sendable {
            case image(Data, String)
            case trackingPixel
        }
        var outcomes: [String: FetchOutcome] = [:]
        let maxConcurrent = 5
        await withTaskGroup(of: (String, FetchOutcome?).self) { group in
            var iterator = uniqueURLs.makeIterator()
            for _ in 0..<min(maxConcurrent, uniqueURLs.count) {
                if let urlString = iterator.next() {
                    group.addTask {
                        guard let (data, ext) = await fetchImage(urlString: urlString, referer: referer, session: session, userAgent: userAgent) else {
                            return (urlString, nil)
                        }
                        if filterAds && isTrackingPixel(data: data) {
                            return (urlString, .trackingPixel)
                        }
                        return (urlString, .image(data, ext))
                    }
                }
            }
            while let (urlString, result) = await group.next() {
                if let result { outcomes[urlString] = result }
                if let nextURL = iterator.next() {
                    group.addTask {
                        guard let (data, ext) = await fetchImage(urlString: nextURL, referer: referer, session: session, userAgent: userAgent) else {
                            return (nextURL, nil)
                        }
                        if filterAds && isTrackingPixel(data: data) {
                            return (nextURL, .trackingPixel)
                        }
                        return (nextURL, .image(data, ext))
                    }
                }
            }
        }

        guard !outcomes.isEmpty else { return markdown }

        // Save each downloaded image once, preserving document order for deterministic filenames.
        var savedFiles: [String: URL] = [:]
        var trackingPixels: Set<String> = []
        var createdDir = false
        for urlString in uniqueURLs {
            guard let outcome = outcomes[urlString] else { continue }
            switch outcome {
            case .trackingPixel:
                trackingPixels.insert(urlString)
            case .image(let data, let ext):
                guard let url = URL(string: urlString) else { continue }
                if !createdDir {
                    do {
                        try FileManager.default.createDirectory(at: attachmentDir, withIntermediateDirectories: true)
                        createdDir = true
                    } catch {
                        return markdown
                    }
                }
                let baseName = imageBaseName(for: url)
                if let fileURL = saveUniqueAttachment(data: data, in: attachmentDir, baseName: baseName, ext: ext) {
                    savedFiles[urlString] = fileURL
                }
            }
        }

        var replacements: [(Range<String.Index>, String)] = []
        for match in matches {
            if trackingPixels.contains(match.url) {
                replacements.append((match.range, ""))
            } else if let fileURL = savedFiles[match.url] {
                let link = vaultConfig.imageLink(for: fileURL, alt: match.alt, vaultURL: vaultURL, noteDirectory: noteDirectory)
                replacements.append((match.range, link))
            }
        }
        return MarkdownImageRewriter.rewrite(markdown, replacements: replacements)
    }

    private nonisolated static func isTrackingPixel(data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int
        else { return false }
        return width <= 3 && height <= 3
    }

    nonisolated static func makeImageSession(cookies: [HTTPCookie]) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        if let storage = config.httpCookieStorage {
            for cookie in cookies {
                storage.setCookie(cookie)
            }
        }
        return URLSession(configuration: config)
    }

    private nonisolated static func fetchImage(
        urlString: String,
        referer: URL,
        session: URLSession,
        userAgent: String?
    ) async -> (Data, String)? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer")
        request.setValue("image/avif,image/webp,image/png,image/jpeg,image/gif,image/svg+xml,image/*;q=0.8,*/*;q=0.5", forHTTPHeaderField: "Accept")
        if let userAgent, !userAgent.isEmpty {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            guard !data.isEmpty, data.count <= 25 * 1024 * 1024 else { return nil }

            let mime = http.mimeType?.lowercased() ?? ""
            if mime.hasPrefix("text/html") || mime.hasPrefix("application/json") { return nil }

            let ext = detectImageExtension(data: data, mimeType: mime, url: url)
            guard let ext else { return nil }
            return (data, ext)
        } catch {
            return nil
        }
    }

    private nonisolated static func detectImageExtension(data: Data, mimeType: String, url: URL) -> String? {
        // 1. Inspect magic bytes first so CDN-rewritten formats (e.g. WebP served at .jpg) get accurate extensions.
        let bytes = [UInt8](data.prefix(16))
        if bytes.count >= 8 && bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47 {
            return "png"
        }
        if bytes.count >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
            return "jpg"
        }
        if bytes.count >= 6 && bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x38 {
            return "gif"
        }
        if bytes.count >= 12 && bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46
            && bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50 {
            return "webp"
        }
        if bytes.count >= 12 && bytes[4] == 0x66 && bytes[5] == 0x74 && bytes[6] == 0x79 && bytes[7] == 0x70 {
            let brand = String(bytes: bytes[8..<12], encoding: .ascii)?.lowercased() ?? ""
            if brand == "avif" || brand == "avis" { return "avif" }
            if brand == "heic" || brand == "heix" || brand == "mif1" { return "heic" }
        }
        if bytes.count >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D {
            return "bmp"
        }
        if bytes.count >= 4 && bytes[0] == 0x00 && bytes[1] == 0x00 && bytes[2] == 0x01 && bytes[3] == 0x00 {
            return "ico"
        }
        if let head = String(data: data.prefix(512), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           head.hasPrefix("<svg") || (head.hasPrefix("<?xml") && head.contains("<svg")) {
            return "svg"
        }

        // 2. Fall back to HTTP Content-Type when it explicitly indicates an image.
        switch mimeType {
        case "image/png": return "png"
        case "image/jpeg", "image/jpg": return "jpg"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        case "image/svg+xml": return "svg"
        case "image/avif": return "avif"
        case "image/bmp": return "bmp"
        case "image/x-icon", "image/vnd.microsoft.icon": return "ico"
        case "image/tiff": return "tiff"
        default: break
        }

        // 3. Only accept URL extension when Content-Type was generic (octet-stream or missing).
        if mimeType.isEmpty || mimeType == "application/octet-stream" || mimeType.hasPrefix("image/") {
            let ext = url.pathExtension.lowercased()
            let known: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "svg", "avif", "bmp", "ico", "tiff"]
            if known.contains(ext) { return ext == "jpeg" ? "jpg" : ext }
        }
        return nil
    }

    private nonisolated static func imageBaseName(for url: URL) -> String {
        let raw = url.deletingPathExtension().lastPathComponent
        let sanitized = safeFileName(raw, fallback: "image", maxUTF8Bytes: 100)
        return sanitized
    }

    private nonisolated static func saveUniqueAttachment(data: Data, in directory: URL, baseName: String, ext: String) -> URL? {
        let fm = FileManager.default
        for index in 0..<1000 {
            let name = index == 0 ? "\(baseName).\(ext)" : "\(baseName) \(index).\(ext)"
            let candidate = directory.appendingPathComponent(name)
            if fm.fileExists(atPath: candidate.path) {
                // Reuse the existing file when clipping the exact same image again.
                if let attrs = try? fm.attributesOfItem(atPath: candidate.path),
                   let size = attrs[.size] as? NSNumber, size.intValue == data.count,
                   let existing = try? Data(contentsOf: candidate), existing == data {
                    return candidate
                }
                continue
            }
            do {
                try data.write(to: candidate, options: .atomic)
                return candidate
            } catch {
                return nil
            }
        }
        return nil
    }

    private nonisolated static func uniqueNoteURL(in directory: URL, baseName: String) -> URL {
        let fm = FileManager.default
        for index in 0..<1000 {
            let name = index == 0 ? "\(baseName).md" : "\(baseName) \(index).md"
            let candidate = directory.appendingPathComponent(name)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return directory.appendingPathComponent("\(baseName)-\(UUID().uuidString.prefix(8)).md")
    }

    // MARK: - Note Formatting (Obsidian Web Clipper Default Template)

    private nonisolated static func buildNote(
        extracted: ExtractedPage,
        pageURL: URL,
        fallbackTitle: String?,
        fallbackDate: Date?,
        body: String
    ) -> (title: String, markdown: String) {
        let title = [extracted.title, fallbackTitle ?? "", pageURL.host ?? "Untitled"]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? "Untitled"

        let sourceURL = extracted.url.isEmpty ? pageURL.absoluteString : extracted.url
        let published = normalizeDate(extracted.published) ?? fallbackDate.map(formatLocalDate)
        let created = formatLocalDate(Date())
        let authors = parseAuthors(extracted.author)
        let description = extracted.description.trimmingCharacters(in: .whitespacesAndNewlines)

        var lines: [String] = ["---"]
        lines.append("title: \"\(escapeYAML(title))\"")
        lines.append("source: \"\(escapeYAML(sourceURL))\"")
        if authors.isEmpty {
            lines.append("author:")
        } else {
            lines.append("author:")
            for author in authors {
                lines.append("  - \"[[\(escapeYAML(author))]]\"")
            }
        }
        lines.append(published.map { "published: \($0)" } ?? "published:")
        lines.append("created: \(created)")
        lines.append(description.isEmpty ? "description:" : "description: \"\(escapeYAML(description))\"")
        lines.append("tags:")
        lines.append("  - \"clippings\"")
        lines.append("---")

        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let markdown = trimmedBody.isEmpty
            ? lines.joined(separator: "\n") + "\n"
            : lines.joined(separator: "\n") + "\n\n" + trimmedBody + "\n"
        return (title, markdown)
    }

    private nonisolated static func escapeYAML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
    }

    private nonisolated static func parseAuthors(_ raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return trimmed
            .split(separator: ",")
            .map { part in
                part.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "[[", with: "")
                    .replacingOccurrences(of: "]]", with: "")
                    .replacingOccurrences(of: "[", with: "")
                    .replacingOccurrences(of: "]", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }
    }

    nonisolated static func normalizeDate(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: trimmed) { return formatLocalDate(date) }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: trimmed) { return formatLocalDate(date) }
        if let match = trimmed.range(of: #"^\d{4}-\d{2}-\d{2}"#, options: .regularExpression) {
            return String(trimmed[match])
        }
        return nil
    }

    private nonisolated static func formatLocalDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// Removes characters forbidden by macOS or Obsidian wikilinks and caps UTF-8 byte length.
    nonisolated static func safeFileName(_ raw: String, fallback: String = "Untitled", maxUTF8Bytes: Int = 180) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|#^[|]")
            .union(.controlCharacters)
            .union(.newlines)
        var cleaned = raw.unicodeScalars.map { forbidden.contains($0) ? " " : String($0) }.joined()
        cleaned = cleaned.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return fallback }

        var result = ""
        var byteCount = 0
        for char in cleaned {
            let size = char.utf8.count
            if byteCount + size > maxUTF8Bytes { break }
            result.append(char)
            byteCount += size
        }
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    // MARK: - Opening Obsidian

    private static func openInObsidian(noteURL: URL) -> Bool {
        guard let encodedPath = encodeURIValue(noteURL.path),
              let uri = URL(string: "obsidian://open?path=\(encodedPath)")
        else { return false }
        return NSWorkspace.shared.open(uri)
    }

    private static func openNewInObsidian(filePath: String) -> Bool {
        guard let encodedFile = encodeURIValue(filePath),
              let uri = URL(string: "obsidian://new?file=\(encodedFile)&clipboard=true")
        else { return false }
        return NSWorkspace.shared.open(uri)
    }

    private static func encodeURIValue(_ value: String) -> String? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return value.addingPercentEncoding(withAllowedCharacters: allowed)
    }

    private static func displayPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return String(localized: "Not selected") }
        return (trimmed as NSString).abbreviatingWithTildeInPath
    }

    private func showError(_ error: Error, in window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Couldn’t clip to Obsidian")
        alert.informativeText = error.localizedDescription
        alert.beginSheetModal(for: window)
    }
}

private final class ClosureAction: NSObject {
    nonisolated(unsafe) static var key: UInt8 = 0
    private let block: @MainActor () -> Void
    init(_ block: @escaping @MainActor () -> Void) { self.block = block }
    @MainActor @objc func invoke() { block() }
}
