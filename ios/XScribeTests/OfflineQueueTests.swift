import XCTest
import WebKit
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

    /// Opt in from an .xctestrun file with a trusted HTTPS Mac test origin.
    @MainActor
    func testReconnectUploadsAndProcessesRecordingOnMac() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let origin = environment["XSCRIBE_SIM_ORIGIN"], let address = URL(string: origin) else {
            throw XCTSkip("Set XSCRIBE_SIM_ORIGIN to run the Mac integration.")
        }
        let password = try XCTUnwrap(environment["XSCRIBE_SIM_PASSWORD"])
        let host = try XCTUnwrap(address.host())
        let authorization = "Basic " + Data("pocket:\(password)".utf8).base64EncodedString()

        let previous = UserDefaults.standard.string(forKey: "libraryURL")
        UserDefaults.standard.set(address.absoluteString, forKey: "libraryURL")
        defer { UserDefaults.standard.set(previous, forKey: "libraryURL") }
        try SecretStore.set("mac:\(host)", password)
        defer { try? SecretStore.set("mac:\(host)", "") }

        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appending(path: "source.wav")
        let shelf = directory.appending(path: "queue")
        let audio = try await get("test-fixture", at: address, authorization: authorization)
        try audio.write(to: original)

        let first = OfflineQueue(root: shelf, monitorNetwork: false)
        try first.store(original, name: "Voice café.wav")
        try FileManager.default.removeItem(at: original)
        await first.sendPending()
        XCTAssertEqual(first.items.first?.sent, false)
        XCTAssertTrue(first.message.contains("503"), first.message)
        let before = try await get("api/library", at: address, authorization: authorization)
        XCTAssertTrue(try JSONDecoder().decode(Library.self, from: before).recordings.isEmpty)

        let reopened = OfflineQueue(root: shelf, monitorNetwork: false)
        let pending = try XCTUnwrap(reopened.items.first)
        XCTAssertEqual(try Data(contentsOf: reopened.audio(pending)), audio)

        // The test origin requires this cookie after reconnecting, as Access does.
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .name: "CF_Authorization", .value: "xscribe-simulator-session",
            .domain: host, .path: "/", .secure: "TRUE",
        ]))
        let cookieStore = WKWebsiteDataStore.default().httpCookieStore
        await cookieStore.setCookie(cookie)
        _ = try await get("test-reconnect", at: address, authorization: authorization, method: "POST")
        await reopened.sendPending()
        XCTAssertEqual(reopened.items.first?.sent, true, reopened.message)
        await cookieStore.deleteCookie(cookie)
        XCTAssertEqual(
            OfflineQueue(root: shelf, monitorNetwork: false).items.first?.sent, true
        )

        let deadline = Date().addingTimeInterval(120)
        repeat {
            let data = try await get("api/library", at: address, authorization: authorization)
            let item = try XCTUnwrap(JSONDecoder().decode(Library.self, from: data).recordings.first)
            XCTAssertFalse(item.failed)
            XCTAssertEqual(item.name, "Voice café.wav")
            if item.summary && item.speakers && item.export {
                let path = "api/library/imports/\(item.key)"
                let originalBytes = try await get("\(path)/audio", at: address, authorization: authorization)
                XCTAssertEqual(originalBytes, audio)
                let transcript = try await get("\(path)/transcript", at: address, authorization: authorization)
                let text = String(decoding: transcript, as: UTF8.self)
                XCTAssertTrue(text.contains("Speaker 1:"))
                XCTAssertTrue(text.contains("Speaker 2:"))
                let summary = try await get("\(path)/summary", at: address, authorization: authorization)
                XCTAssertFalse(summary.isEmpty)
                return
            }
            try await Task.sleep(for: .seconds(2))
        } while Date() < deadline
        XCTFail("The Mac did not finish processing the simulator upload")
    }

    private func get(_ path: String, at origin: URL, authorization: String,
                     method: String = "GET") async throws -> Data {
        var request = URLRequest(url: origin.appending(path: path))
        request.httpMethod = method
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, path)
        return data
    }

    private struct Library: Decodable {
        let recordings: [Item]
    }

    private struct Item: Decodable {
        let key: String
        let name: String
        let failed: Bool
        let summary: Bool
        let speakers: Bool
        let export: Bool
    }
}
