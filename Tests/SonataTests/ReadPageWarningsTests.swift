import Foundation
import Testing

@testable import Sonata

/// The `read` tool's warnings table, over fixture strings shaped like the
/// challenge pages it has to recognize. Offline: no webview, no network.
@Suite
struct ReadPageWarningsTests {
    typealias P = ReadPageWarnings.Probe

    /// innerText of the DuckDuckGo anomaly page html.duckduckgo.com served
    /// Sonata background sessions on 12/17–12/18 (~222 chars).
    static let duckDuckGoBody = """
    Unfortunately, bots use DuckDuckGo too.
    Please complete the following challenge to confirm this search was made by a human.
    Select all squares containing a duck:
    Submit
    Images not loading? Please email us to restore access.
    """

    static func probe(title: String = "", body: String = "", url: String = "https://example.com/",
                      resources: [String] = [], markers: [String] = []) -> P {
        P(url: url, title: title, bodyText: body, bodyTextLength: body.count,
          resourceURLs: resources, elementMarkers: markers)
    }

    /// A long, ordinary article body: over the thin-page threshold.
    static let longArticle = String(repeating: "The council approved the new library budget after a long public hearing. ", count: 40)

    @Test func duckDuckGoChallengeOnEmptyRead() {
        let p = Self.probe(title: "DuckDuckGo", body: Self.duckDuckGoBody,
                           url: "https://html.duckduckgo.com/html/?q=test")
        let w = ReadPageWarnings.warnings(probe: p, markdown: "", mainBlockCount: 0)
        #expect(w == ["empty_main_content", "bot_challenge:duckduckgo"])
    }

    /// Markers and script URLs from a live probe of the DDG wall (12/18). The
    /// page carries id="challenge-form", which must not read as Cloudflare.
    @Test func duckDuckGoLiveMarkersAreNotCloudflare() {
        let p = Self.probe(
            title: "DuckDuckGo", body: "DuckDuckGo\nSelect all squares containing a duck:\nSubmit",
            url: "https://html.duckduckgo.com/html/?q=test",
            resources: ["//duckduckgo.com/anomaly.js?sv=html&cc=sre&ti=1797606001"],
            markers: ["lite_wrapper", "header", "img-form", "challenge-form",
                      "anomaly-modal__mask", "anomaly-modal__modal  is-ie"])
        #expect(ReadPageWarnings.challengeKinds(p) == ["duckduckgo"])
    }

    @Test func cloudflareInterstitial() {
        let p = Self.probe(
            title: "Just a moment...",
            body: "example.com\nVerify you are human by completing the action below.\nexample.com needs to review the security of your connection before proceeding.",
            resources: ["https://example.com/cdn-cgi/challenge-platform/h/b/orchestrate/chl_page/v1?ray=8f"],
            markers: ["challenge-form", "cf-challenge-running"])
        #expect(ReadPageWarnings.challengeKinds(p) == ["cloudflare"])
    }

    @Test func cloudflareByMarkerAlone() {
        let p = Self.probe(markers: ["cf-challenge-running"])
        #expect(ReadPageWarnings.challengeKinds(p) == ["cloudflare"])
    }

    @Test func googleUnusualTraffic() {
        let p = Self.probe(
            title: "https://www.google.com/search?q=test",
            body: "Our systems have detected unusual traffic from your computer network. This page checks to see if it's really you sending the requests, and not a robot.",
            url: "https://www.google.com/sorry/index?continue=https://www.google.com/search",
            resources: ["https://www.google.com/recaptcha/api2/anchor?k=abc"])
        // google and recaptcha both fire: the page is a Google wall carrying a reCAPTCHA.
        #expect(ReadPageWarnings.challengeKinds(p) == ["google", "recaptcha"])
    }

    @Test func perimeterXPressAndHold() {
        let p = Self.probe(title: "Access to this page has been denied",
                           body: "Press & Hold to confirm you are\na human (and not a bot).",
                           markers: ["px-captcha"])
        #expect(ReadPageWarnings.challengeKinds(p) == ["perimeterx"])
    }

