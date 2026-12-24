import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import WebKit

@main
struct XScribeApp: App {
    var body: some Scene { WindowGroup { CompanionView() } }
}

struct CompanionView: View {
    @StateObject private var queue = OfflineQueue()
    @StateObject private var pocket = PocketSync()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("libraryURL") private var libraryAddress = "https://xscribe.wisamamid.com"
    @State private var chooseFiles = false
    @State private var settings = false
    @State private var player: AVAudioPlayer?
    @State private var playing: UUID?
    @State private var tab = 0
    @State private var libraryIssue: String?
    @State private var libraryGeneration = 0

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack {
                List {
                    Section("Pocket recorder") {
                        if pocket.busy {
                            Button("Stop sync", role: .cancel) { pocket.stop() }
                        } else {
                            Button("Find nearby Pocket", systemImage: "wave.3.right") { pocket.scan() }
                            ForEach(pocket.devices) { device in
                                Button(device.name) {
                                    let known = Set(queue.items.compactMap(\.source))
                                    pocket.transfer(device, key: SecretStore.get("pocket-device"), known: known) {
                                        url, name, source in
                                        try queue.store(url, name: name, source: source)
                                    }
                                }
                            }
                        }
                        if !pocket.status.isEmpty { Text(pocket.status).foregroundStyle(.secondary) }
                    }
                    Section("On this iPhone") {
                        Button("Import from Files", systemImage: "square.and.arrow.down") { chooseFiles = true }
                        Button("Send pending to Mac", systemImage: "arrow.up.circle") {
                            Task { await queue.sendPending() }
                        }
                        .disabled(queue.sending != nil || queue.items.allSatisfy(\.sent))
                        ForEach(queue.items) { item in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(item.name)
                                    Text(item.sent ? "Sent to Mac" : queue.sending == item.id ? "Sending…" : "Waiting to send")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button {
                                    play(item)
                                } label: {
                                    Image(systemName: playing == item.id && player?.isPlaying == true ? "stop.circle" : "play.circle")
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Play or stop \(item.name)")
                            }
                            .swipeActions {
                                if item.sent {
                                    Button("Remove from iPhone", role: .destructive) { queue.remove(item) }
                                }
                            }
                        }
                        if !queue.message.isEmpty { Text(queue.message).foregroundStyle(.secondary) }
                    }
                }
                .navigationTitle("XScribe")
                .toolbar { Button("Settings", systemImage: "gearshape") { settings = true } }
            }
            .tabItem { Label("Recordings", systemImage: "waveform") }
            .tag(0)

            NavigationStack {
                if let address = OfflineQueue.libraryURL() {
                    LibraryView(address: address, finished: { issue in
                        libraryIssue = issue
                        if issue == nil { Task { await queue.sendPending() } }
                    })
                        .id("\(libraryAddress)-\(libraryGeneration)")
                        .overlay {
                            if let libraryIssue {
                                ContentUnavailableView {
                                    Label("Mac library unavailable", systemImage: "wifi.exclamationmark")
                                } description: {
                                    Text(libraryIssue)
                                } actions: {
                                    Button("Retry") {
                                        self.libraryIssue = nil
                                        libraryGeneration += 1
                                    }
                                }
                            }
                        }
                        .navigationTitle("Mac library")
                        .navigationBarTitleDisplayMode(.inline)
                } else {
                    ContentUnavailableView("Mac library address is missing", systemImage: "link")
                }
            }
            .tabItem { Label("Library", systemImage: "books.vertical") }
            .tag(1)
        }
        .sheet(isPresented: $settings) { SettingsView(address: $libraryAddress) }
        .fileImporter(isPresented: $chooseFiles, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            do {
                for file in try result.get() {
                    let accessed = file.startAccessingSecurityScopedResource()
                    defer { if accessed { file.stopAccessingSecurityScopedResource() } }
                    try queue.store(file, name: file.lastPathComponent)
                }
                Task { await queue.sendPending() }
            } catch {
                queue.message = error.localizedDescription
            }
        }
        .onChange(of: scenePhase) { _, value in
            if value == .active { Task { await queue.sendPending() } }
        }
        .onChange(of: pocket.busy) { _, value in
            if !value { Task { await queue.sendPending() } }
        }
        .onChange(of: libraryAddress) { _, _ in libraryIssue = nil }
    }

    private func play(_ item: Recording) {
        if playing == item.id, player?.isPlaying == true {
            player?.stop()
            playing = nil
            return
        }
        do {
            player?.stop()
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            player = try AVAudioPlayer(contentsOf: queue.audio(item))
            player?.play()
            playing = item.id
        } catch {
            queue.message = error.localizedDescription
        }
    }
}

struct SettingsView: View {
    @Binding var address: String
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var password = ""
    @State private var key = ""
    @State private var error = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Mac library") {
                    TextField("HTTPS library address", text: $draft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    SecureField("Mac library password", text: $password)
                        .textContentType(.password)
                    Text("Open the Library tab to sign in to Cloudflare Access.")
                }
                Section("Pocket recorder") {
                    SecureField("Pocket session key", text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Text("Use the same key as the Mac for a recorder that is already paired.")
                }
                if !error.isEmpty { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: save) }
            }
            .onAppear {
                draft = address
                key = SecretStore.get("pocket-device")
                if let host = OfflineQueue.libraryURL()?.host() { password = SecretStore.get("mac:\(host)") }
            }
            .onChange(of: draft) { previous, updated in
                let oldHost = URL(string: previous)?.host()
                if let newHost = URL(string: updated)?.host(), oldHost != newHost {
                    password = SecretStore.get("mac:\(newHost)")
                }
            }
        }
    }

    private func save() {
        let address = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: address), parts.scheme == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, parts.path.isEmpty || parts.path == "/" else {
            error = QueueError.invalidHost.localizedDescription
            return
        }
        do {
            try SecretStore.set("mac:\(host)", password)
            try SecretStore.set("pocket-device", key)
            self.address = address
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct LibraryView: UIViewRepresentable {
    let address: URL
    let finished: (String?) -> Void

    func makeUIView(context: Context) -> WKWebView {
        let web = WKWebView()
        web.navigationDelegate = context.coordinator
        web.load(URLRequest(url: address))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(address: address, finished: finished) }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let address: URL
        let finished: (String?) -> Void

        init(address: URL, finished: @escaping (String?) -> Void) {
            self.address = address
            self.finished = finished
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if webView.url?.host() == address.host(), webView.url?.path() == "/" { finished(nil) }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { finished(error.localizedDescription) }
        }

        func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                     completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let space = challenge.protectionSpace
            if space.authenticationMethod == NSURLAuthenticationMethodHTTPBasic,
               space.host == address.host(), space.protocol == "https",
               space.port == (address.port ?? 443), challenge.previousFailureCount == 0 {
                let password = SecretStore.get("mac:\(space.host)")
                if !password.isEmpty {
                    completionHandler(.useCredential, URLCredential(user: "pocket", password: password, persistence: .forSession))
                    return
                }
            }
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
