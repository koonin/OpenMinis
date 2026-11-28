import Foundation
import XCTest
import WebKit
@testable import Minis

/// Opt-in integration check on an already booted iSH test installation.
/// Never boots/resets a rootfs or touches a real browser cookie jar.
final class GuestCookieExportISHTests: XCTestCase {
    @MainActor
    func testEphemeralWebKitExportIsReadableByFreshGuestShell() async throws {
        guard ProcessInfo.processInfo.environment["MINIS_COOKIE_EXPORT_ISH_TESTS"] == "1" else {
            throw XCTSkip("Requires explicit opt-in on an iOS test installation")
        }
        guard ISHKernel.shared.isBooted else { throw XCTSkip("iSH must already be booted") }
        let sid = "cookie-export-test-" + UUID().uuidString
        let directory = try XCTUnwrap(MinisFsRouter.shared.hostURL(forGuest: "/var/minis/offloads", sid: sid))
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let manager = BrowserUseManager(profile: .mobileSafari, customString: nil, configuration: configuration)
        manager.sessionIdProvider = { sid }
        let url = try XCTUnwrap(URL(string: "https://minis-export-probe.invalid/"))
        manager.webView.loadHTMLString("<html><body>Cookie export test</body></html>", baseURL: url)
        for _ in 0..<100 {
            if manager.webView.url?.host == url.host && !manager.webView.isLoading { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(manager.webView.url?.host, url.host)
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.domain: url.host!, .path: "/",
            .name: "minis_export_probe", .value: "ok"]))
        await configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
        let result = await manager.getCookies(keywords: ["minis_export_probe"], fuzzy: false)
        XCTAssertTrue(result.success) // do not attach response/cookie data to failures
        let lines = result.text.components(separatedBy: "\n")
        let index = try XCTUnwrap(lines.firstIndex(of: "Stored env file:"))
        let path = lines[index + 1].trimmingCharacters(in: .whitespaces)
        let check = try await ISHExecutionCoordinator.shared.execute(sessionId: sid, command: """
            exec 2>/dev/null
            test -s '\(path)' && test "$(/bin/busybox stat -c '%a' '\(path)')" = 600 &&
            . '\(path)' && test "$COOKIE_MINIS_EXPORT_PROBE" = ok &&
            test "$BROWSER_COOKIE_HEADER" = 'minis_export_probe=ok'
            """, timeout: 15, lineCallback: { _ in }, pidCallback: { _ in })
        XCTAssertEqual(check.exitCode, 0)
        let unmatched = await manager.getCookies(keywords: ["absent_probe"], fuzzy: false)
        XCTAssertFalse(unmatched.text.contains("Stored env file:"))
    }

    func testFreshGuestProcessesReadPrivateIndependentExports() async throws {
        guard ProcessInfo.processInfo.environment["MINIS_COOKIE_EXPORT_ISH_TESTS"] == "1" else {
            throw XCTSkip("Opt in on a disposable iOS test installation with MINIS_COOKIE_EXPORT_ISH_TESTS=1")
        }
        guard ISHKernel.shared.isBooted else { throw XCTSkip("iSH must already be booted") }
        let sid = "cookie-export-test-" + UUID().uuidString
        let directory = try XCTUnwrap(MinisFsRouter.shared.hostURL(forGuest: "/var/minis/offloads", sid: sid))
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }

        func execute(_ command: String, session: String) async throws -> Int {
            let result = try await ISHExecutionCoordinator.shared.execute(
                sessionId: session, command: command, timeout: 15,
                lineCallback: { _ in }, pidCallback: { _ in })
            return result.exitCode
        }
        let paths = try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0..<8 {
                group.addTask {
                    let content = Data("export COOKIE_MINIS_EXPORT_PROBE='probe-\(index)'\n".utf8)
                    let path = try await GuestCookieExport.export(content: content, domain: "probe.invalid", directory: directory) { p, n in
                        try await execute(GuestCookieExport.verificationCommand(path: p, size: n), session: sid) == 0
                    }
                    // A SECOND guest process opens and sources the returned P.
                    // Tests inspect exit codes only; never print values/output.
                    let code = try await execute(". '\(path)' && test \"$COOKIE_MINIS_EXPORT_PROBE\" = 'probe-\(index)'", session: sid)
                    XCTAssertEqual(code, 0)
                    return path
                }
            }
            var result: [String] = []
            for try await p in group { result.append(p) }
            return result
        }
        XCTAssertEqual(Set(paths).count, 8)
        let other = "cookie-export-test-" + UUID().uuidString
        let invisible = try await execute("test ! -e '\(paths[0])'", session: other)
        XCTAssertEqual(invisible, 0)
    }
}
