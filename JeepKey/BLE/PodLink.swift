import Foundation
import CoreBluetooth
import os

/// Owns the Bluetooth link to the pod and the UWB ranging session.
/// One pod per phone for now.
final class PodLink: NSObject, ObservableObject {
    static let shared = PodLink()

    enum LinkState: String {
        case bluetoothOff = "Bluetooth off"
        case unauthorized = "Bluetooth not allowed"
        case idle = "Idle"
        case scanning = "Scanning"
        case connecting = "Connecting"
        case connected = "Connected"
        case ready = "Bonded + encrypted"
        case lost = "Lost"
    }

    // MARK: Published state for the monitor screen
    @Published private(set) var state: LinkState = .idle
    @Published private(set) var podName: String?
    @Published private(set) var rssiRaw: Int?
    @Published private(set) var rssiSmoothed: Double?
    @Published private(set) var lastPacket: Date?
    @Published private(set) var inRange = false
    @Published private(set) var log: [String] = []
    /// Distance the pod measured itself (cm), from message 0x30.
    @Published private(set) var podDistanceCm: Int?
    @Published private(set) var podRssi: Int?
    @Published private(set) var podRangeAt: Date?

    let ranging = RangingSession()

    // MARK: Tuning (bench/car to adjust)
    /// Buttons enable above this smoothed RSSI (dBm)...
    static let rssiEnable = -80.0
    /// ...and disable below this one (hysteresis).
    static let rssiDisable = -88.0
    /// No packet from the pod for this long = out of range.
    static let staleAfter: TimeInterval = 2.0

    private let logger = Logger(subsystem: "JeepKey", category: "pod")
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var rxChar: CBCharacteristic?
    private var rssiTimer: Timer?
    private static let restoreID = "JeepKeyCentral"
    private static let savedPodKey = "savedPodIdentifier"

    private override init() {
        super.init()
        central = CBCentralManager(
            delegate: self, queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey: Self.restoreID])
        ranging.onShareableConfig = { [weak self] data in
            self?.send(.configureAndStart, payload: data)
        }
        ranging.onLog = { [weak self] line in self?.addLog(line) }
        ranging.onPacket = { [weak self] in self?.markPacket() }
        startTimer()
    }

    // MARK: Public actions
    func forgetPod() {
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        UserDefaults.standard.removeObject(forKey: Self.savedPodKey)
        peripheral = nil
        ranging.stop()
        addLog("Forgot pod. Also remove it in iOS Settings > Bluetooth.")
        startScanOrReconnect()
    }

    func restartRanging() {
        ranging.reset()
        send(.initialize)
    }

    // MARK: Internals
    private func startScanOrReconnect() {
        guard central.state == .poweredOn else { return }
        if let idString = UserDefaults.standard.string(forKey: Self.savedPodKey),
           let id = UUID(uuidString: idString),
           let known = central.retrievePeripherals(withIdentifiers: [id]).first {
            // Pending connect never times out: iOS completes it (and wakes us)
            // when the pod comes into range, even with the app in background.
            connect(known)
            return
        }
        state = .scanning
        addLog("Scanning for pod")
        central.scanForPeripherals(withServices: [PodUUID.qnisService], options: nil)
    }

    private func connect(_ p: CBPeripheral) {
        peripheral = p
        p.delegate = self
        podName = p.name
        state = .connecting
        addLog("Connecting to \(p.name ?? p.identifier.uuidString)")
        central.connect(p, options: nil)
    }

    func send(_ id: PodMessageID, payload: Data = Data()) {
        guard let p = peripheral, let rx = rxChar else {
            addLog("Can't send \(id): not connected")
            return
        }
        var msg = Data([id.rawValue])
        msg.append(payload)
        p.writeValue(msg, for: rx, type: .withResponse)
        addLog("-> \(id) (\(msg.count) B)")
    }

    private func handleMessage(_ data: Data) {
        markPacket()
        guard let first = data.first else { return }
        guard let id = PodMessageID(rawValue: first) else {
            addLog("<- unknown 0x\(String(format: "%02X", first)) (\(data.count) B)")
            return
        }
        addLog("<- \(id) (\(data.count) B)")
        switch id {
        case .accessoryConfigurationData:
            guard let p = peripheral else { return }
            ranging.start(accessoryData: data.dropFirst(), peerID: p.identifier)
        case .accessoryUwbDidStart:
            ranging.podSaysStarted()
        case .accessoryUwbDidStop:
            ranging.podSaysStopped()
        case .podRange:
            guard data.count >= 5 else { return }
            let cm = Int(data[1]) | (Int(data[2]) << 8)
            guard cm > 0 else { return } // 0 cm = invalid reading, ignore
            podDistanceCm = cm
            podRssi = Int(Int8(bitPattern: data[3]))
            podRangeAt = Date()
        case .iOSNotify:
            if data.count >= 3 {
                let text = String(decoding: data.dropFirst(3), as: UTF8.self)
                addLog("Pod: \(text) (\(data[2]) cm)")
            }
        default:
            break
        }
    }

    private func markPacket() {
        lastPacket = Date()
    }

    private func startTimer() {
        rssiTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    private func tick() {
        if let p = peripheral, p.state == .connected { p.readRSSI() }
        updateInRange()
    }

    private func updateInRange() {
        let fresh = lastPacket.map { Date().timeIntervalSince($0) < Self.staleAfter } ?? false
        let linkUp = state == .ready || state == .connected
        var next = inRange
        if !linkUp || !fresh {
            next = false
        } else if let r = rssiSmoothed {
            if inRange { next = r > Self.rssiDisable } else { next = r > Self.rssiEnable }
        }
        if next != inRange { inRange = next }
    }

    func addLog(_ line: String) {
        logger.notice("\(line, privacy: .public)")
        NSLog("JeepKey: %@", line) // NSLog reliably reaches idevicesyslog
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
        log.insert("\(f.string(from: Date()))  \(line)", at: 0)
        if log.count > 200 { log.removeLast(log.count - 200) }
    }
}

