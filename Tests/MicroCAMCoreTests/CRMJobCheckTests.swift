import XCTest
@testable import MicroCAMCore

final class CRMJobCheckTests: XCTestCase {
    private func url(_ s: String) -> URL { URL(string: s)! }

    // MARK: URL

    func testDerivesTheJobURLFromTheAttachmentReceiver() {
        XCTAssertEqual(CRMJobCheck.jobURL(uploadURL: url("https://crm.example.com/api/ai/microcam/attachments"),
                                          code: "PR-260042")?.absoluteString,
                       "https://crm.example.com/api/ai/microcam/jobs/PR-260042")
    }

    func testKeepsAPathPrefixAndPortAndDropsTheQuery() {
        XCTAssertEqual(CRMJobCheck.jobURL(uploadURL: url("http://10.0.0.5:3000/crm/api/ai/microcam/attachments/?x=1#f"),
                                          code: "A1")?.absoluteString,
                       "http://10.0.0.5:3000/crm/api/ai/microcam/jobs/A1")
    }

    func testPercentEncodesTheCode() {
        XCTAssertEqual(CRMJobCheck.jobURL(uploadURL: url("https://crm.example.com/api/ai/microcam/attachments"),
                                          code: "a/b c")?.absoluteString,
                       "https://crm.example.com/api/ai/microcam/jobs/a%2Fb%20c")
    }

    func testSkipsAnyOtherWebhook() {
        XCTAssertNil(CRMJobCheck.jobURL(uploadURL: url("https://hooks.example.com/webhook/123"), code: "PR-1"))
        XCTAssertNil(CRMJobCheck.jobURL(uploadURL: url("https://crm.example.com/api/ai/microcam/attachments/extra"),
                                        code: "PR-1"))
        XCTAssertNil(CRMJobCheck.jobURL(uploadURL: url("https://crm.example.com/api/ai/microcam/attachments"), code: ""))
    }

    // MARK: Answers

    private func body(_ s: String) -> Data { Data(s.utf8) }

    func testFoundJob() {
        let state = CRMJobCheck.state(statusCode: 200, data: body("""
        {"ok":true,"job":{"code":"PR-260042","customerName":"Jan Novák","deviceName":"MacBook Pro 14\\" M3",
         "stateLabel":"V opravě","closed":false,"url":"https://crm.example.com/jobs/1"}}
        """))
        guard case .found(let job) = state else { return XCTFail("\(state)") }
        XCTAssertEqual(job.summary, "Jan Novák · MacBook Pro 14\" M3")
        XCTAssertEqual(job.stateLabel, "V opravě")
        XCTAssertFalse(job.closed)
        XCTAssertEqual(job.pageURL?.host, "crm.example.com")
        XCTAssertTrue(state.isDefinitive)
    }

    func testFoundJobWithoutCustomerOrDevice() {
        let state = CRMJobCheck.state(statusCode: 200, data: body("""
        {"ok":true,"job":{"code":"X","customerName":null,"deviceName":" ","stateLabel":"Uzavřeno","closed":true,
         "url":"javascript:alert(1)"}}
        """))
        guard case .found(let job) = state else { return XCTFail("\(state)") }
        XCTAssertEqual(job.summary, "")
        XCTAssertTrue(job.closed)
        XCTAssertNil(job.pageURL, "only http(s) pages are opened")
    }

    func testNotFound() {
        let state = CRMJobCheck.state(statusCode: 404, data: body(
            #"{"ok":false,"code":"JOB_NOT_FOUND","error":"Zakázka PR-1 neexistuje"}"#))
        XCTAssertEqual(state, .notFound(message: "Zakázka PR-1 neexistuje"))
        XCTAssertTrue(state.isDefinitive)
    }

    func testABare404SaysNothingAboutTheJob() {
        XCTAssertEqual(CRMJobCheck.state(statusCode: 404, data: body("<html>Not Found</html>")),
                       .unverifiable(message: "HTTP 404"))
    }

    func testRefusalsAndErrorsAreUnverifiable() {
        let state = CRMJobCheck.state(statusCode: 401, data: body(#"{"ok":false,"code":"UNAUTHORIZED","error":"Bad key"}"#))
        XCTAssertEqual(state, .unverifiable(message: "Bad key"))
        XCTAssertFalse(state.isDefinitive)
        XCTAssertEqual(CRMJobCheck.state(statusCode: 500, data: Data()), .unverifiable(message: "HTTP 500"))
        XCTAssertEqual(CRMJobCheck.state(statusCode: 200, data: body("{}")), .unverifiable(message: nil))
    }

    // MARK: Request

    func testSendsTheTokenAndReadsTheAnswer() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration: config)
        StubProtocol.captured = []
        StubProtocol.status = 404
        StubProtocol.responseBody = body(#"{"ok":false,"code":"JOB_NOT_FOUND","error":"nope"}"#)
        let state = await CRMJobCheck.check(code: "PR-1", jobURL: url("https://crm.example.com/api/ai/microcam/jobs/PR-1"),
                                            token: "secret", session: session)
        XCTAssertEqual(state, .notFound(message: "nope"))
        XCTAssertEqual(StubProtocol.captured.last?.httpMethod, "GET")
        XCTAssertEqual(StubProtocol.captured.last?.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
        StubProtocol.status = 200
        StubProtocol.responseBody = Data("{}".utf8)
    }
}