    @Test func akamaiAccessDenied() {
        let p = Self.probe(title: "Access Denied",
                           body: "Access Denied\nYou don't have permission to access \"http://www.example.com/\" on this server.\nReference #18.2c3e4f17.1734530000.1a2b3c")
        #expect(ReadPageWarnings.challengeKinds(p) == ["akamai"])
    }

    @Test func hCaptchaAndDataDomeOnThinPages() {
        #expect(ReadPageWarnings.challengeKinds(Self.probe(
            body: "Please verify.", resources: ["https://newassets.hcaptcha.com/captcha/v1/abc/static/hcaptcha.html"]))
            == ["hcaptcha"])
        #expect(ReadPageWarnings.challengeKinds(Self.probe(
            body: "", resources: ["https://geo.captcha-delivery.com/captcha/?initialCid=abc"]))
            == ["datadome"])
    }

    @Test func normalPageHasNoWarnings() {
        let p = Self.probe(title: "Simon Willison’s Weblog", body: Self.longArticle,
                           url: "https://simonwillison.net/",
                           resources: ["https://simonwillison.net/static/app.js"],
                           markers: ["smallhead", "entry", "wrapper"])
        #expect(ReadPageWarnings.warnings(probe: p, markdown: "# Simon Willison’s Weblog\n\nPosts…", mainBlockCount: 12) == [])
    }

    /// Weak signals must not fire on a full page: an invisible reCAPTCHA on a
    /// contact form, a Turnstile widget, an article quoting "Access Denied".
    @Test func weakSignalsIgnoredOnFullPage() {
        let p = Self.probe(title: "Access Denied: a history of the 403", body: Self.longArticle + " Press and hold the button.",
                           resources: ["https://www.google.com/recaptcha/api.js?render=abc",
                                       "https://challenges.cloudflare.com/turnstile/v0/api.js",
                                       "https://js.hcaptcha.com/1/api.js"],
                           markers: ["g-recaptcha", "h-captcha", "cf-chl-widget-x1"])
        #expect(ReadPageWarnings.challengeKinds(p) == [])
    }

    @Test func emptyMainContentAlone() {
        let p = Self.probe(title: "Blank", body: "")
        #expect(ReadPageWarnings.warnings(probe: p, markdown: "  \n", mainBlockCount: 3) == ["empty_main_content"])
        #expect(ReadPageWarnings.warnings(probe: p, markdown: "text", mainBlockCount: 0) == ["empty_main_content"])
    }

    @Test func bodyTextSampleIsCappedAndCollapsed() {
        let s = ReadPageWarnings.bodyTextSample(Self.duckDuckGoBody)
        #expect(s.hasPrefix("Unfortunately, bots use DuckDuckGo too. Please complete"))
        #expect(!s.contains("\n"))
        #expect(ReadPageWarnings.bodyTextSample(Self.longArticle).count == ReadPageWarnings.Limits.bodyTextSampleChars)
    }

    /// Every table row must fire on its own needle; a row that can never match
    /// (say, an upper-case needle against lower-cased input) is dead weight.
    @Test func everyPatternMatchesItsOwnNeedle() {
        for pat in ReadPageWarnings.challengePatterns {
            var p = Self.probe()
            switch pat.field {
            case .title: p.title = pat.needle.uppercased()
            case .bodyText: p.bodyText = pat.needle.uppercased(); p.bodyTextLength = p.bodyText.count
            case .url: p.url = "https://x/" + pat.needle
            case .resourceURL: p.resourceURLs = ["https://x/" + pat.needle]
            case .elementMarker: p.elementMarkers = [pat.needle]
            }
            #expect(ReadPageWarnings.challengeKinds(p, patterns: [pat]) == [pat.kind], "pattern \(pat.kind)/\(pat.needle)")
            #expect(pat.needle == pat.needle.lowercased(), "needle must be lower-case: \(pat.needle)")
        }
    }
}
