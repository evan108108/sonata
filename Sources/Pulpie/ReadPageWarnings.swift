import Foundation

/// Warnings the `read` tool attaches to its response, so a caller can tell an
/// empty extraction from a bot wall without a second `evaluate`.
///
/// Why: on 12/17–12/18 html.duckduckgo.com served Sonata background sessions a
/// CAPTCHA ("bots use DuckDuckGo too…", ~222 chars of body text) and `read`
/// returned { markdown: "", mainBlockCount: 0 } with nothing else, so the run
/// logged "empty page". A challenge or an empty page is not "unreachable" and
/// must be retried another way (Evan, 10/27); the caller can only do that if
/// the tool says which one it hit.
///
/// Detection only. Nothing here clicks, solves or submits a challenge:
/// browsing stays read-only.
enum ReadPageWarnings {

    /// The page facts the detector looks at, all gathered in the same JS batch
    /// as the simplify pass, so they describe the page the blocks came from.
    struct Probe: Sendable, Equatable {
        var url: String = ""
        var title: String = ""
        /// `document.body.innerText`, capped at `Limits.bodyTextCap` in JS.
        var bodyText: String = ""
        /// Full innerText length before the cap, used for the thin-page test.
        var bodyTextLength: Int = 0
        /// iframe/script `src` and form `action` URLs on the page.
        var resourceURLs: [String] = []
        /// Element ids and class names on the page (capped in JS).
        var elementMarkers: [String] = []
    }

    enum Limits {
        /// Characters of innerText the JS probe returns.
        static let bodyTextCap = 4000
        /// Characters of innerText returned as `bodyTextSample`.
        static let bodyTextSampleChars = 300
        /// A page whose innerText is shorter than this is "thin". Challenge
        /// pages run a few hundred characters (DuckDuckGo ~222); weak signals
        /// only count on a thin page.
        static let thinPageChars = 1500
    }

    static let emptyMainContent = "empty_main_content"
    static let botChallengePrefix = "bot_challenge:"

    /// Where a pattern's needle is looked for.
    enum Field: Sendable {
        case title, bodyText, url, resourceURL, elementMarker
    }

    /// One known challenge-page signature. `needle` is matched as a
    /// case-insensitive substring. A pattern with `requiresThinPage` is a weak
    /// signal (an invisible reCAPTCHA badge or a Turnstile widget sits on many
    /// ordinary pages; an article can quote "Access Denied") and only counts
    /// when the page's innerText is under `Limits.thinPageChars`.
    struct Pattern: Sendable {
        let kind: String
        let field: Field
        let needle: String
        let requiresThinPage: Bool
    }

