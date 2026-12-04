import Darwin
import Foundation

/// An empty, per-user advisory lock lets ACP processes give foreground chat priority
/// over their own large-file scans. The OS releases the lock on process exit.
enum InferencePriority {
    private static let lockURL: URL? = {
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("apple-fm-acp", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            return directory.appendingPathComponent("foreground.lock")
        } catch {
            return nil
        }
    }()

    private static func openLock() -> Int32? {
        guard let path = lockURL?.path else { return nil }
        let fd = open(path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        return fd >= 0 ? fd : nil
    }

    static func beginForeground() async throws -> Int32? {
        guard let fd = openLock() else { return nil }
        do {
            while flock(fd, LOCK_SH | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK || errno == EINTR else {
                    close(fd)
                    return nil
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            try Task.checkCancellation()
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    static func endForeground(_ fd: Int32?) {
        if let fd { close(fd) }
    }

    private static func foregroundActive(_ fd: Int32) -> Bool {
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    /// Cancels only the current low-priority inference, then retries it after chat.
    /// Cancellation of the enclosing tool still propagates to both tasks.
    static func scan<Result: Sendable>(
        onPause: @Sendable () -> Void,
        operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        guard let fd = openLock() else { return try await operation() }
        defer { close(fd) }
        var reportedPause = false
        while true {
            try Task.checkCancellation()
            if foregroundActive(fd) {
                if !reportedPause { onPause() }
                while foregroundActive(fd) { try await Task.sleep(for: .milliseconds(10)) }
            }
            let result = try await withThrowingTaskGroup(of: Result?.self) { group in
                group.addTask { try await operation() }
                group.addTask {
                    while !foregroundActive(fd) { try await Task.sleep(for: .milliseconds(10)) }
                    return nil
                }
                defer { group.cancelAll() }
                return try await group.next() ?? nil
            }
            try Task.checkCancellation()
            if let result { return result }
            onPause()
            reportedPause = true
        }
    }
}
