import Foundation

/// Sending new captures to the webhook as soon as they are saved
/// (Settings → Integrations → "Send right after taking").
public enum WebhookAutoSend {
    /// Whether a capture just saved goes to the webhook on its own.
    ///
    /// - Photos (and their drawing copies) go when the setting is on.
    /// - Videos only with "Send videos too".
    /// - Timelapse photos never: a run takes hundreds of them.
    /// - With jobs on, only captures filed under a job. A receiver such as a
    ///   CRM files them by the job code and would refuse every other photo.
    public static func shouldSend(_ file: URL, kind: CaptureKind, settings: AppSettings) -> Bool {
        guard settings.webhookEnabled, settings.webhookAutoSend else { return false }
        switch kind {
        case .photo: break
        case .video: guard settings.webhookSendVideos else { return false }
        case .timelapse: return false
        }
        if settings.jobsEnabled { return WebhookClient.jobCode(for: file) != nil }
        return true
    }
}

/// Sends files one at a time, in the order they were added. A failed file is
/// reported and skipped; the next one is still sent.
@MainActor
public final class WebhookSendQueue {
    public typealias Upload = (URL) async throws -> Void

    private let upload: Upload
    private var pending: [URL] = []
    private var running = false
    /// Called on the main actor after each file.
    public var onResult: ((URL, Result<Void, Error>) -> Void)?
    /// Called when the last queued file is done.
    public var onIdle: (() -> Void)?

    public init(upload: @escaping Upload) {
        self.upload = upload
    }

    /// Files still waiting or being sent.
    public var count: Int { pending.count + (running ? 1 : 0) }

    public func enqueue(_ file: URL) {
        guard !pending.contains(file) else { return }
        pending.append(file)
        guard !running else { return }
        running = true
        Task { await drain() }
    }

    private func drain() async {
        while !pending.isEmpty {
            let file = pending.removeFirst()
            do {
                try await upload(file)
                onResult?(file, .success(()))
            } catch {
                onResult?(file, .failure(error))
            }
        }
        running = false
        onIdle?()
    }
}