    /// THE table. Add new challenge pages here and a fixture to
    /// ReadPageWarningsTests; nothing else matches challenge text.
    static let challengePatterns: [Pattern] = [
        // Cloudflare managed challenge / JS challenge / Turnstile interstitial.
        Pattern(kind: "cloudflare", field: .title, needle: "just a moment", requiresThinPage: false),
        Pattern(kind: "cloudflare", field: .title, needle: "attention required! | cloudflare", requiresThinPage: false),
        Pattern(kind: "cloudflare", field: .bodyText, needle: "verify you are human", requiresThinPage: true),
        Pattern(kind: "cloudflare", field: .bodyText, needle: "checking if the site connection is secure", requiresThinPage: false),
        Pattern(kind: "cloudflare", field: .bodyText, needle: "checking your browser before accessing", requiresThinPage: false),
        Pattern(kind: "cloudflare", field: .bodyText, needle: "needs to review the security of your connection", requiresThinPage: false),
        Pattern(kind: "cloudflare", field: .resourceURL, needle: "/cdn-cgi/challenge-platform/", requiresThinPage: true),
        Pattern(kind: "cloudflare", field: .resourceURL, needle: "__cf_chl_", requiresThinPage: false),
        Pattern(kind: "cloudflare", field: .resourceURL, needle: "challenges.cloudflare.com", requiresThinPage: true),
        // Not the bare id "challenge-form": DuckDuckGo's anomaly page uses it too
        // (live probe 12/18), so it would mislabel a DDG wall as Cloudflare.
        Pattern(kind: "cloudflare", field: .elementMarker, needle: "cf-challenge-running", requiresThinPage: false),
        Pattern(kind: "cloudflare", field: .elementMarker, needle: "cf-chl-widget", requiresThinPage: true),

        // DuckDuckGo anomaly page (html.duckduckgo.com, 12/17–12/18).
        Pattern(kind: "duckduckgo", field: .bodyText, needle: "bots use duckduckgo too", requiresThinPage: false),
        Pattern(kind: "duckduckgo", field: .elementMarker, needle: "anomaly-modal", requiresThinPage: true),
        Pattern(kind: "duckduckgo", field: .resourceURL, needle: "duckduckgo.com/anomaly.js", requiresThinPage: false),

        // Google "unusual traffic" interstitial (google.com/sorry/).
        Pattern(kind: "google", field: .bodyText, needle: "unusual traffic from your computer network", requiresThinPage: false),
        Pattern(kind: "google", field: .url, needle: "google.com/sorry/", requiresThinPage: false),

        // PerimeterX / HUMAN.
        Pattern(kind: "perimeterx", field: .bodyText, needle: "press & hold", requiresThinPage: true),
        Pattern(kind: "perimeterx", field: .bodyText, needle: "press and hold", requiresThinPage: true),
        Pattern(kind: "perimeterx", field: .title, needle: "access to this page has been denied", requiresThinPage: false),
        Pattern(kind: "perimeterx", field: .elementMarker, needle: "px-captcha", requiresThinPage: false),

        // Akamai Bot Manager edge denial.
        Pattern(kind: "akamai", field: .title, needle: "access denied", requiresThinPage: true),
        Pattern(kind: "akamai", field: .bodyText, needle: "you don't have permission to access", requiresThinPage: true),

        // DataDome.
        Pattern(kind: "datadome", field: .resourceURL, needle: "captcha-delivery.com", requiresThinPage: true),

        // Generic CAPTCHA widgets. Weak: both also sit on ordinary forms.
        Pattern(kind: "hcaptcha", field: .resourceURL, needle: "hcaptcha.com", requiresThinPage: true),
        Pattern(kind: "hcaptcha", field: .elementMarker, needle: "h-captcha", requiresThinPage: true),
        Pattern(kind: "recaptcha", field: .resourceURL, needle: "google.com/recaptcha", requiresThinPage: true),
        Pattern(kind: "recaptcha", field: .resourceURL, needle: "recaptcha.net/recaptcha", requiresThinPage: true),
        Pattern(kind: "recaptcha", field: .elementMarker, needle: "g-recaptcha", requiresThinPage: true),
    ]

    /// Distinct challenge kinds the probe matches, in table order.
    static func challengeKinds(_ probe: Probe, patterns: [Pattern] = challengePatterns) -> [String] {
        let thin = probe.bodyTextLength < Limits.thinPageChars
        let title = probe.title.lowercased()
        let body = probe.bodyText.lowercased()
        let url = probe.url.lowercased()
        let resources = probe.resourceURLs.map { $0.lowercased() }
        let markers = probe.elementMarkers.map { $0.lowercased() }

        var kinds: [String] = []
        for p in patterns where !kinds.contains(p.kind) {
            if p.requiresThinPage && !thin { continue }
            let hit: Bool
            switch p.field {
            case .title: hit = title.contains(p.needle)
            case .bodyText: hit = body.contains(p.needle)
            case .url: hit = url.contains(p.needle)
            case .resourceURL: hit = resources.contains { $0.contains(p.needle) }
            case .elementMarker: hit = markers.contains { $0.contains(p.needle) }
            }
            if hit { kinds.append(p.kind) }
        }
        return kinds
    }

    /// The `warnings` array for a `read` response: "empty_main_content" when
    /// nothing was extracted, then one "bot_challenge:<kind>" per match.
    static func warnings(probe: Probe, markdown: String, mainBlockCount: Int) -> [String] {
        var out: [String] = []
        if isEmptyExtraction(markdown: markdown, mainBlockCount: mainBlockCount) {
            out.append(emptyMainContent)
        }
        out += challengeKinds(probe).map { botChallengePrefix + $0 }
        return out
    }

    static func isEmptyExtraction(markdown: String, mainBlockCount: Int) -> Bool {
        mainBlockCount == 0 || markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// First `Limits.bodyTextSampleChars` of innerText, whitespace runs
    /// collapsed so the sample spends its characters on words.
    static func bodyTextSample(_ bodyText: String) -> String {
        let collapsed = bodyText
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return String(collapsed.prefix(Limits.bodyTextSampleChars))
    }
}
