import Foundation
import Network
import Security
import WebKit

struct Recording: Codable, Identifiable {
    let id: UUID
    let name: String
    let source: String?
    let date: Date
    var sent: Bool
}

enum SecretStore {
    static func get(_ key: String) -> String {
        var query = identity(key)
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func set(_ key: String, _ value: String) throws {
        var query = identity(key)
        let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8)]
        let updated = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw QueueError.keychain }
        query.merge(attributes) { _, right in right }
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw QueueError.keychain }
    }

    private static func identity(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.wisamamid.xscribe",
         kSecAttrAccount as String: key]
    }
}

enum QueueError: LocalizedError {
    case keychain, invalidHost, signIn, response(Int), badFile, missingReceipt
    var errorDescription: String? {
        switch self {
        case .keychain: "Could not save credentials to iPhone Keychain."
        case .invalidHost: "Enter an HTTPS address for your Mac library."
        case .signIn: "Open Library and sign in to Cloudflare, then retry."
        case .response(let status): "The Mac library returned HTTP \(status)."
        case .badFile: "Choose a supported audio file."
        case .missingReceipt: "The Mac library did not confirm receipt. The recording is still on your iPhone."
        }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class OfflineQueue: ObservableObject {
    @Published private(set) var items: [Recording] = []
    @Published private(set) var sending: UUID?
    @Published var message = ""

    private let files = FileManager.default
    private let root: URL
    private let monitor = NWPathMonitor()
    private let session: URLSession

    init(root: URL = URL.applicationSupportDirectory.appending(
        path: "OfflineRecordings", directoryHint: .isDirectory
    ), monitorNetwork: Bool = true) {
        self.root = root
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 120
        session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        do {
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            var folder = root
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            items = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
                .compactMap { folder in
                    guard let data = try? Data(contentsOf: folder.appending(path: "recording.json")) else { return nil }
                    return try? JSONDecoder().decode(Recording.self, from: data)
                }.sorted { $0.date > $1.date }
        } catch {
            message = error.localizedDescription
        }
        if monitorNetwork {
            monitor.pathUpdateHandler = { [weak self] path in
                if path.status == .satisfied {
                    Task { @MainActor in await self?.sendPending() }
                }
            }
            monitor.start(queue: DispatchQueue(label: "com.wisamamid.xscribe.reachability"))
        }
    }

    func store(_ url: URL, name: String, source: String? = nil) throws {
        if let source, items.contains(where: { $0.source == source }) { return }
        let name = URL(filePath: name).lastPathComponent
        guard ["m4a", "mp3", "wav", "aac", "flac", "aiff", "ogg", "opus"].contains(
            URL(filePath: name).pathExtension.lowercased()
        ) else { throw QueueError.badFile }
        let item = Recording(id: UUID(), name: name, source: source, date: Date(), sent: false)
        let stage = root.appending(path: ".\(item.id.uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: stage, withIntermediateDirectories: false,
                                  attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        defer { try? files.removeItem(at: stage) }
        try files.copyItem(at: url, to: stage.appending(path: item.name))
        try persist(item, in: stage)
        try files.moveItem(at: stage, to: directory(item))
        items.insert(item, at: 0)
    }

    func audio(_ item: Recording) -> URL { directory(item).appending(path: item.name) }

    func remove(_ item: Recording) {
        guard item.sent, sending != item.id else { return }
        do {
            try files.removeItem(at: directory(item))
            items.removeAll { $0.id == item.id }
        } catch {
            message = error.localizedDescription
        }
    }

    private func directory(_ item: Recording) -> URL {
        root.appending(path: item.id.uuidString, directoryHint: .isDirectory)
    }

    private func persist(_ item: Recording, in folder: URL) throws {
        try JSONEncoder().encode(item).write(to: folder.appending(path: "recording.json"), options: .atomic)
    }

    static func libraryURL() -> URL? {
        let address = UserDefaults.standard.string(forKey: "libraryURL") ?? "https://xscribe.wisamamid.com"
        guard let parts = URLComponents(string: address),
              parts.scheme == "https", parts.host != nil, parts.user == nil,
              parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else { return nil }
        return parts.url
    }

    func sendPending() async {
        guard sending == nil, let item = items.reversed().first(where: { !$0.sent }) else { return }
        guard let address = Self.libraryURL(), let host = address.host() else {
            message = QueueError.invalidHost.localizedDescription
            return
        }
        let password = SecretStore.get("mac:\(host)")
        guard !password.isEmpty else {
            message = "Set your Mac library password in Settings."
            return
        }
        sending = item.id
        defer { sending = nil }
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies().filter { cookie in
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return (host == domain || host.hasSuffix("." + domain))
                && cookie.name.hasPrefix("CF_") && "/api/import".hasPrefix(cookie.path)
                && (cookie.expiresDate ?? .distantFuture) > Date()
        }
        for var pending in items.reversed() where !pending.sent {
            sending = pending.id
            do {
                var request = URLRequest(url: address.appending(path: "api/import"))
                request.httpMethod = "POST"
                request.setValue("1", forHTTPHeaderField: "X-Pocket-Action")
                let name = pending.name.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
                request.setValue(name, forHTTPHeaderField: "X-Audio-Name")
                let basic = Data("pocket:\(password)".utf8).base64EncodedString()
                request.setValue("Basic " + basic, forHTTPHeaderField: "Authorization")
                for (key, value) in HTTPCookie.requestHeaderFields(with: cookies) {
                    request.setValue(value, forHTTPHeaderField: key)
                }
                let (data, response) = try await session.upload(for: request, fromFile: audio(pending))
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                if [302, 303, 307, 308, 403].contains(code) { throw QueueError.signIn }
                guard (200...299).contains(code) else { throw QueueError.response(code) }
                guard let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
                      !receipt.key.isEmpty else { throw QueueError.missingReceipt }
                pending.sent = true
                try persist(pending, in: directory(pending))
                if let index = items.firstIndex(where: { $0.id == pending.id }) { items[index] = pending }
                message = "Sent to the Mac mini."
            } catch {
                message = error.localizedDescription
                return
            }
        }
    }

    private struct Receipt: Decodable { let key: String }
}
