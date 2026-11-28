// This fixture surrounds the ACTUAL getCookies method extracted by the runner.
// WebKit and iSH are substitutes here, not an iOS integration test.
import Foundation

struct BrowserActionResult {
    var text: String
    var pageURL: String? = nil
    var success = true
    static func error(_ text: String) -> Self { Self(text: text, success: false) }
}
struct ProbeCookieStore {
    var cookies: [HTTPCookie]
    func allCookies() async -> [HTTPCookie] { cookies }
}
struct ProbeDataStore { var httpCookieStore: ProbeCookieStore }
struct ProbeConfiguration { var websiteDataStore: ProbeDataStore }
struct ProbeWebView { var url: URL?; var configuration: ProbeConfiguration }
struct ISHKernel {
    static let shared = Self()
    let isBooted = true
}
final class MinisFsRouter {
    static let shared = MinisFsRouter()
    var root = URL(fileURLWithPath: "/tmp")
    func hostURL(forGuest: String, sid: String) -> URL? {
        root.appendingPathComponent(sid).appendingPathComponent("offloads")
    }
}
struct ISHExecutionCoordinator {
    static let shared = Self()
    struct Result { let exitCode: Int }
    func execute(sessionId: String, command: String, timeout: TimeInterval?,
                 lineCallback: (String) -> Void, pidCallback: (Int32) -> Void) async throws -> Result {
        let dir = MinisFsRouter.shared.hostURL(forGuest: "", sid: sessionId)!
        let script = command
            .replacingOccurrences(of: "/var/minis/offloads", with: dir.path)
            .replacingOccurrences(of: "/bin/busybox stat -c '%a %s'", with: "/usr/bin/stat -f '%Lp %z'")
            .replacingOccurrences(of: "/bin/busybox wc", with: "/usr/bin/wc")
        return Result(exitCode: try GuestCookieExportChecks.shell(script) ? 0 : 1)
    }
}

func runBrowserContractChecks(root: URL) async throws {
    MinisFsRouter.shared.root = root
    func cookie(_ name: String, _ value: String, _ domain: String) -> HTTPCookie {
        HTTPCookie(properties: [.name: name, .value: value, .domain: domain, .path: "/"])!
    }
    let cookies = [cookie("minis_export_probe", "ok", "probe.invalid"),
                   cookie("minis_export_probe_more", "second", "probe.invalid"),
                   cookie("minis_export_probe", "other-site", "elsewhere.invalid"),
                   cookie("quote_probe", "a'b$()", "probe.invalid")]
    let browser = BrowserUseManager(webView: ProbeWebView(url: URL(string: "https://probe.invalid"),
        configuration: ProbeConfiguration(websiteDataStore: ProbeDataStore(httpCookieStore: ProbeCookieStore(cookies: cookies)))),
        sessionIdProvider: { "fixture-session" })
    let exact = await browser.getCookies(keywords: ["minis_export_probe"], fuzzy: false)
    GuestCookieExportChecks.check(exact.success && exact.text.contains("Retrieved 1 cookie(s)"), "exact filter")
    func path(_ response: BrowserActionResult) -> String {
        let lines = response.text.components(separatedBy: "\n")
        guard let index = lines.firstIndex(of: "Stored env file:"), index + 1 < lines.count else {
            preconditionFailure("no published path")
        }
        return lines[index + 1].trimmingCharacters(in: .whitespaces)
    }
    func host(_ p: String) -> URL {
        MinisFsRouter.shared.hostURL(forGuest: "", sid: "fixture-session")!.appendingPathComponent((p as NSString).lastPathComponent)
    }
    let p1 = path(exact)
    let data = try Data(contentsOf: host(p1))
    let expected = Data("#!/bin/sh\nexport COOKIE_MINIS_EXPORT_PROBE='ok'\nexport BROWSER_COOKIE_HEADER='minis_export_probe=ok'\n".utf8)
    GuestCookieExportChecks.check(data == expected, "site scope, exact filter and env format")
    GuestCookieExportChecks.check(!exact.text.contains("other-site") && !exact.text.contains("=ok"), "no values in response")
    GuestCookieExportChecks.check(try GuestCookieExportChecks.shell(". '\(host(p1).path)' && test \"$COOKIE_MINIS_EXPORT_PROBE\" = ok && test \"$BROWSER_COOKIE_HEADER\" = 'minis_export_probe=ok'"), "getCookies round trip")
    let fuzzy = await browser.getCookies(keywords: ["MINIS_EXPORT_PROBE"], fuzzy: true)
    GuestCookieExportChecks.check(fuzzy.success && fuzzy.text.contains("Retrieved 2 cookie(s)"), "fuzzy filter")
    let originalAfterSecondExport = try Data(contentsOf: host(p1))
    GuestCookieExportChecks.check(path(fuzzy) != p1 && originalAfterSecondExport == data, "filtered exports independent")
    let missing = await browser.getCookies(keywords: ["absent"], fuzzy: false)
    GuestCookieExportChecks.check(missing.text.contains("No cookies found") && !missing.text.contains("Stored env file"), "no-match does not export")
    let quote = await browser.getCookies(keywords: ["quote_probe"], fuzzy: false)
    GuestCookieExportChecks.check(try GuestCookieExportChecks.shell(". '\(host(path(quote)).path)' && test \"$COOKIE_QUOTE_PROBE\" = 'a'\\''b$()'"), "single quote stays data")
    browser.sessionIdProvider = { nil }
    let noSession = await browser.getCookies(keywords: ["minis_export_probe"], fuzzy: false)
    GuestCookieExportChecks.check(!noSession.success && !noSession.text.contains("Stored env file"), "no session fails closed")
    print("PASS: production getCookies method with fixtures: exact/fuzzy/site filtering, env format, shell quoting, unique paths, no match, missing session")
}
