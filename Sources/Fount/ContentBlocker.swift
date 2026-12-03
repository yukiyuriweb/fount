import Foundation
import WebKit

/// Blocks ad networks, trackers, and common ad containers in `WKWebView` using WebKit's native
/// `WKContentRuleList` engine (the same engine Safari Content Blockers use).
@MainActor
final class ContentBlocker {
    static let shared = ContentBlocker()

    private static let enabledKey = "blockAds"
    /// Bump the version suffix whenever the rule list changes so WebKit recompiles it.
    private static let ruleListIdentifier = "local.fount.adblock.v1"

    private var compiledList: WKContentRuleList?
    private var compilingTask: Task<WKContentRuleList?, Never>?

    var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.enabledKey) }
    }

    /// Starts compiling (or loading the cached) rule list early so it is ready before the first article loads.
    func prepare() {
        guard isEnabled else { return }
        _ = ruleListTask()
    }

    func apply(to controller: WKUserContentController) async {
        guard isEnabled else {
            controller.removeAllContentRuleLists()
            return
        }
        guard let list = await ruleListTask().value else { return }
        // Re-check after awaiting in case the user toggled it off meanwhile.
        guard isEnabled else {
            controller.removeAllContentRuleLists()
            return
        }
        controller.removeAllContentRuleLists()
        controller.add(list)
    }

    func remove(from controller: WKUserContentController) {
        controller.removeAllContentRuleLists()
    }

    private func ruleListTask() -> Task<WKContentRuleList?, Never> {
        if let compiledList {
            return Task { compiledList }
        }
        if let existing = compilingTask {
            return existing
        }
        let task = Task<WKContentRuleList?, Never> { [weak self] in
            let list = await Self.loadOrCompileRuleList()
            self?.compiledList = list
            self?.compilingTask = nil
            return list
        }
        compilingTask = task
        return task
    }

    static func loadOrCompileRuleList() async -> WKContentRuleList? {
        guard let store = WKContentRuleListStore.default() else { return nil }
        if let cached = try? await store.contentRuleList(forIdentifier: ruleListIdentifier) {
            return cached
        }
        guard let json = buildRulesJSON() else { return nil }
        do {
            return try await store.compileContentRuleList(forIdentifier: ruleListIdentifier, encodedContentRuleList: json)
        } catch {
            NSLog("Fount failed to compile content rule list: %@", error.localizedDescription)
            return nil
        }
    }

    /// Shared list of known ad/affiliate/tracker domains also used when filtering clipped image URLs.
    nonisolated static let adDomains: [String] = [
        // Google Ads / DoubleClick
        "doubleclick.net",
        "googlesyndication.com",
        "googleadservices.com",
        "googletagservices.com",
        "adservice.google.com",
        "adservice.google.co.jp",
        "imasdk.googleapis.com",
        "fundingchoicesmessages.google.com",
        // Amazon Ads
        "amazon-adsystem.com",
        "assoc-amazon.jp",
        "assoc-amazon.com",
        // Global SSP / DSP / Native Ads / Trackers
        "criteo.com",
        "criteo.net",
        "taboola.com",
        "outbrain.com",
        "mgid.com",
        "revcontent.com",
        "adnxs.com",
        "pubmatic.com",
        "rubiconproject.com",
        "openx.net",
        "casalemedia.com",
        "indexww.com",
        "smartadserver.com",
        "yieldmo.com",
        "sharethrough.com",
        "triplelift.com",
        "3lift.com",
        "teads.tv",
        "lijit.com",
        "sovrn.com",
        "media.net",
        "bidswitch.net",
        "adsrvr.org",
        "adform.net",
        "zemanta.com",
        "buysellads.com",
        "carbonads.com",
        "carbonads.net",
        "ethicalads.io",
        "adsafeprotected.com",
        "moatads.com",
        "scorecardresearch.com",
        "quantserve.com",
        "permutive.com",
        "connatix.com",
        "primis.tech",
        "ads-twitter.com",
        "cxense.com",
        "im-apps.net",
        // Japanese Ad Networks, Native Ads & Recommendation Widgets
        "yads.c.yimg.jp",
        "yads.yahoo.co.jp",
        "b92.yahoo.co.jp",
        "b97.yahoo.co.jp",
        "adingo.jp",
        "fluct.jp",
        "zucks.net",
        "zucks.net.zimg.jp",
        "genieesspv.jp",
        "gsspcln.jp",
        "gssprt.jp",
        "cpt.gt",
        "impact-ad.jp",
        "socdm.com",
        "microad.jp",
        "microad.net",
        "logly.co.jp",
        "popin.cc",
        "speee-ad.akamaized.net",
        "uzou.jp",
        "i-mobile.co.jp",
        "nend.net",
        "ad-stir.com",
        "taxel.jp",
        "fam-ad.com",
        "adlantis.jp",
        "flux-cdn.com",
        "bypass.jp",
        "fourmtagservices.com",
        "ad-generation.jp",
        "apvdr.com",
        "ad.gunosy.com",
        "ad.impress.co.jp",
        "ad.itmedia.co.jp",
        "ad.asahi.com",
        "ad.nikkei.com",
        "ad.hatena.ne.jp",
        "ad.qiita.com",
        "kauli.net",
        "kau.li",
        "amoad.com",
        "maist.jp",
        "glossom.co.jp",
        "admatrix.jp",
        "fout.jp",
        "ladsp.com",
        "adm.shinobi.jp",
        // Japanese Affiliate Networks (banners & tracking pixels)
        "a8.net",
        "ck.jp.ap.valuecommerce.com",
        "ad.jp.ap.valuecommerce.com",
        "aml.valuecommerce.com",
        "h.accesstrade.net",
        "imp.accesstrade.net",
        "t.felmat.net",
        "track.affiliate-b.com",
        "hb.afl.rakuten.co.jp",
        "xml.affiliate.rakuten.co.jp",
        "static.affiliate.rakuten.co.jp",
        "ad.linksynergy.com",
        "click.linksynergy.com",
        "i.moshimo.com",
        "af.moshimo.com",
        "rentracks.jp",
        "circuit.jp",
    ]

    /// Ad-specific CSS selectors kept strictly scoped so normal content classes (like `read-`, `head-`,
    /// `breadcrumb`, `download-`) are never hidden by accident.
    nonisolated static let hideSelectors: [String] = [
        // Google AdSense / GPT / Ad Manager
        "ins.adsbygoogle",
        "[id^=\"div-gpt-ad\"]",
        "[id^=\"google_ads_iframe\"]",
        "[data-ad-slot]",
        "[data-ad-client]",
        "[data-google-query-id]",
        "iframe[src*=\"googlesyndication\"]",
        "iframe[src*=\"doubleclick\"]",
        "iframe[id^=\"google_ads\"]",
        // Native ad & recommendation widgets
        "[id^=\"logly-lift\"]",
        "[class^=\"logly-lift\"]",
        ".logly-lift-ad",
        "[id^=\"popin\"]",
        "._popIn_recommend",
        ".popIn_recommend",
        "[id^=\"taboola-\"]",
        ".taboola-widget",
        "[id^=\"outbrain_\"]",
        ".OUTBRAIN",
        "[id^=\"geniee\"]",
        "[id^=\"fluct\"]",
        "[id^=\"imobile\"]",
        "[id^=\"microad\"]",
        ".microad-compass",
        "[id^=\"criteo\"]",
        ".criteo_ad",
        // Developer / tech site ad widgets
        "#carbonads",
        ".carbon-wrap",
        "[data-ea-publisher]",
        ".bsa-cpc",
        // Standard ad slot containers
        ".ad-container",
        ".ad-wrapper",
        ".ad-banner",
        ".ad-slot",
        ".ad-unit",
        ".ad-box",
        ".ad-area",
        ".ad-space",
        ".ad-block",
        ".ad-label",
        ".ad-infeed",
        ".infeed-ad",
        ".article-ad",
        ".in-article-ad",
        ".entry-ad",
        ".entry-footer-ad",
        ".post-ad",
        ".ad-entry",
        ".ads-entry",
        ".ad-top",
        ".ad-middle",
        ".ad-bottom",
        ".ad-side",
        ".ad_box",
        ".ad_area",
        ".ad_banner",
        ".ad_entry",
        ".ad_infeed",
        ".p-ad",
        ".c-ad",
        ".l-ad",
        ".m-ad",
        ".js-ad",
        ".m-article-ad",
        ".mediagene-ad",
        ".sponsored-content",
        ".sponsored-post",
        ".sponsored-links",
        ".pr-banner",
        ".pr-area",
        ".pr-box",
        ".hatena-module-ad",
        ".afc-ad",
        ".google-afc",
        ".colBoxAd",
        "#masterAd",
        ".imp-ad",
        "[data-ad-unit]",
        "[data-ad-region]",
        "[data-ad-name]",
        "[aria-label=\"Advertisement\"]",
        "[aria-label=\"Sponsored\"]",
        "[aria-label=\"広告\"]",
        // Affiliate banner links & pixels
        "a[href*=\"px.a8.net\"]",
        "a[href*=\"ck.jp.ap.valuecommerce.com\"]",
        "a[href*=\"h.accesstrade.net\"]",
        "a[href*=\"hb.afl.rakuten.co.jp\"]",
        "a[href*=\"af.moshimo.com\"]",
        "img[src*=\"px.a8.net\"]",
        "img[src*=\"ad.jp.ap.valuecommerce.com\"]",
        "img[src*=\"imp.accesstrade.net\"]",
        "img[src*=\"b92.yahoo.co.jp\"]",
        "img[src*=\"i.moshimo.com\"]",
    ]

    nonisolated static func isAdURL(_ urlString: String, pageURL: URL? = nil) -> Bool {
        guard let url = URL(string: urlString), let host = url.host?.lowercased() else { return false }
        if let pageHost = pageURL?.host?.lowercased(), host == pageHost {
            return false
        }
        for domain in adDomains {
            if host == domain || host.hasSuffix("." + domain) {
                return true
            }
        }
        let path = url.path.lowercased()
        if path.contains("/pagead/") || path.contains("/adsense/") || path.contains("/doubleclick/") {
            return true
        }
        return false
    }

    nonisolated static func buildRulesJSON() -> String? {
        var rules: [[String: Any]] = []

        // Block third-party requests to known ad, affiliate, and tracker domains.
        // WebKit's url-filter regex subset does not support alternation (`|`), so match `/` or `:`.
        for domain in adDomains {
            let escaped = domain.replacingOccurrences(of: ".", with: "\\.")
            rules.append([
                "trigger": [
                    "url-filter": "^https?://([^/]+\\.)?\(escaped)[/:]",
                    "load-type": ["third-party"],
                ],
                "action": ["type": "block"],
            ])
        }

        // Also block first-party paths dedicated to ad scripts/beacons.
        let pathFilters = [
            "^https?://[^/]+/.*/pagead/",
            "^https?://[^/]+/pagead/",
            "^https?://[^/]+/adsense/",
            "^https?://s\\.yimg\\.jp/images/listing/tool/cv/",
            "^https?://cdn\\.ampproject\\.org/v0/amp-ad",
        ]
        for filter in pathFilters {
            rules.append([
                "trigger": ["url-filter": filter],
                "action": ["type": "block"],
            ])
        }

        // Hide ad containers in the WebView via WebKit's native CSS rule list.
        // Clipped notes strip these same selectors in `ObsidianClipper.extractScript`.
        // Split into chunks to keep selector lists modest.
        let chunkSize = 25
        for start in stride(from: 0, to: hideSelectors.count, by: chunkSize) {
            let chunk = hideSelectors[start..<min(start + chunkSize, hideSelectors.count)]
            rules.append([
                "trigger": ["url-filter": ".*"],
                "action": [
                    "type": "css-display-none",
                    "selector": chunk.joined(separator: ", "),
                ],
            ])
        }

        guard let data = try? JSONSerialization.data(withJSONObject: rules) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
