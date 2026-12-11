import Foundation

/// One capture the webhook didn't take. Kept on disk so a send that failed
/// because the network or the server was down is tried again, also after the
/// next launch.
public struct FailedSend: Codable, Equatable, Identifiable, Sendable {
    public var path: String
    /// SHA-256 of the content that failed; the receiver is idempotent on it.
    public var sha256: String
    /// HTTP status, nil for a network error.
    public var statusCode: Int?
    /// The receiver's explanation or the network error, for the tooltip.
    public var message: String?
    public var attempts: Int
    public var lastAttempt: Date
    /// When to try again on its own; nil when only the user can retry it
    /// (the receiver refused the file for good: bad token, unknown job…).
    public var nextAttempt: Date?

    public var id: String { path + "#" + sha256 }
    public var url: URL { URL(fileURLWithPath: path) }
    public var retriesAutomatically: Bool { nextAttempt != nil }

    public init(path: String, sha256: String, statusCode: Int?, message: String?, attempts: Int,
                lastAttempt: Date, nextAttempt: Date?) {
        self.path = path
        self.sha256 = sha256
        self.statusCode = statusCode
        self.message = message
        self.attempts = attempts
        self.lastAttempt = lastAttempt
        self.nextAttempt = nextAttempt
    }
}

public enum SendRetryPolicy {
    /// Worth trying again by itself: no answer (nil), timeouts, rate limits
    /// and server errors. Any other refusal (401, 403, 404, 422…) stays until
    /// the user fixes the cause and retries.
    public static func isRetryable(statusCode: Int?) -> Bool {
        guard let code = statusCode else { return true }
        return code == 408 || code == 425 || code == 429 || (500...599).contains(code)
    }

    public static let firstDelay: TimeInterval = 30
    public static let maxDelay: TimeInterval = 60 * 60

    /// Wait before the next try after `attempts` failures: 30 s, 1, 2, 4 min…
    /// up to an hour.
    public static func delay(afterAttempts attempts: Int) -> TimeInterval {
        let exponent = Double(max(0, min(attempts - 1, 20)))
        return min(maxDelay, firstDelay * pow(2, exponent))
    }
}

/// The failed sends, keyed by file path + content hash.
public struct FailedSendList: Codable, Equatable, Sendable {
    public private(set) var entries: [FailedSend] = []

    public init(entries: [FailedSend] = []) {
        self.entries = entries
    }

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }

    public func entry(for path: String) -> FailedSend? {
        entries.last { $0.path == path }
    }

    /// A send of `path` (content `sha256`) failed. Repeated failures of the same
    /// content count up and wait longer; other content of the same path
    /// replaces the old entry.
    public mutating func recordFailure(path: String, sha256: String, statusCode: Int?, message: String?, now: Date) {
        let previous = entries.first { $0.path == path && $0.sha256 == sha256 }
        entries.removeAll { $0.path == path }
        let attempts = (previous?.attempts ?? 0) + 1
        let next = SendRetryPolicy.isRetryable(statusCode: statusCode)
            ? now.addingTimeInterval(SendRetryPolicy.delay(afterAttempts: attempts)) : nil
        entries.append(FailedSend(path: path, sha256: sha256, statusCode: statusCode, message: message,
                                  attempts: attempts, lastAttempt: now, nextAttempt: next))
    }

    /// The file went through: forget every failure of it.
    public mutating func recordSuccess(path: String) {
        entries.removeAll { $0.path == path }
    }

    public mutating func remove(id: String) {
        entries.removeAll { $0.id == id }
    }

    public mutating func removeAll() {
        entries.removeAll()
    }

    /// Files deleted or moved meanwhile can't be sent; drops them.
    /// Returns whether anything was dropped.
    @discardableResult
    public mutating func dropMissing(exists: (String) -> Bool) -> Bool {
        let before = entries.count
        entries.removeAll { !exists($0.path) }
        return entries.count != before
    }

    /// Whether `path` is on an external volume (`/Volumes/<name>/…`) that
    /// isn't mounted now. Such files aren't gone, only out of reach.
    public static func isOnUnmountedVolume(_ path: String, exists: (String) -> Bool) -> Bool {
        let parts = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        guard parts.count > 3, parts[1] == "Volumes" else { return false }
        return !exists("/Volumes/" + parts[2])
    }

    /// Entries to try now, oldest first.
    public func due(now: Date) -> [FailedSend] {
        entries.filter { ($0.nextAttempt.map { $0 <= now }) ?? false }
            .sorted { $0.lastAttempt < $1.lastAttempt }
    }

    /// When the next automatic try is due, if any.
    public var nextDueDate: Date? {
        entries.compactMap(\.nextAttempt).min()
    }

    /// The user asked to try again: every entry, refused ones too, is due now.
    public mutating func makeAllDue(now: Date) {
        for index in entries.indices { entries[index].nextAttempt = now }
    }

    // MARK: Disk

    public static func load(from file: URL) -> FailedSendList {
        guard let data = try? Data(contentsOf: file) else { return FailedSendList() }
        return (try? decoder.decode(FailedSendList.self, from: data)) ?? FailedSendList()
    }

    public func save(to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encoder.encode(self).write(to: file, options: .atomic)
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
