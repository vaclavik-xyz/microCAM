import XCTest
@testable import MicroCAMCore

final class WebhookAutoSendTests: XCTestCase {
    private let jobPhoto = URL(fileURLWithPath: "/r/PR-7/PR-7_2026-09-21_10-00-00.jpg")
    private let jobDrawing = URL(fileURLWithPath: "/r/PR-7/PR-7_2026-09-21_10-00-00_2.jpg")
    private let joblessPhoto = URL(fileURLWithPath: "/r/_Nezařazeno/bez-zakazky_2026-09-21_10-00-00.jpg")
    private let plainPhoto = URL(fileURLWithPath: "/r/microcam_2026-09-21_10-00-00.jpg")
    private let jobVideo = URL(fileURLWithPath: "/r/PR-7/PR-7_2026-09-21_10-00-00.mov")

    private func settings(_ change: (inout AppSettings) -> Void = { _ in }) -> AppSettings {
        var s = AppSettings()
        s.webhookEnabled = true
        s.webhookAutoSend = true
        s.jobsEnabled = true
        change(&s)
        return s
    }

    func testOffByDefault() {
        let s = AppSettings()
        XCTAssertFalse(s.webhookAutoSend)
        XCTAssertFalse(WebhookAutoSend.shouldSend(jobPhoto, kind: .photo, settings: s))
    }

    func testSendsAJobPhotoAndItsDrawingCopy() {
        XCTAssertTrue(WebhookAutoSend.shouldSend(jobPhoto, kind: .photo, settings: settings()))
        XCTAssertTrue(WebhookAutoSend.shouldSend(jobDrawing, kind: .photo, settings: settings()))
    }

    func testNeedsBothTheWebhookAndTheSetting() {
        XCTAssertFalse(WebhookAutoSend.shouldSend(jobPhoto, kind: .photo, settings: settings { $0.webhookEnabled = false }))
        XCTAssertFalse(WebhookAutoSend.shouldSend(jobPhoto, kind: .photo, settings: settings { $0.webhookAutoSend = false }))
    }

    func testWithJobsOnSkipsPhotosWithoutAJob() {
        XCTAssertFalse(WebhookAutoSend.shouldSend(joblessPhoto, kind: .photo, settings: settings()))
    }

    func testWithJobsOffSendsEveryPhoto() {
        XCTAssertTrue(WebhookAutoSend.shouldSend(plainPhoto, kind: .photo, settings: settings { $0.jobsEnabled = false }))
    }

    func testVideosOnlyWithSendVideos() {
        XCTAssertFalse(WebhookAutoSend.shouldSend(jobVideo, kind: .video, settings: settings()))
        XCTAssertTrue(WebhookAutoSend.shouldSend(jobVideo, kind: .video, settings: settings { $0.webhookSendVideos = true }))
    }

    func testNeverTimelapsePhotos() {
        XCTAssertFalse(WebhookAutoSend.shouldSend(jobPhoto, kind: .timelapse, settings: settings { $0.webhookSendVideos = true }))
    }

    func testSettingSurvivesEncoding() throws {
        var s = AppSettings()
        s.webhookAutoSend = true
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        XCTAssertTrue(decoded.webhookAutoSend)
    }
}

@MainActor
final class WebhookSendQueueTests: XCTestCase {
    private struct Refused: Error {}

    func testSendsInOrderAndCarriesOnAfterAFailure() async {
        let a = URL(fileURLWithPath: "/r/a.jpg"), b = URL(fileURLWithPath: "/r/b.jpg"), c = URL(fileURLWithPath: "/r/c.jpg")
        var uploaded: [URL] = []
        let queue = WebhookSendQueue { file in
            uploaded.append(file)
            if file == b { throw Refused() }
        }
        var results: [(URL, Bool)] = []
        queue.onResult = { file, result in
            if case .success = result { results.append((file, true)) } else { results.append((file, false)) }
        }
        let idle = expectation(description: "idle")
        queue.onIdle = { idle.fulfill() }

        queue.enqueue(a)
        queue.enqueue(b)
        queue.enqueue(c)
        await fulfillment(of: [idle], timeout: 2)

        XCTAssertEqual(uploaded, [a, b, c])
        XCTAssertEqual(results.map(\.0), [a, b, c])
        XCTAssertEqual(results.map(\.1), [true, false, true])
        XCTAssertEqual(queue.count, 0)
    }

    func testAFileAlreadyWaitingIsNotQueuedTwice() async {
        let a = URL(fileURLWithPath: "/r/a.jpg"), b = URL(fileURLWithPath: "/r/b.jpg")
        var uploaded: [URL] = []
        let queue = WebhookSendQueue { file in uploaded.append(file) }
        let idle = expectation(description: "idle")
        queue.onIdle = { idle.fulfill() }

        queue.enqueue(a)
        queue.enqueue(b)
        queue.enqueue(b)
        await fulfillment(of: [idle], timeout: 2)

        XCTAssertEqual(uploaded, [a, b])
    }
}
