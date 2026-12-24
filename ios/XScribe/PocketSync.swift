@preconcurrency import CoreBluetooth
import Foundation

/// Read-only Pocket file transfers using the GATT protocol documented in PROTOCOL.md.
@MainActor
final class PocketSync: NSObject, ObservableObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    struct Device: Identifiable {
        var id: UUID { peripheral.identifier }
        let name: String
        let peripheral: CBPeripheral
    }

    private struct File {
        let day: String
        let name: String
        var key: String { "\(day)/\(name)" }
    }

    private enum Phase {
        case idle, connecting, authenticating, state, directories, listing, download
    }

    @Published private(set) var devices: [Device] = []
    @Published private(set) var status = ""
    @Published private(set) var busy = false

    private static let service = uuid("A0")
    private static let audio = uuid("A1")
    private static let command = uuid("A2")
    private static let replies = uuid("A3")

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var tx: CBCharacteristic?
    private var phase = Phase.idle
    private var scanWhenReady = false
    private var timer: Task<Void, Never>?
    private var subscribed = Set<CBUUID>()
    private var sessionKey = ""
    private var dates: [String] = []
    private var files: [File] = []
    private var matches: [File] = []
    private var current: File?
    private var expectedSize: Int?
    private var bytes = 0
    private var output: FileHandle?
    private var partial: URL?
    private var copied = 0
    private var known = Set<String>()
    private var save: ((URL, String, String) throws -> Void)?

    func scan() {
        guard !busy else { return }
        devices = []
        scanWhenReady = true
        status = "Looking for Pocket recorders…"
        if let central {
            centralManagerDidUpdateState(central)
        } else {
            central = CBCentralManager(delegate: self, queue: nil)
        }
    }

    func transfer(_ device: Device, key: String, known: Set<String>,
                  save: @escaping (URL, String, String) throws -> Void) {
        guard !busy, let central, central.state == .poweredOn else { return }
        guard key.utf8.count == 16, key.utf8.allSatisfy({ (33...126).contains($0) && $0 != 38 }) else {
            status = "Enter your Pocket’s 16-character session key in Settings."
            return
        }
        central.stopScan()
        scanWhenReady = false
        devices = []
        subscribed.removeAll()
        dates = []
        files = []
        matches = []
        copied = 0
        self.known = known
        self.save = save
        sessionKey = key
        peripheral = device.peripheral
        busy = true
        phase = .connecting
        status = "Connecting to \(device.name)…"
        central.connect(device.peripheral)
        deadline(after: 15, message: "Bluetooth connection timed out.")
    }

    func stop() { finish("Sync stopped. Completed recordings are on your iPhone.") }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard scanWhenReady else { return }
        switch central.state {
        case .poweredOn:
            scanWhenReady = false
            central.scanForPeripherals(withServices: nil)
            timer?.cancel()
            timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, let self else { return }
                central.stopScan()
                self.status = self.devices.isEmpty ? "No Pocket found nearby." : "Select a Pocket to sync."
            }
        case .unknown, .resetting: break
        case .unauthorized: status = "Allow Bluetooth in iPhone Settings."
        default: status = "Bluetooth is unavailable."
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        guard name.uppercased().hasPrefix("PKT"), !devices.contains(where: { $0.id == peripheral.identifier }) else { return }
        devices.append(Device(name: name, peripheral: peripheral))
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard self.peripheral === peripheral, busy else { return }
        peripheral.delegate = self
        peripheral.discoverServices([Self.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if self.peripheral === peripheral { finish("Could not connect to the Pocket. Try again.") }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if self.peripheral === peripheral { finish("Pocket disconnected. Completed recordings are saved.") }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard self.peripheral === peripheral, let service = peripheral.services?.first(where: { $0.uuid == Self.service }),
              error == nil else {
            if self.peripheral === peripheral { finish("Pocket’s recording service is unavailable.") }
            return
        }
        peripheral.discoverCharacteristics([Self.audio, Self.command, Self.replies], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard self.peripheral === peripheral else { return }
        let channels = service.characteristics ?? []
        guard error == nil, let replies = channels.first(where: { $0.uuid == Self.replies }),
              let audio = channels.first(where: { $0.uuid == Self.audio }) else {
            finish("This Pocket does not expose the expected recording channels.")
            return
        }
        tx = channels.first(where: { $0.uuid == Self.command }) ?? replies
        peripheral.setNotifyValue(true, for: replies)
        peripheral.setNotifyValue(true, for: audio)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard self.peripheral === peripheral, phase == .connecting else { return }
        guard error == nil, characteristic.isNotifying else { finish("Could not subscribe to the Pocket."); return }
        subscribed.insert(characteristic.uuid)
        if subscribed == [Self.audio, Self.replies] {
            phase = .authenticating
            send("SK&\(sessionKey)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if self.peripheral === peripheral, error != nil { finish("The Pocket did not accept the Bluetooth request.") }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral, let data = characteristic.value, error == nil else { return }
        if characteristic.uuid == Self.audio, phase == .download {
            do {
                try output?.write(contentsOf: data)
                bytes += data.count
                if expectedSize != nil { deadline(after: 20, message: "Recording transfer stalled. Retry to finish.") }
                checkTransfer()
            } catch {
                finish("Could not save the recording to your iPhone.")
            }
        } else if characteristic.uuid == Self.replies, let reply = String(data: data, encoding: .ascii) {
            // Several replies can share one characteristic update.
            for message in reply.components(separatedBy: "MCU&").dropFirst() {
                answer(message.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0"))))
            }
        }
    }

    private func answer(_ message: String) {
        let parts = message.split(separator: "&", omittingEmptySubsequences: false).map(String.init)
        switch (phase, parts.first) {
        case (.authenticating, "SK"):
            guard parts.last == "OK" else { finish("Pocket rejected the session key."); return }
            phase = .state
            send("STE")
        case (.state, "STE"):
            guard parts.last == "0" else { finish("Stop the Pocket recording before syncing."); return }
            phase = .directories
            send("LIST_DIRS")
        case (.directories, "DIRS"):
            if parts.count == 2, parts[1].range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil,
               !dates.contains(parts[1]) { dates.append(parts[1]) }
        case (.directories, "DIRS_SUM"):
            guard let count = parts.last.flatMap(Int.init), count == dates.count else {
                finish("Pocket directory list was incomplete. Retry to sync."); return
            }
            dates.sort(by: >)
            nextDate()
        case (.listing, "F"):
            if parts.count >= 4, parts[1] == dates.last,
               parts[2].range(of: #"^(\d{14}|PH\d{12})$"#, options: .regularExpression) != nil {
                let file = File(day: parts[1], name: parts[2])
                if !matches.contains(where: { $0.key == file.key }) { matches.append(file) }
            }
        case (.listing, "LIST"):
            guard let count = parts.last.flatMap(Int.init), count == matches.count else {
                finish("Pocket recording list was incomplete. Retry to sync."); return
            }
            files.append(contentsOf: matches)
            dates.removeLast()
            nextDate()
        case (.download, "U"):
            guard let count = parts.last.flatMap(Int.init), count > 0 else { finish("Pocket supplied no file size."); return }
            expectedSize = count
            deadline(after: 20, message: "Recording transfer stalled. Retry to finish.")
            checkTransfer()
        default: break
        }
    }

    private func nextDate() {
        if let date = dates.last {
            status = "Listing Pocket recordings…"
            matches = []
            phase = .listing
            send("LIST&\(date)", timeout: 25)
        } else {
            files = files.filter { !known.contains(sourceID($0)) }
            files.reverse()
            nextFile()
        }
    }

    private func nextFile() {
        do {
            try discardPartial()
            guard let file = files.popLast() else {
                finish("Saved \(copied) new recording(s) on your iPhone.")
                return
            }
            current = file
            let path = URL.temporaryDirectory.appending(path: UUID().uuidString + ".mp3")
            partial = path
            try Data().write(to: path, options: .completeFileProtectionUntilFirstUserAuthentication)
            output = try FileHandle(forWritingTo: path)
            phase = .download
            bytes = 0
            expectedSize = nil
            status = "Downloading \(file.name)…"
            send("U&\(file.day)&\(file.name)", timeout: 25)
        } catch {
            finish("Could not prepare the local recording file.")
        }
    }

    private func checkTransfer() {
        guard let expectedSize, bytes >= expectedSize, let current, let partial else { return }
        guard bytes == expectedSize else { finish("Pocket sent an unexpected byte count. Retry to sync."); return }
        do {
            try output?.close()
            output = nil
            try save?(partial, current.name + ".mp3", sourceID(current))
            copied += 1
            phase = .connecting
            deadline(after: 0.5, message: "") { [weak self] in self?.nextFile() }
        } catch {
            finish("Could not keep the completed recording on your iPhone.")
        }
    }

    private func sourceID(_ file: File) -> String {
        "\(peripheral?.identifier.uuidString ?? "")/\(file.key)"
    }

    private func send(_ request: String, timeout: Double = 12) {
        guard let peripheral, let tx else { finish("No Bluetooth command channel."); return }
        let data = Data("APP&\(request)".utf8)
        peripheral.writeValue(data, for: tx, type: tx.properties.contains(.write) ? .withResponse : .withoutResponse)
        deadline(after: timeout, message: "Pocket did not finish its response. Retry to sync.")
    }

    private func deadline(after seconds: Double, message: String, action: (() -> Void)? = nil) {
        timer?.cancel()
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            if let action { action() } else { self?.finish(message) }
        }
    }

    private func discardPartial() throws {
        defer {
            output = nil
            partial = nil
        }
        try output?.close()
        if let partial { try FileManager.default.removeItem(at: partial) }
    }

    private func finish(_ message: String) {
        timer?.cancel()
        try? discardPartial()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        tx = nil
        save = nil
        sessionKey = ""
        phase = .idle
        busy = false
        status = message
    }

    private static func uuid(_ code: String) -> CBUUID {
        CBUUID(string: "001120\(code)-2233-4455-6677-889912345678")
    }
}
