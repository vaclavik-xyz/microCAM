import XCTest
@testable import MicroCAMCore

final class CRMJobListTests: XCTestCase {
    private func url(_ s: String) -> URL { URL(string: s)! }
    private let receiver = URL(string: "https://crm.example.com/api/ai/microcam/attachments")!

    func testListURLWithAndWithoutAQuery() {
        XCTAssertEqual(CRMJobList.listURL(uploadURL: receiver, query: "")?.absoluteString,
                       "https://crm.example.com/api/ai/microcam/jobs?limit=50")
        XCTAssertEqual(CRMJobList.listURL(uploadURL: receiver, query: "  Novák & syn ", limit: 10)?.absoluteString,
                       "https://crm.example.com/api/ai/microcam/jobs?q=Nov%C3%A1k%20%26%20syn&limit=10")
    }

    func testListURLKeepsThePrefixAndClampsTheLimit() {
        XCTAssertEqual(CRMJobList.listURL(uploadURL: url("http://10.0.0.5:3000/crm/api/ai/microcam/attachments/"),
                                          query: "", limit: 500)?.absoluteString,
                       "http://10.0.0.5:3000/crm/api/ai/microcam/jobs?limit=50")
    }

    func testCutsALongQuery() {
        let long = String(repeating: "a", count: 300)
        let query = CRMJobList.listURL(uploadURL: receiver, query: long)
            .flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value }
        XCTAssertEqual(query?.count, CRMJobList.maxQueryLength)
    }

    func testSkipsAnyOtherWebhook() {
        XCTAssertNil(CRMJobList.listURL(uploadURL: url("https://hooks.example.com/webhook/123"), query: "a"))
    }

    func testReadsTheJobs() {
        let result = CRMJobList.result(statusCode: 200, data: Data("""
        {"ok":true,"jobs":[{"code":"260263","customerName":"Jan Novák","deviceName":"MacBook Air","stateLabel":"Diagnostika","closed":false,"url":"https://crm.example.com/jobs/1"}]}
        """.utf8))
        guard case .jobs(let jobs) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(jobs.map(\.code), ["260263"])
        XCTAssertEqual(CRMJobList.result(statusCode: 200, data: Data(#"{"ok":true,"jobs":[]}"#.utf8)), .jobs([]))
    }

    func testFailures() {
        XCTAssertEqual(CRMJobList.result(statusCode: 403, data: Data(#"{"ok":false,"code":"FORBIDDEN","error":"Nesmí"}"#.utf8)),
                       .failed(message: "Nesmí"))
        // An older CRM answers the per-code route ("jobs" taken as a code): no list.
        if case .jobs = CRMJobList.result(statusCode: 404, data: Data(#"{"ok":false,"code":"JOB_NOT_FOUND"}"#.utf8)) {
            XCTFail("a 404 is not a list")
        }
        if case .jobs = CRMJobList.result(statusCode: 200, data: Data(#"{"ok":true,"job":{}}"#.utf8)) {
            XCTFail("a single job is not a list")
        }
    }

    // MARK: Return

    private func job(_ code: String) -> CRMJobInfo {
        CRMJobInfo(code: code, customerName: nil, deviceName: nil, stateLabel: "", closed: false, url: "")
    }

    func testReturnNeverTakesARowOfAnOlderList() {
        // The list is for "", the user pasted a code and hit Return before the new list came.
        XCTAssertEqual(CRMJobList.pick(draft: "PR-260042", listedFor: "", jobs: [job("260518")],
                                       highlighted: 0, movedHighlight: false), .typed)
        XCTAssertEqual(CRMJobList.pick(draft: "PR-260042", listedFor: nil, jobs: [],
                                       highlighted: 0, movedHighlight: false), .typed)
    }

    func testReturnPrefersTheTypedCodeWhenListed() {
        XCTAssertEqual(CRMJobList.pick(draft: "pr-1 ", listedFor: "pr-1 ", jobs: [job("PR-12"), job("PR-1")],
                                       highlighted: 0, movedHighlight: false), .job("PR-1"))
    }

    func testReturnTakesTheBestMatchOrTheRowPickedWithTheArrows() {
        let jobs = [job("260518"), job("260512")]
        XCTAssertEqual(CRMJobList.pick(draft: "Novák", listedFor: "Novák", jobs: jobs,
                                       highlighted: 0, movedHighlight: false), .job("260518"))
        XCTAssertEqual(CRMJobList.pick(draft: "", listedFor: "", jobs: jobs,
                                       highlighted: 1, movedHighlight: true), .job("260512"))
    }

    func testReturnOnAnEmptyFieldDoesNothingUntilTheArrowsMove() {
        XCTAssertEqual(CRMJobList.pick(draft: "", listedFor: "", jobs: [job("260518")],
                                       highlighted: 0, movedHighlight: false), .nothing)
        XCTAssertEqual(CRMJobList.pick(draft: "  ", listedFor: nil, jobs: [],
                                       highlighted: 0, movedHighlight: false), .nothing)
    }

    func testReturnWithAnEmptyListTakesTheTypedCode() {
        XCTAssertEqual(CRMJobList.pick(draft: "PR-9", listedFor: "PR-9", jobs: [],
                                       highlighted: 0, movedHighlight: false), .typed)
    }
}
