#!/usr/bin/env python3
"""Isolated macOS regression tests; no device, account, cookie jar or meta.db.

Compiles the production exporter and actual getCookies method with narrow
WebKit/iSH fixtures. Also runs the patched fakefs stat/fstat hook branches in
a C harness (not the whole iSH kernel). See docs/ios-cookie-export.md.
"""
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
ENV = dict(os.environ, DEVELOPER_DIR="/Library/Developer/CommandLineTools")
SDK = "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"
BIN = Path(ENV["DEVELOPER_DIR"]) / "usr/bin"


def run(args, **kwargs):
    subprocess.run([str(a) for a in args], check=True, env=ENV, **kwargs)


with tempfile.TemporaryDirectory(prefix="minis-cookie-tests-", dir="/tmp") as tmp:
    temp = Path(tmp)
    manager = (ROOT / "src/ios/Agent/BrowserUse/BrowserUseManager.swift").read_text()
    start = manager.index("    func getCookies(")
    end = manager.index("    // MARK: - Set Cookies", start)
    method = manager[start:end]
    extracted = temp / "BrowserMethod.swift"
    extracted.write_text("""import Foundation
final class BrowserUseManager {
    var webView: ProbeWebView
    var sessionIdProvider: (() -> String?)?
    init(webView: ProbeWebView, sessionIdProvider: @escaping () -> String?) {
        self.webView = webView; self.sessionIdProvider = sessionIdProvider
    }
""" + method + "\n}\n")
    run([BIN / "swiftc", "-target", "arm64-apple-macosx15.0", "-sdk", SDK,
         "-module-cache-path", "/tmp/openminis-cookie-module-cache", "-D", "COOKIE_BROWSER_CONTRACT",
         ROOT / "src/ios/Agent/BrowserUse/GuestCookieExport.swift",
         ROOT / "scripts/test_guest_cookie_export.swift",
         ROOT / "scripts/tests/cookie-export/BrowserFixture.swift", extracted,
         "-o", temp / "checks"])
    run([temp / "checks"])

    # Both real entries still converge on BrowserUseManager, and the native
    # entry must capture the calling task, never the last-mounted session.
    bridge = (ROOT / "src/ios/NativeOffloads/BrowserUseOffloadBridge.swift").read_text()
    native = (ROOT / "src/ios/NativeOffloads/BrowserUseOffload.m").read_text()
    assert "MinisFsRouter.shared.sid(for: fsContext)" in bridge
    assert "mountedSessionIdSnapshot" not in bridge
    assert "current->group->fs_context" in native
    assert 'case .getCookies:\n            return await getCookies' in manager
    assert "AgentToolSwitch.browser.isEnabled" in bridge

    # Apply the tracked patch in a throwaway checkout, leaving deps/ish alone.
    (temp / "fs").mkdir()
    fake = temp / "fs/fake.c"
    fake.write_bytes((ROOT / "deps/ish/fs/fake.c").read_bytes())
    patch = (ROOT / "deps/patches/ish-hook-file-permissions.patch").read_bytes()
    probe = subprocess.run(["patch", "-d", str(temp), "-p1", "-s", "-f", "--dry-run"],
                           input=patch, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if probe.returncode == 0:
        run(["patch", "-d", temp, "-p1", "-s", "-f"], input=patch)
    run(["patch", "-d", temp, "-p1", "-s", "-f", "-R", "--dry-run"], input=patch)
    patched = fake.read_text()
    stat_start = patched.index("static int fakefs_stat(")
    stat_end = patched.index("    db_begin_read(fs);", stat_start)
    fstat_start = patched.index("static int fakefs_fstat(")
    fstat_end = patched.index("    // [T-ish-exec-fewer-meta-txns]", fstat_start)
    # Compile the actual hook fast paths. A fall-through returns -999, standing
    # for the untouched global meta.db path; a hook must return before that.
    stat_code = patched[stat_start:stat_end] + "return -999; }\n"
    fstat_code = patched[fstat_start:fstat_end] + "return -999; }\n"
    harness = (ROOT / "scripts/tests/cookie-export/FakefsFixture.c").read_text()
    source = temp / "fakefs-check.c"
    source.write_text(harness.replace("/* ACTUAL_HOOK_BRANCHES */", stat_code + fstat_code))
    run([BIN / "clang", "-isysroot", SDK, source, "-o", temp / "fakefs-check"])
    run([temp / "fakefs-check", temp / "mode-probe"])
    print("PASS: native entry session capture; fakefs patch applies/reverses; actual stat/fstat hook branches preserve 0600/0644/0755")
