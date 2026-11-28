import Foundation
import Darwin

/// Publishes only after a fresh process in the owning guest context can read it.
/// The directory must come from MinisFsRouter, never from the rootfs data URL.
enum GuestCookieExport {
    enum Failure: String, Error, LocalizedError {
        case session, directory, write, visibility, cleanup

        var errorDescription: String? {
            "Cookie export failed at \(rawValue) stage; no env file was published."
        }
    }

    static func export(
        content: Data,
        domain: String,
        directory: URL,
        createDirectory: (URL) throws -> Void = {
            try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true)
        },
        write: (Data, Int32) throws -> Void = writeAll,
        verify: (String, Int) async throws -> Bool
    ) async throws -> String {
        do { try createDirectory(directory) }
        catch { throw Failure.directory }
        // Pin the directory and refuse a symlink at the session's offloads root.
        let dirFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { throw Failure.directory }
        defer { close(dirFD) }

        let safeDomain = domain.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" }
        let filename = "env_cookies_\(String(safeDomain))_\(UUID().uuidString).sh"
        let guestPath = "/var/minis/offloads/\(filename)"
        // O_EXCL both prevents overwrites and refuses a pre-existing symlink.
        // Mode is restricted BEFORE any credential bytes are written.
        let fd = openat(dirFD, filename, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.write }
        var openFD = fd
        defer { if openFD >= 0 { close(openFD) } }
        var stage = Failure.write
        do {
            guard !content.isEmpty, fchmod(fd, 0o600) == 0 else { throw Failure.write }
            try write(content, fd)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_size == content.count,
                  info.st_mode & 0o7777 == 0o600, fsync(fd) == 0 else { throw Failure.write }
            let closed = close(fd)
            openFD = -1
            guard closed == 0 else { throw Failure.write }
            stage = .visibility
            try Task.checkCancellation()
            guard try await verify(guestPath, content.count) else { throw Failure.visibility }
            try Task.checkCancellation()
            return guestPath
        } catch {
            // No underlying error, URL, shell output or cookie bytes may escape.
            if unlinkat(dirFD, filename, 0) != 0 && errno != ENOENT { throw Failure.cleanup }
            throw stage
        }
    }

    static func writeAll(_ content: Data, _ fd: Int32) throws {
        try content.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Failure.write }
                offset += count
            }
        }
    }

    /// Path contains only our generated ASCII filename; no cookie values enter
    /// this script, the process arguments, stdout or stderr. wc opens the file,
    /// so a successful host stat alone can never satisfy the visibility check.
    static func verificationCommand(path: String, size: Int) -> String {
        """
        exec 2>/dev/null
        p='\(path)'
        test -f "$p" && test ! -L "$p" && test -s "$p" &&
        test "$(/bin/busybox stat -c '%a %s' "$p")" = '600 \(size)' &&
        test "$(/bin/busybox wc -c < "$p")" -eq \(size)
        """
    }
}
