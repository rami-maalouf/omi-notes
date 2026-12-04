#if os(iOS)
import CoreBluetooth
import Foundation

final class Pendant: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private static let service = CBUUID(string: "19B10000-E8F2-537E-4F6C-D104768A1214")
    private static let audioID = CBUUID(string: "19B10001-E8F2-537E-4F6C-D104768A1214")
    private static let codecID = CBUUID(string: "19B10002-E8F2-537E-4F6C-D104768A1214")
    private static let buttonService = CBUUID(string: "23BA7924-0000-1000-7450-346EAC492E92")
    private static let buttonID = CBUUID(string: "23BA7925-0000-1000-7450-346EAC492E92")
    private static let infoService = CBUUID(string: "180A")
    private static let modelID = CBUUID(string: "2A24")

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var audio: CBCharacteristic?
    private var button: CBCharacteristic?
    private var candidates = [UUID: CBPeripheral]()
    private var shouldScan = false
    private var acceptingAudio = false
    private(set) var preferred: UUID?
    private(set) var connection = "Disconnected"
    private(set) var name = ""
    private(set) var codec: PendantCodec?
    private(set) var codecLabel = ""
    private(set) var buttonReady = false

    var changed: () -> Void = {}
    var lost: () -> Void = {}
    var receivedAudio: (Data) -> Void = { _ in }
    var tapped: () -> Void = {}
    var audioFailed: () -> Void = {}
    var discovered: [[String: String]] {
        candidates.values.map { ["id": $0.identifier.uuidString, "name": $0.name ?? "Omi pendant"] }
            .sorted { ($0["name"] ?? "", $0["id"] ?? "") < ($1["name"] ?? "", $1["id"] ?? "") }
    }

    init(preferred: UUID?) {
        self.preferred = preferred
    }

    func initialize() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: nil, options: [
            CBCentralManagerOptionRestoreIdentifierKey: "com.rami.ominotes.pendant"
        ])
    }

    func find() {
        guard peripheral == nil else { return }
        shouldScan = true
        initialize()
        if central?.state == .poweredOn { scan() }
    }

    private func scan() {
        guard let central, !central.isScanning else { return }
        candidates.removeAll()
        connection = "Looking for Omi…"
        central.scanForPeripherals(withServices: [Self.service])
        changed()
    }

    func endSearch() {
        shouldScan = false
        central?.stopScan()
        if peripheral == nil && connection == "Looking for Omi…" {
            connection = candidates.isEmpty ? "No pendant found" : "Choose your pendant"
        }
        changed()
    }

    func select(_ id: UUID, remember: () throws -> Void) throws {
        guard let central, central.state == .poweredOn, let selected = candidates[id] else {
            throw OmiError("Scan again to find this pendant.")
        }
        try remember()
        preferred = id
        connect(selected, on: central)
    }

    private func connect(_ selected: CBPeripheral, on central: CBCentralManager) {
        endSearch()
        candidates.removeAll()
        peripheral = selected
        selected.delegate = self
        name = selected.name ?? "Omi pendant"
        connection = "Connecting…"
        if selected.state == .connected {
            selected.discoverServices([Self.service, Self.buttonService, Self.infoService])
        } else if selected.state != .connecting {
            central.connect(selected)
        }
        changed()
    }

    func disconnect() {
        preferred = nil
        endSearch()
        candidates.removeAll()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        reset()
        name = ""
        connection = "Disconnected"
        changed()
    }

    func startAudio() throws {
        guard let peripheral, let audio, codec != nil, connection == "Connected",
              !audio.isNotifying, !acceptingAudio else { throw OmiError("The pendant’s audio stream isn’t ready. Try again in a moment.") }
        acceptingAudio = true
        peripheral.setNotifyValue(true, for: audio)
    }

    func stopAudio() {
        acceptingAudio = false
        if let peripheral, let audio {
            peripheral.setNotifyValue(false, for: audio)
        }
    }

    private func reset() {
        peripheral?.delegate = nil
        peripheral = nil
        audio = nil
        button = nil
        codec = nil
        codecLabel = ""
        buttonReady = false
        acceptingAudio = false
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else {
            if peripheral != nil { lost(); reset() }
            candidates.removeAll()
            switch central.state {
            case .poweredOff: connection = "Bluetooth is off"
            case .unauthorized: connection = "Bluetooth access denied"
            case .unsupported: connection = "Unavailable"
            default: connection = "Bluetooth is starting…"
            }
            changed()
            return
        }
        if peripheral != nil { return }
        if let preferred, let known = central.retrievePeripherals(withIdentifiers: [preferred]).first {
            connect(known, on: central)
        } else if shouldScan {
            scan()
        } else {
            connection = "Disconnected"
            changed()
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState state: [String: Any]) {
        central.stopScan()
        for restored in state[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? [] {
            guard restored.identifier == preferred else {
                central.cancelPeripheralConnection(restored)
                continue
            }
            connect(restored, on: central)
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard shouldScan, candidates[peripheral.identifier] == nil else { return }
        if candidates.count < 20 { candidates[peripheral.identifier] = peripheral; changed() }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard self.peripheral === peripheral else { return }
        peripheral.discoverServices([Self.service, Self.buttonService, Self.infoService])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral === peripheral else { return }
        reset()
        name = ""
        connection = "Couldn’t connect"
        changed()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral === peripheral else { return }
        lost()
        reset()
        if peripheral.identifier == preferred, central.state == .poweredOn {
            connect(peripheral, on: central)
        } else {
            connection = "Disconnected"
            changed()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services, services.contains(where: { $0.uuid == Self.service }) else {
            connection = "Omi audio service unavailable"
            changed()
            return
        }
        for service in services {
            switch service.uuid {
            case Self.service: peripheral.discoverCharacteristics([Self.audioID, Self.codecID], for: service)
            case Self.buttonService: peripheral.discoverCharacteristics([Self.buttonID], for: service)
            case Self.infoService: peripheral.discoverCharacteristics([Self.modelID], for: service)
            default: break
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if service.uuid == Self.service {
            guard error == nil, let characteristics = service.characteristics,
                  let audio = characteristics.first(where: { $0.uuid == Self.audioID && $0.properties.contains(.notify) }),
                  let codec = characteristics.first(where: { $0.uuid == Self.codecID && $0.properties.contains(.read) }) else {
                connection = "Omi audio or codec unavailable"
                changed()
                return
            }
            self.audio = audio
            // restoration can preserve the old subscription, but never the old capture
            if audio.isNotifying { peripheral.setNotifyValue(false, for: audio) }
            peripheral.readValue(for: codec)
        } else {
            for characteristic in service.characteristics ?? [] {
                if characteristic.uuid == Self.modelID && characteristic.properties.contains(.read) {
                    peripheral.readValue(for: characteristic)
                } else if characteristic.uuid == Self.buttonID && characteristic.properties.contains(.notify) {
                    button = characteristic
                    buttonReady = characteristic.isNotifying
                    if !buttonReady { peripheral.setNotifyValue(true, for: characteristic) }
                    changed()
                }
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if characteristic === button {
            buttonReady = error == nil && characteristic.isNotifying
            changed()
        } else if characteristic === audio && acceptingAudio && (error != nil || !characteristic.isNotifying) {
            audioFailed()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        switch characteristic.uuid {
        case Self.codecID:
            guard error == nil, let id = characteristic.value?.first else {
                connection = "Couldn’t read audio codec"
                changed()
                return
            }
            codec = PendantCodec(rawValue: id)
            codecLabel = codec.map { "\($0.label) · ID \(id)" } ?? "Unsupported codec · ID \(id)"
            connection = codec == nil ? "Unsupported pendant codec" : "Connected"
            changed()
        case Self.modelID:
            if error == nil, let data = characteristic.value, let model = String(data: data, encoding: .utf8) {
                let label = model.trimmingCharacters(in: .controlCharacters.union(.whitespacesAndNewlines))
                guard !label.isEmpty else { return }
                name = label
                changed()
            }
        case Self.buttonID:
            // firmware sends a little-endian int event followed by reserved data
            if error == nil, let value = characteristic.value, value.count >= 4,
               value.prefix(4).elementsEqual([2, 0, 0, 0]) { tapped() }
        case Self.audioID:
            if acceptingAudio, error == nil, let data = characteristic.value { receivedAudio(data) }
        default: break
        }
    }
}
#endif