// MARK: - CBCentralManagerDelegate
extension PodLink: CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let ps = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral], let p = ps.first {
            peripheral = p
            p.delegate = self
            addLog("Restored by iOS in background")
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if let p = peripheral, p.state == .connected {
                state = .connected
                p.discoverServices([PodUUID.qnisService, PodUUID.anisService])
            } else {
                startScanOrReconnect()
            }
        case .poweredOff: state = .bluetoothOff
        case .unauthorized: state = .unauthorized
        default: state = .idle
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        addLog("Found \(peripheral.name ?? "pod") at \(RSSI) dBm")
        central.stopScan()
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.savedPodKey)
        connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        state = .connected
        markPacket()
        addLog("Connected")
        peripheral.discoverServices([PodUUID.qnisService, PodUUID.anisService])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        addLog("Connect failed: \(error?.localizedDescription ?? "?")")
        state = .lost
        connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        addLog("Disconnected: \(error?.localizedDescription ?? "normal")")
        state = .lost
        rxChar = nil
        rssiRaw = nil
        rssiSmoothed = nil
        podDistanceCm = nil
        ranging.stop()
        updateInRange()
        connect(peripheral) // pending reconnect, wakes us when back in range
    }
}

// MARK: - CBPeripheralDelegate
extension PodLink: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        for s in peripheral.services ?? [] {
            if s.uuid == PodUUID.qnisService {
                peripheral.discoverCharacteristics([PodUUID.qnisRx, PodUUID.qnisTx], for: s)
            } else if s.uuid == PodUUID.anisService {
                peripheral.discoverCharacteristics([PodUUID.anisConfigData], for: s)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] {
            switch c.uuid {
            case PodUUID.qnisRx:
                rxChar = c
            case PodUUID.qnisTx:
                peripheral.setNotifyValue(true, for: c)
            case PodUUID.anisConfigData:
                // Encrypted read: the first time this triggers iOS pairing (bonding).
                peripheral.readValue(for: c)
            default: break
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        if let error { addLog("Notify failed: \(error.localizedDescription)"); return }
        if c.uuid == PodUUID.qnisTx && c.isNotifying {
            addLog("Pod notifications on")
            send(.initialize)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        if let error {
            addLog("Read \(c.uuid) failed: \(error.localizedDescription)")
            return
        }
        guard let v = c.value else { return }
        if c.uuid == PodUUID.anisConfigData {
            // A successful encrypted read means the link is bonded and encrypted.
            state = .ready
            markPacket()
            addLog("Bonded: Apple NI config data \(v.count) B")
        } else if c.uuid == PodUUID.qnisTx {
            handleMessage(v)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil else { return }
        let r = RSSI.intValue
        guard r < 0 else { return } // 127 = unavailable
        markPacket()
        rssiRaw = r
        // ~2 s smoothing at 2 Hz reads
        rssiSmoothed = rssiSmoothed.map { $0 * 0.75 + Double(r) * 0.25 } ?? Double(r)
        updateInRange()
    }
}
