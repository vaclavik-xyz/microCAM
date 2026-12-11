import Foundation
import MicroCAMCore

/// Captures the webhook didn't take, kept on disk and sent again: by
/// themselves with a growing wait when the network or the server was down,
/// and when the user asks for refusals (bad token, unknown job…).
@MainActor
final class FailedSendController: ObservableObject {
    typealias Upload = (URL) async throws -> Void

    @Published private(set) var list: FailedSendList
    /// Sending again right now.
    @Published private(set) var isRetrying = false
    /// After a retry the user asked for: (sent, still not sent).
    var onManualRetryFinished: ((Int, Int) -> Void)?
    /// "Try again" while the webhook isn't set up.
    var onNotSetUp: (() -> Void)?

    private let file: URL?
    private let isReady: () -> Bool
    private let upload: Upload
    private var timer: Timer?
    private var manualRun = false

    /// `file` nil keeps the list in memory only (the demo).
    init(file: URL?, isReady: @escaping () -> Bool, upload: @escaping Upload) {
        self.file = file
        self.isReady = isReady
        self.upload = upload
        list = file.map(FailedSendList.load(from:)) ?? FailedSendList()
    }

    static func defaultFile() -> URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true) else { return nil }
        return base.appendingPathComponent("microCAM/failed-sends.json")
    }

    func entry(for url: URL) -> FailedSend? { list.entry(for: url.path) }

    // MARK: Results of a send

    func recordSuccess(_ url: URL) {
        guard list.entry(for: url.path) != nil else { return }
        change { $0.recordSuccess(path: url.path) }
    }

    func recordFailure(_ url: URL, error: Error) {
        guard let failure = Self.failure(from: error) else { return }
        Task {
            // Hashing a long video takes a while; not on the main thread.
            let path = url.path
            guard let sha = try? await Task.detached(operation: { try WebhookClient.sha256Hex(of: URL(fileURLWithPath: path)) }).value
            else { return }   // the file is gone: nothing to send again
            change { $0.recordFailure(path: path, sha256: sha, statusCode: failure.status, message: failure.message, now: Date()) }
        }
    }

    /// HTTP status (nil for no answer) and the text to show; nil when the
    /// failure isn't about sending (the webhook was switched off).
    nonisolated static func failure(from error: Error) -> (status: Int?, message: String?)? {
        switch error {
        case WebhookError.httpStatus(let code, let message): (code, message)
        case is AppModel.AutoSendError: nil
        default: (nil, error.localizedDescription)
        }
    }

    // MARK: User actions

    func retryAll() {
        guard isReady() else {
            onNotSetUp?()   // refused files keep waiting for the user
            return
        }
        change { $0.makeAllDue(now: Date()) }
        manualRun = true
        runDue()
    }

    func dismiss(_ entry: FailedSend) {
        change { $0.remove(id: entry.id) }
    }

    func dismissAll() {
        change { $0.removeAll() }
    }

    // MARK: Schedule

    /// After launch and whenever the webhook settings change: drops files that
    /// are gone and plans the next automatic try.
    func resume() {
        dropMissing()
        runDue()
    }

    /// Files deleted or moved meanwhile can't be sent.
    func dropMissing() {
        var copy = list
        let fm = FileManager.default
        // A file on an unplugged drive comes back with the drive: keep it.
        let keep = { (path: String) in
            fm.fileExists(atPath: path) || FailedSendList.isOnUnmountedVolume(path, exists: fm.fileExists(atPath:))
        }
        if copy.dropMissing(exists: keep) { change { $0 = copy } }
    }

    private func schedule() {
        timer?.invalidate()
        timer = nil
        guard !isRetrying, isReady(), let next = list.nextDueDate else { return }
        let wait = max(1, next.timeIntervalSinceNow)
        timer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.runDue() }
        }
    }

    private func runDue() {
        guard !isRetrying else { return }
        guard isReady() else {
            manualRun = false
            schedule()
            return
        }
        let due = list.due(now: Date())
        guard !due.isEmpty else {
            finishManualRun(sent: 0)
            schedule()
            return
        }
        isRetrying = true
        timer?.invalidate()
        Task {
            var sent = 0
            for entry in due {
                // Dismissed while the earlier files were being sent.
                guard list.entries.contains(where: { $0.id == entry.id }) else { continue }
                guard FileManager.default.fileExists(atPath: entry.path) else {
                    change { $0.recordSuccess(path: entry.path) }   // gone: drop it
                    continue
                }
                do {
                    try await upload(entry.url)
                    sent += 1
                    change { $0.recordSuccess(path: entry.path) }
                } catch {
                    if !list.entries.contains(where: { $0.path == entry.path }) {
                        continue   // dismissed while it was being sent: don't bring it back
                    }
                    if let failure = Self.failure(from: error) {
                        let sha = (try? await Task.detached(operation: {
                            try WebhookClient.sha256Hex(of: URL(fileURLWithPath: entry.path))
                        }).value) ?? entry.sha256
                        change { $0.recordFailure(path: entry.path, sha256: sha, statusCode: failure.status,
                                                  message: failure.message, now: Date()) }
                    } else {
                        break   // the webhook was switched off meanwhile
                    }
                }
            }
            isRetrying = false
            finishManualRun(sent: sent)
            schedule()
        }
    }

    private func finishManualRun(sent: Int) {
        guard manualRun else { return }
        manualRun = false
        onManualRetryFinished?(sent, list.count)
    }

    private func change(_ body: (inout FailedSendList) -> Void) {
        var copy = list
        body(&copy)
        guard copy != list else { return }
        list = copy
        if let file { try? list.save(to: file) }
        if !isRetrying { schedule() }
    }
}
