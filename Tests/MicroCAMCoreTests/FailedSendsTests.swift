import XCTest
@testable import MicroCAMCore

final class FailedSendsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let photo = "/r/PR-7/PR-7_2026-09-21_10-00-00.jpg"
    private let other = "/r/PR-7/PR-7_2026-09-21_10-05-00.jpg"

    func testRetryableFailures() {
        XCTAssertTrue(SendRetryPolicy.isRetryable(statusCode: nil), "network error")
        for code in [408, 425, 429, 500, 502, 503, 504] {
            XCTAssertTrue(SendRetryPolicy.isRetryable(statusCode: code), "\(code)")
        }
        for code in [400, 401, 403, 404, 409, 413, 422] {
            XCTAssertFalse(SendRetryPolicy.isRetryable(statusCode: code), "\(code)")
        }
    }

    func testBackoffDoublesUpToAnHour() {
        XCTAssertEqual(SendRetryPolicy.delay(afterAttempts: 1), 30)
        XCTAssertEqual(SendRetryPolicy.delay(afterAttempts: 2), 60)
        XCTAssertEqual(SendRetryPolicy.delay(afterAttempts: 3), 120)
        XCTAssertEqual(SendRetryPolicy.delay(afterAttempts: 8), 3600)
        XCTAssertEqual(SendRetryPolicy.delay(afterAttempts: 1000), 3600)
        XCTAssertEqual(SendRetryPolicy.delay(afterAttempts: 0), 30)
    }

    func testNetworkFailureIsRetriedWithBackoff() {
        var list = FailedSendList()
        list.recordFailure(path: photo, sha256: "a", statusCode: nil, message: "offline", now: t0)
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.entry(for: photo)?.nextAttempt, t0.addingTimeInterval(30))
        XCTAssertTrue(list.due(now: t0.addingTimeInterval(29)).isEmpty)
        XCTAssertEqual(list.due(now: t0.addingTimeInterval(30)).map(\.path), [photo])

        list.recordFailure(path: photo, sha256: "a", statusCode: 503, message: "CAPACITY", now: t0.addingTimeInterval(30))
        XCTAssertEqual(list.count, 1, "same file and content: one entry")
        XCTAssertEqual(list.entry(for: photo)?.attempts, 2)
        XCTAssertEqual(list.entry(for: photo)?.nextAttempt, t0.addingTimeInterval(90))
        XCTAssertEqual(list.nextDueDate, t0.addingTimeInterval(90))
    }

    func testPermanentRefusalWaitsForTheUser() {
        var list = FailedSendList()
        list.recordFailure(path: photo, sha256: "a", statusCode: 404, message: "Job not found", now: t0)
        let entry = list.entry(for: photo)
        XCTAssertNil(entry?.nextAttempt)
        XCTAssertFalse(entry?.retriesAutomatically ?? true)
        XCTAssertEqual(entry?.message, "Job not found")
        XCTAssertTrue(list.due(now: t0.addingTimeInterval(1_000_000)).isEmpty)
        XCTAssertNil(list.nextDueDate)

        list.makeAllDue(now: t0)
        XCTAssertEqual(list.due(now: t0).map(\.path), [photo])
    }

    func testChangedContentReplacesTheOldEntry() {
        var list = FailedSendList()
        list.recordFailure(path: photo, sha256: "a", statusCode: nil, message: nil, now: t0)
        list.recordFailure(path: photo, sha256: "b", statusCode: nil, message: nil, now: t0)
        XCTAssertEqual(list.entries.map(\.sha256), ["b"])
        XCTAssertEqual(list.entry(for: photo)?.attempts, 1)
    }

    func testSuccessAndDismissRemove() {
        var list = FailedSendList()
        list.recordFailure(path: photo, sha256: "a", statusCode: nil, message: nil, now: t0)
        list.recordFailure(path: other, sha256: "b", statusCode: 401, message: nil, now: t0)
        list.recordSuccess(path: photo)
        XCTAssertEqual(list.entries.map(\.path), [other])
        list.remove(id: other + "#b")
        XCTAssertTrue(list.isEmpty)
    }

    func testDropsFilesThatAreGone() {
        var list = FailedSendList()
        list.recordFailure(path: photo, sha256: "a", statusCode: nil, message: nil, now: t0)
        list.recordFailure(path: other, sha256: "b", statusCode: nil, message: nil, now: t0)
        XCTAssertTrue(list.dropMissing { $0 == photo })
        XCTAssertEqual(list.entries.map(\.path), [photo])
        XCTAssertFalse(list.dropMissing { _ in true })
    }

    func testKnowsAnUnpluggedDrive() {
        let mounted: (String) -> Bool = { $0 == "/Volumes/Photos" }
        XCTAssertTrue(FailedSendList.isOnUnmountedVolume("/Volumes/Archive/PR-7/a.jpg", exists: mounted))
        XCTAssertFalse(FailedSendList.isOnUnmountedVolume("/Volumes/Photos/PR-7/a.jpg", exists: mounted))
        XCTAssertFalse(FailedSendList.isOnUnmountedVolume("/Users/me/Pictures/a.jpg", exists: mounted))
        XCTAssertFalse(FailedSendList.isOnUnmountedVolume("/Volumes/Archive", exists: mounted))
    }

    func testDueIsOldestFirst() {
        var list = FailedSendList()
        list.recordFailure(path: other, sha256: "b", statusCode: nil, message: nil, now: t0.addingTimeInterval(5))
        list.recordFailure(path: photo, sha256: "a", statusCode: nil, message: nil, now: t0)
        XCTAssertEqual(list.due(now: t0.addingTimeInterval(100)).map(\.path), [photo, other])
    }

    func testSurvivesARelaunch() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("nested/failed-sends.json")
        XCTAssertTrue(FailedSendList.load(from: file).isEmpty, "no file yet")
        var list = FailedSendList()
        list.recordFailure(path: photo, sha256: "a", statusCode: 503, message: "CAPACITY", now: t0)
        list.recordFailure(path: other, sha256: "b", statusCode: 422, message: nil, now: t0)
        try list.save(to: file)
        XCTAssertEqual(FailedSendList.load(from: file), list)

        try Data("not json".utf8).write(to: file)
        XCTAssertTrue(FailedSendList.load(from: file).isEmpty, "a damaged file starts empty")
    }
}
