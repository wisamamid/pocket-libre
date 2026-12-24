import XCTest
@testable import XScribe

final class OfflineQueueTests: XCTestCase {
    @MainActor
    func testDurableCopyAndPocketDeduplication() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "original.mp3")
        let payload = Data("test bytes".utf8)
        try payload.write(to: source)
        let shelf = root.appending(path: "queue")
        let first = OfflineQueue(root: shelf, monitorNetwork: false)
        try first.store(source, name: "test.mp3", source: "device/date/test")
        try first.store(source, name: "test.mp3", source: "device/date/test")
        XCTAssertEqual(first.items.count, 1)
        try FileManager.default.removeItem(at: source)

        let reopened = OfflineQueue(root: shelf, monitorNetwork: false)
        let recording = try XCTUnwrap(reopened.items.first)
        XCTAssertFalse(recording.sent)
        XCTAssertEqual(try Data(contentsOf: reopened.audio(recording)), payload)
        reopened.remove(recording)
        XCTAssertEqual(reopened.items.count, 1, "Pending audio must stay on the phone")
    }
}
