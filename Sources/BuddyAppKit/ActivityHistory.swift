import Darwin
import Foundation

/// A short, oldest-first JSON Lines history shared by an app and its helper processes.
/// Each operation takes the same sidecar lock once. Updates replace the whole bounded
/// snapshot so readers never see a partial rewrite.
public nonisolated struct ActivityHistory<Entry: Codable & Sendable>: Sendable {
    public nonisolated struct Snapshot: Sendable {
        public let entries: [Entry]
        public let unreadableLines: Int
        public let retentionFailed: Bool
    }

    private let url: URL
    private let limit: Int
    private let normalize: @Sendable (Entry) -> Entry?
    private var byteLimit: Int {
        1_048_576
    }

    /// Return nil from normalize to expire an entry. The same policy applies to
    /// existing files and new entries. The closure must not re-enter the history.
    public init(url: URL, limit: Int, normalize: @escaping @Sendable (Entry) -> Entry? = { $0 }) {
        precondition(limit > 0)
        self.url = url
        self.limit = limit
        self.normalize = normalize
    }

    public func append(_ entry: Entry) throws {
        try locked {
            let snapshot = try read()
            guard let normalized = normalize(entry) else { return }
            try replace(Array((snapshot.entries + [normalized]).suffix(limit)))
        }
    }

    /// A failed retention rewrite still returns the sanitized entries for display.
    public func load() throws -> Snapshot {
        try locked {
            let snapshot = try read()
            guard snapshot.needsRewrite else { return snapshot.result }
            do {
                try replace(snapshot.entries)
                return snapshot.result
            } catch {
                return Snapshot(entries: snapshot.entries, unreadableLines: snapshot.unreadableLines, retentionFailed: true)
            }
        }
    }

    public func clear() throws {
        try locked { try remove() }
    }

    private func remove() throws {
        if unlink(url.path) != 0, errno != ENOENT {
            throw Self.activityLogPOSIXError()
        }
    }

    private func locked<Result>(_ operation: () throws -> Result) throws -> Result {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700],
        )
        let fd = open(url.appendingPathExtension("lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw Self.activityLogPOSIXError() }
        defer { close(fd) }
        _ = try regularFileSize(fd)
        let deadline = ContinuousClock.now + .seconds(2)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw Self.activityLogPOSIXError() }
            guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
            usleep(5000)
        }
        defer { flock(fd, LOCK_UN) }
        return try operation()
    }

    private func regularFileSize(_ fd: Int32) throws -> Int {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Self.activityLogPOSIXError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size >= 0 else { throw POSIXError(.EINVAL) }
        guard fchmod(fd, 0o600) == 0 else { throw Self.activityLogPOSIXError() }
        return Int(info.st_size)
    }

    private nonisolated struct ReadResult {
        var entries: [Entry] = []
        var unreadableLines = 0
        var needsRewrite = false
        var result: Snapshot {
            Snapshot(entries: entries, unreadableLines: unreadableLines, retentionFailed: false)
        }
    }

    private func read() throws -> ReadResult {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT {
                return ReadResult()
            }
            throw Self.activityLogPOSIXError()
        }
        defer { close(fd) }
        let size = try regularFileSize(fd)
        // One extra byte distinguishes a complete first line from a cut record.
        let count = min(size, byteLimit + 1)
        var data = Data(count: count)
        if count > 0 {
            let actual = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(size - count)) }
            guard actual == count else { throw POSIXError(.EIO) }
        }
        var result = ReadResult()
        let cut = count > byteLimit && data.first != 10
        if count > byteLimit {
            data.removeFirst()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = makeEncoder()
        let lines = data.split(separator: 10, omittingEmptySubsequences: true)
        result.needsRewrite = count > byteLimit || lines.count > limit
        for line in lines.suffix(limit) {
            guard !(cut && line.startIndex == data.startIndex),
                  String(data: line, encoding: .utf8) != nil,
                  let entry = try? decoder.decode(Entry.self, from: line)
            else {
                result.unreadableLines += 1
                continue
            }
            guard let normalized = normalize(entry) else {
                result.needsRewrite = true
                continue
            }
            result.entries.append(normalized)
            if !result.needsRewrite, try encoder.encode(normalized) != line {
                result.needsRewrite = true
            }
        }
        // Never destroy the only copy of a wholly unreadable log on a read.
        if result.entries.isEmpty, result.unreadableLines > 0 {
            result.needsRewrite = false
        }
        return result
    }

    private func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private func replace(_ entries: [Entry]) throws {
        guard !entries.isEmpty else { return try remove() }
        let encoder = makeEncoder()
        var data = Data()
        for entry in entries {
            try data.append(encoder.encode(entry))
            data.append(10)
            guard data.count <= byteLimit else { throw POSIXError(.EFBIG) }
        }
        try Self.writeRestrictedLog(data, to: url)
    }

    /// Create the replacement with private permissions before renaming it over the old file.
    static func writeRestrictedLog(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appending(path: ".activity.\(UUID().uuidString)")
        let descriptor = open(
            temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600,
        )
        guard descriptor >= 0 else { throw activityLogPOSIXError() }

        var wroteFully = false
        defer {
            close(descriptor)
            if !wroteFully {
                try? FileManager.default.removeItem(at: temporary)
            }
        }

        var offset = 0
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }

            while offset < bytes.count {
                let written = pwrite(descriptor, base + offset, bytes.count - offset, off_t(offset))
                if written < 0, errno == EINTR {
                    continue
                }
                guard written > 0 else { throw activityLogPOSIXError() }

                offset += written
            }
        }
        guard fsync(descriptor) == 0 else { throw activityLogPOSIXError() }
        guard rename(temporary.path, url.path) == 0 else { throw activityLogPOSIXError() }

        wroteFully = true
    }

    private static func activityLogPOSIXError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
