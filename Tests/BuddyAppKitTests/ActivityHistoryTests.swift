import BuddyAppKit
import Darwin
import Foundation
import Testing

struct ActivityHistoryTests {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    var url: URL {
        root.appending(path: "history.jsonl")
    }

    @Test func `concurrent writers`() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let file = url
        DispatchQueue.concurrentPerform(iterations: 100) { index in
            do {
                try ActivityHistory<Int>(url: file, limit: 100).append(index)
            } catch {
                Issue.record(error)
            }
        }
        let store = ActivityHistory<Int>(url: file, limit: 100)
        #expect(try store.load().entries.sorted() == Array(0 ..< 100))
        try store.clear()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try store.append(123)
        #expect(try store.load().entries == [123])
    }

    @Test func `legacy history is sanitized on disk`() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("0\n1\n2\nbroken\n3\n".utf8).write(to: url)
        let store = ActivityHistory<Int>(url: url, limit: 4) { $0 == 1 ? nil : min($0, 2) }
        let result = try store.load()
        #expect(result.entries == [2, 2])
        #expect(result.unreadableLines == 1)
        #expect(!result.retentionFailed)
        #expect(try String(contentsOf: url, encoding: .utf8) == "2\n2\n")
    }

    @Test func `failed update keeps previous history`() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ActivityHistory<String>(url: url, limit: 2)
        try store.append("first")
        let original = try Data(contentsOf: url)
        let huge = String(repeating: "x", count: 1_048_576)
        #expect(throws: POSIXError.self) { try store.append(huge) }
        let oversized = ActivityHistory<String>(url: url, limit: 2) { _ in huge }
        #expect(try oversized.load().retentionFailed)
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func `unsafe lock paths fail closed`() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = ActivityHistory<Int>(url: url, limit: 2)
        let lock = url.appendingPathExtension("lock")
        #expect(mkfifo(lock.path, 0o600) == 0)
        #expect(throws: POSIXError.self) { try store.append(1) }
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: url)
        #expect(throws: POSIXError.self) { try store.append(1) }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
