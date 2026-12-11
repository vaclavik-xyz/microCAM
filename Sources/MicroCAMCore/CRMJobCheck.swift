import Foundation

/// A job as the CRM knows it, for the label next to the job in the toolbar.
public struct CRMJobInfo: Codable, Equatable, Sendable {
    public var code: String
    public var customerName: String?
    public var deviceName: String?
    public var stateLabel: String
    public var closed: Bool
    /// The job's page in the CRM.
    public var url: String

    public init(code: String, customerName: String?, deviceName: String?, stateLabel: String,
                closed: Bool, url: String) {
        self.code = code
        self.customerName = customerName
        self.deviceName = deviceName
        self.stateLabel = stateLabel
        self.closed = closed
        self.url = url
    }

    /// "Jane Doe · MacBook Pro 14" M3": the parts the CRM knows, in order.
    public var summary: String {
        [customerName, deviceName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    /// The job page as a web address, only when it is http(s).
    public var pageURL: URL? {
        guard let url = URL(string: url), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }
}

/// What the CRM said about the active job.
public enum CRMJobCheckState: Equatable, Sendable {
    case checking
    case found(CRMJobInfo)
    /// The CRM has no job with this code (a typo, most likely).
    case notFound(message: String?)
    /// No answer that says either way: wrong token, server error, no network.
    case unverifiable(message: String?)

    /// Worth keeping for the rest of the session. A failed check is asked again
    /// the next time the job is set.
    public var isDefinitive: Bool {
        switch self {
        case .found, .notFound: true
        case .checking, .unverifiable: false
        }
    }
}

/// Asking a CRM whether a job exists (`GET …/api/ai/microcam/jobs/<code>`).
///
/// Only for a webhook whose URL is the CRM's attachment receiver
/// (`…/api/ai/microcam/attachments`); any other webhook is not asked.
public enum CRMJobCheck {
    public static let attachmentsPath = "/api/ai/microcam/attachments"
    public static let jobsPath = "/api/ai/microcam/jobs/"

    /// The CRM's job address for `code`, derived from the upload URL; nil when
    /// the upload URL isn't the CRM receiver.
    public static func jobURL(uploadURL: URL, code: String) -> URL? {
        guard var parts = URLComponents(url: uploadURL, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""), parts.host?.isEmpty == false else { return nil }
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        guard path.hasSuffix(attachmentsPath) else { return nil }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/;?#%")
        guard !code.isEmpty, let encoded = code.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        parts.percentEncodedPath = String(path.dropLast(attachmentsPath.count)) + jobsPath + encoded
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    private struct Envelope: Decodable {
        var ok: Bool?
        var job: CRMJobInfo?
        var code: String?
        var error: String?
    }

    /// Reads the CRM's answer. A 200 without a usable job counts as unverifiable.
    public static func state(statusCode: Int, data: Data) -> CRMJobCheckState {
        let envelope = try? JSONDecoder().decode(Envelope.self, from: data)
        let message = WebhookClient.serverMessage(from: data)
        switch statusCode {
        case 200..<300:
            if envelope?.ok != false, let job = envelope?.job { return .found(job) }
            return .unverifiable(message: message)
        case 404 where envelope?.code == "JOB_NOT_FOUND":
            return .notFound(message: message)
        default:
            // A bare 404 (no such route, a proxy page) says nothing about the job.
            return .unverifiable(message: message ?? "HTTP \(statusCode)")
        }
    }
}

extension CRMJobCheck {
    /// Asks the CRM about `code`. Never throws: a failure is `.unverifiable`.
    public static func check(code: String, jobURL: URL, token: String?, session: URLSession = .shared,
                             timeout: TimeInterval = 10) async -> CRMJobCheckState {
        var request = URLRequest(url: jobURL, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token, !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .unverifiable(message: nil) }
            return state(statusCode: http.statusCode, data: data)
        } catch {
            return .unverifiable(message: error.localizedDescription)
        }
    }
}
