// Compile together with GuestCookieExport.swift. Uses only temporary files and
// synthetic credentials. Host shell tests are NOT a substitute for iSH tests.
import Foundation
import Darwin

@main
struct GuestCookieExportChecks {
    static func check(_ condition: Bool, _ label: String) {
        precondition(condition, label) // labels never include data or shell output
    }

    static func shell(_ script: String) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [] // script and test values go through stdin only
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardInput = pipe
        try process.run()
        try pipe.fileHandleForWriting.write(contentsOf: Data(script.utf8))
        try pipe.fileHandleForWriting.close()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    static func hostVerify(_ guest: String, _ size: Int, _ directory: URL) throws -> Bool {
        // Exercise the production predicate in a new host shell. Only platform
        // stat syntax and the sandbox root differ from the guest command.
        let script = GuestCookieExport.verificationCommand(path: guest, size: size)
            .replacingOccurrences(of: "/var/minis/offloads", with: directory.path)
            .replacingOccurrences(of: "/bin/busybox stat -c '%a %s'", with: "/usr/bin/stat -f '%Lp %z'")
            .replacingOccurrences(of: "/bin/busybox wc", with: "/usr/bin/wc")
        return try shell(script)
    }

    static func main() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cookie-export-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let dir = root.appendingPathComponent("offloads")
        let payload = Data("#!/bin/sh\nexport COOKIE_MINIS_EXPORT_PROBE='ok'\n".utf8)
        let first = try await GuestCookieExport.export(content: payload, domain: "probe.invalid", directory: dir) { p, n in
            try hostVerify(p, n, dir)
        }
        let firstHost = dir.appendingPathComponent((first as NSString).lastPathComponent)
        check(try shell(". '\(firstHost.path)' && test \"$COOKIE_MINIS_EXPORT_PROBE\" = 'ok'"), "fresh shell round trip")

        // Creation mode is checked before the very first byte is written.
        _ = try await GuestCookieExport.export(content: payload, domain: "probe.invalid", directory: dir, write: { bytes, fd in
            var info = stat()
            check(fstat(fd, &info) == 0 && info.st_mode & 0o7777 == 0o600 && info.st_size == 0,
                  "private from creation")
            try GuestCookieExport.writeAll(bytes, fd)
        }) { p, n in try hostVerify(p, n, dir) }

        let paths = try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0..<24 {
                group.addTask {
                    let bytes = Data("export COOKIE_MINIS_EXPORT_PROBE='probe-\(index)'\n".utf8)
                    return try await GuestCookieExport.export(content: bytes, domain: "probe.invalid", directory: dir) { p, n in
                        guard try hostVerify(p, n, dir) else { return false }
                        let file = dir.appendingPathComponent((p as NSString).lastPathComponent)
                        return try shell(". '\(file.path)' && test \"$COOKIE_MINIS_EXPORT_PROBE\" = 'probe-\(index)'")
                    }
                }
            }
            var all: [String] = []
            for try await path in group { all.append(path) }
            return all
        }
        check(Set(paths + [first]).count == 25, "concurrent exports never share a path")
        check(try Data(contentsOf: firstHost) == payload, "earlier export remains unchanged")
        check(try !hostVerify(first, payload.count + 1, dir), "size mismatch rejected")
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: firstHost.path)
        check(try !hostVerify(first, payload.count, dir), "public mode rejected")
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: firstHost.path)

        let bad = NSError(domain: "synthetic-sensitive-error", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "must-never-be-returned"])
        for stage in [GuestCookieExport.Failure.directory, .write, .visibility] {
            let before = try fm.contentsOfDirectory(atPath: dir.path).sorted()
            do {
                _ = try await GuestCookieExport.export(content: payload, domain: "probe.invalid", directory: dir,
                    createDirectory: { url in
                        if stage == .directory { throw bad }
                        try fm.createDirectory(at: url, withIntermediateDirectories: true)
                    }, write: { bytes, fd in
                        if stage == .write {
                            try GuestCookieExport.writeAll(Data(bytes.prefix(5)), fd)
                            throw bad
                        }
                        try GuestCookieExport.writeAll(bytes, fd)
                    }, verify: { _, _ in throw bad })
                preconditionFailure("injected failure reported success")
            } catch let failure as GuestCookieExport.Failure {
                check(failure == stage, "stage retained")
                check(!failure.localizedDescription.contains("must-never") &&
                      !failure.localizedDescription.contains("Stored env file"), "sanitized failure")
            }
            check(try fm.contentsOfDirectory(atPath: dir.path).sorted() == before, "partial file removed")
        }

        // Writing successfully into the wrong session must still fail.
        let wrongView = root.appendingPathComponent("other-session")
        do {
            _ = try await GuestCookieExport.export(content: payload, domain: "probe.invalid", directory: wrongView) { p, n in
                try hostVerify(p, n, dir)
            }
            preconditionFailure("wrong session reported success")
        } catch let failure as GuestCookieExport.Failure {
            check(failure == .visibility, "wrong view is visibility failure")
        }
        check(try fm.contentsOfDirectory(atPath: wrongView.path).isEmpty, "wrong-view export removed")

        // Refuse a session export directory replaced by a symlink.
        let link = root.appendingPathComponent("symlink")
        try fm.createSymbolicLink(at: link, withDestinationURL: dir)
        do {
            _ = try await GuestCookieExport.export(content: payload, domain: "probe.invalid", directory: link) { _, _ in true }
            preconditionFailure("symlink directory accepted")
        } catch let failure as GuestCookieExport.Failure {
            check(failure == .directory, "symlink refused")
        }
        print("PASS: private creation, fresh host shell, 24 concurrent exports, non-overwrite, directory/write/visibility failures, redaction, cleanup, wrong session, symlink refusal")
        #if COOKIE_BROWSER_CONTRACT
        try await runBrowserContractChecks(root: root)
        #endif
    }
}
