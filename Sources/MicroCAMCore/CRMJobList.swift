import Foundation

/// What the CRM listed for the job picker.
public enum CRMJobListResult: Equatable, Sendable {
    case jobs([CRMJobInfo])
    /// No usable answer: wrong token, a CRM without the list, server error, no network.
    case failed(message: String?)
}

/// Browsing the CRM's open jobs (`GET …/api/ai/microcam/jobs?q=&limit=`), so a
/// job can be picked by customer, device or part of its code instead of typing
/// the exact code. Same CRM receiver and token as `CRMJobCheck`.
public enum CRMJobList {
    /// The longest search the CRM takes.
    public static let maxQueryLength = 100

    /// The list address, derived from the upload URL; nil when the upload URL
    /// isn't the CRM receiver. An empty query lists the newest open jobs.
    public static func listURL(uploadURL: URL, query: String, limit: Int = 50) -> URL? {
        // The per-code address minus its code is the list's path.
        guard let probe = CRMJobCheck.jobURL(uploadURL: uploadURL, code: "x"),
              var parts = URLComponents(url: probe, resolvingAgainstBaseURL: false) else { return nil }
        var path = parts.percentEncodedPath
        path.removeLast(2) // "/x"
        parts.percentEncodedPath = path
        var items = [URLQueryItem(name: "limit", value: String(max(1, min(limit, 50))))]
        let trimmed = String(query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxQueryLength))
        if !trimmed.isEmpty { items.insert(URLQueryItem(name: "q", value: trimmed), at: 0) }
        parts.queryItems = items
        return parts.url
    }

    private struct Envelope: Decodable {
        var ok: Bool?
        var jobs: [CRMJobInfo]?
    }

    /// Reads the CRM's answer. A 2xx without a job list counts as failed: an
    /// older CRM answers the list path with its per-code route.
    public static func result(statusCode: Int, data: Data) -> CRMJobListResult {
        let envelope = try? JSONDecoder().decode(Envelope.self, from: data)
        if (200..<300).contains(statusCode), envelope?.ok != false, let jobs = envelope?.jobs {
            return .jobs(jobs)
        }
        return .failed(message: WebhookClient.serverMessage(from: data) ?? "HTTP \(statusCode)")
    }

    /// What Return in the job picker takes.
    public enum Pick: Equatable, Sendable {
        case job(String)
        case typed
        case nothing
    }

    /// Return in the picker: a job the CRM listed for exactly this text (the
    /// typed code itself, a row picked with the arrows, else the best match),
    /// or the typed code while the list is still coming or is empty. Never a
    /// row of a list for older text: photos would go into the wrong job.
    public static func pick(draft: String, listedFor: String?, jobs: [CRMJobInfo],
                            highlighted: Int, movedHighlight: Bool) -> Pick {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = listedFor == draft ? jobs : []
        if !typed.isEmpty, let exact = current.first(where: { $0.code.caseInsensitiveCompare(typed) == .orderedSame }) {
            return .job(exact.code)
        }
        if current.indices.contains(highlighted), movedHighlight || !typed.isEmpty {
            return .job(current[highlighted].code)
        }
        return typed.isEmpty ? .nothing : .typed
    }

    /// Asks the CRM for open jobs matching `query`. Never throws.
    public static func fetch(listURL: URL, token: String?, session: URLSession = .shared,
                             timeout: TimeInterval = 10) async -> CRMJobListResult {
        var request = URLRequest(url: listURL, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token, !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failed(message: nil) }
            return result(statusCode: http.statusCode, data: data)
        } catch {
            return .failed(message: error.localizedDescription)
        }
    }
}
