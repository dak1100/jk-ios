import Foundation
import CoreBluetooth
import os
import UIKit

/// Owns the Bluetooth link to the pod and the UWB ranging session.
/// One pod per phone for now.
final class PodLink: NSObject, ObservableObject {
    static let shared = PodLink()

    enum LinkState: String {
        case bluetoothOff = "Bluetooth off"
        case unauthorized = "Bluetooth not allowed"
        case setup = "Pod not set up"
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
    /// Number of 0x30 messages received since launch.
    @Published private(set) var podRangeCount = 0
    /// Last command outcome for the monitor screen.
    @Published private(set) var commandStatus: String?
    /// Progress of the last command: 0 none, 1 sent, 2 pod received (challenge), 3 signed, 4 result.
    @Published private(set) var commandStep = 0
    /// Command the progress refers to.
    @Published private(set) var lastCommand: PodCommand?
    /// Outcome of the last command (nil while in progress).
    @Published private(set) var lastResultOK: Bool?
    /// Command waiting for the pod's challenge or result.
    @Published private(set) var pendingCommand: PodCommand?
    /// Raw 0x44 bytes, and the decoded status.
    @Published private(set) var vehicleStatus: Data?
    @Published private(set) var vehicle: VehicleStatus?
    /// Set when a remote start's 0x43 "done" arrives; cleared when the engine is confirmed running or after 30 s.
    @Published private(set) var awaitingEngine = false
    /// Slot the pod gave us at enrolment (nil = not enrolled yet).
    @Published private(set) var enrolledSlot: UInt8? =
        UserDefaults.standard.object(forKey: PodLink.slotKey).map { UInt8(truncatingIfNeeded: $0 as? Int ?? 0) }

    let ranging = RangingSession()
    /// AccessorySetupKit pairing (iOS 18+). On iOS 26+ only ASK-paired accessories
    /// get the app relaunched after a swipe-away or reboot.
    let setup = PodSetup()

    // MARK: Tuning (bench/car to adjust)
    /// Buttons enable above this smoothed RSSI (dBm)...
    static let rssiEnable = -80.0
    /// ...and disable below this one (hysteresis).
    static let rssiDisable = -88.0
    /// No packet from the pod for this long = out of range.
    static let staleAfter: TimeInterval = 2.0

    private let logger = Logger(subsystem: "JeepKey", category: "pod")
    private var central: CBCentralManager!
    /// Restore ID only for the first central of a process (two managers with one ID would clash).
    private var usedRestoreID = false
    private var peripheral: CBPeripheral?
    private var rxChar: CBCharacteristic?
    private var rssiTimer: Timer?
    private static let restoreID = "JeepKeyCentral"
    private static let savedPodKey = "savedPodIdentifier"
    private static let slotKey = "enrolledSlot"
    private static let seqKey = "phoneSeq"
    /// Pod drops a 0x42 that arrives more than 1 s after its 0x41; give up waiting after this.
    static let commandTimeout: TimeInterval = 5.0
    private var pendingSeq: UInt32 = 0
    private var pendingParam: UInt8 = 0
    private var shareableSentAfterConfig = true
    /// Last QNIS notification from the pod (RSSI reads don't count).
    private var lastNotifyAt: Date?
    /// Remote start run time in minutes (app setting, default 10).
    @Published var remoteRunMinutes: Int = {
        let v = UserDefaults.standard.integer(forKey: "remoteRunMinutes")
        return v == 0 ? 10 : v
    }() {
        didSet { UserDefaults.standard.set(remoteRunMinutes, forKey: "remoteRunMinutes") }
    }
    private var pendingAt: Date?

    private override init() {
        super.init()
        // Already set up through ASK (or iOS < 18): create the central at once, so a
        // background relaunch by iOS restores the pending connect without waiting.
        if PodSetup.isDone { makeCentral() }
        setup.onLog = { [weak self] line in self?.addLog(line) }
        setup.onPickerWillShow = { [weak self] in self?.dropCentral() }
        setup.onReady = { [weak self] id in
            guard let self else { return }
            UserDefaults.standard.set(id.uuidString, forKey: Self.savedPodKey)
            if self.central == nil { self.makeCentral() }
            else if self.peripheral?.identifier != id { self.startScanOrReconnect() }
        }
        setup.onRemoved = { [weak self] in
            guard let self else { return }
            UserDefaults.standard.removeObject(forKey: Self.savedPodKey)
            self.dropCentral()
        }
        let legacy = UserDefaults.standard.string(forKey: Self.savedPodKey).flatMap(UUID.init(uuidString:))
        setup.start(legacyPodID: PodSetup.isDone ? nil : legacy)
        if setup.phase == .unsupported, central == nil { makeCentral() }
        if central == nil { state = .setup }
        ranging.onShareableConfig = { [weak self] data in
            self?.shareableSentAfterConfig = true
            self?.send(.configureAndStart, payload: data)
        }
        ranging.onLog = { [weak self] line in self?.addLog(line) }
        ranging.onPacket = { [weak self] in self?.hbNI += 1; self?.markPacket() }
        ranging.onNeedsRestart = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                guard let self, self.rxChar != nil else { return }
                self.addLog("NI ended: redoing handshake")
                self.restartRanging()
            }
        }
        startTimer()
    }

    private func makeCentral() {
        var opts: [String: Any] = [:]
        if !usedRestoreID {
            opts[CBCentralManagerOptionRestoreIdentifierKey] = Self.restoreID
            usedRestoreID = true
        } else {
            addLog("New Bluetooth manager without restore ID; relaunch works again after the next app start")
        }
        central = CBCentralManager(delegate: self, queue: .main, options: opts)
    }

    /// ASK and plain CoreBluetooth are mutually exclusive: drop the central while the picker is up.
    private func dropCentral() {
        guard let c = central else { return }
        if let p = peripheral { c.cancelPeripheralConnection(p) }
        if c.isScanning { c.stopScan() }
        c.delegate = nil
        central = nil
        peripheral = nil
        rxChar = nil
        podSessionMaybeRunning = false
        stopRequestedAt = nil
        ranging.stop()
        state = .setup
    }

    // MARK: Public actions
    func forgetPod() {
        if setup.phase == .unsupported {
            if let p = peripheral { central.cancelPeripheralConnection(p) }
            UserDefaults.standard.removeObject(forKey: Self.savedPodKey)
            peripheral = nil
            ranging.stop()
            addLog("Forgot pod. Also remove it in iOS Settings > Bluetooth.")
            startScanOrReconnect()
            return
        }
        UserDefaults.standard.removeObject(forKey: Self.savedPodKey)
        dropCentral()
        setup.removePod() // also removes the iOS Bluetooth pairing
        addLog("Forgot pod. Tap Set up pod to pair again.")
    }

    /// True from our 0x0B until the pod reports a stop (0x03) or the link drops: the pod may
    /// have a UWB session running. Pod fw (RC1) starts a second session on top of a running
    /// one if it gets 0x0A then 0x0B again, and UWB then hangs for good.
    private var podSessionMaybeRunning = false
    /// Set by didConnect: this link is fresh, so the pod has no UWB session yet.
    private var connectedHere = false
    /// One connection = one setup pass. iOS sometimes reports didConnect / notify-on twice
    /// for one link (seen with v0.5.1 after a restore), which ran two handshakes at once.
    private var linkSetUp = false
    private var notifyHandled = false
    // Heartbeat counters (logged every 10 s while connected) to see what still arrives.
    private var hbNotify = 0, hbRange = 0, hbRssi = 0, hbNI = 0
    private var hbAt = Date()
    private var quietKickAt: Date?
    /// We sent 0x0C and wait for its 0x03 (so that 0x03 isn't treated as unsolicited).
    private var stopRequestedAt: Date?
    /// Backoff for recoveries after an unsolicited 0x03 (A4): 5, 15, 30, then 60 s.
    private var recoverStep = 0
    private var recoverPending = false

    /// The one redo path (A1): 0x0C stop first if the pod may be ranging, wait up to 1 s
    /// for its 0x03, then a new NISession via 0x0A.
    func restartRanging() {
        ranging.reset()
        guard podSessionMaybeRunning else { sendInit(); return }
        let asked = Date()
        stopRequestedAt = asked
        send(.stop)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.stopRequestedAt == asked, self.rxChar != nil else { return }
            self.addLog("No 0x03 within 1 s of 0x0C; sending 0x0A anyway")
            self.stopRequestedAt = nil
            self.podSessionMaybeRunning = false
            self.sendInit()
        }
    }

    private func sendInit() {
        send(.initialize)
        // The pod always answers 0x0A with 0x01. If nothing comes back, the link is a
        // zombie (pod rebooted or stuck): drop it and reconnect instead of waiting.
        let sentAt = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, let p = self.peripheral, p.state == .connected else { return }
            if let rx = self.lastNotifyAt, rx > sentAt { return }
            self.addLog("Pod didn't answer init in 5 s: dropping the link and reconnecting")
            self.central?.cancelPeripheralConnection(p) // didDisconnect re-connects
        }
    }

    /// Called when the app comes to the foreground.
    func appBecameActive() {
        guard central != nil else { return } // pod not set up yet
        guard let p = peripheral else { startScanOrReconnect(); return }
        switch p.state {
        case .connected:
            let quiet = lastNotifyAt.map { Date().timeIntervalSince($0) > 5 } ?? true
            let inHandshake = handshakeStartedAt.map { Date().timeIntervalSince($0) < 30 } ?? false
            if quiet && !inHandshake { addLog("Foreground: link quiet, checking pod"); restartRanging() }
        case .connecting:
            addLog("Foreground: reconnect pending, retrying")
            central.cancelPeripheralConnection(p)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.peripheral === p, p.state == .disconnected else { return }
                self.connect(p)
            }
        default:
            connect(p)
        }
    }

    // MARK: Enrolment and signed commands

    /// Bench first cut: sends 0x48 ENROLL_BEGIN with our public key. The pod takes
    /// slot 0 while no phone is enrolled and answers 0x4A.
    func enroll() {
        do {
            let pub = try CommandKey.publicKey()
            addLog("Enrolling key \(CommandKey.fingerprint())")
            send(.enrollBegin, payload: pub)
            commandStatus = "Enrolment sent, waiting for pod"
        } catch {
            addLog("Key error: \(error)")
            commandStatus = "Key error: \(error)"
        }
    }

    /// Forget our slot locally (does not remove the key from the pod).
    func forgetEnrolment() {
        UserDefaults.standard.removeObject(forKey: Self.slotKey)
        enrolledSlot = nil
        addLog("Enrolment forgotten on phone")
    }

    /// App button: 0x40 CMD_REQUEST, reason 2. The pod answers 0x41, we sign, it answers 0x43.
    func sendCommand(_ cmd: PodCommand) {
        if let p = pendingCommand, let t = pendingAt, Date().timeIntervalSince(t) < Self.commandTimeout {
            commandStatus = "Busy with \(p.title)"
            return
        }
        let slot = enrolledSlot ?? 0
        let seq = nextSeq()
        pendingCommand = cmd
        pendingSeq = seq
        pendingAt = Date()
        let param: UInt8 = cmd == .remoteStart ? UInt8(clamping: remoteRunMinutes) : 0
        pendingParam = param
        var payload = Data([slot, cmd.rawValue, PodReason.appButton.rawValue])
        payload.append(contentsOf: seq.littleEndianBytes)
        payload.append(param)
        commandStatus = "\(cmd.title): sent"
        lastCommand = cmd
        commandStep = 1
        lastResultOK = nil
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        send(.cmdRequest, payload: payload)
        armTimeout(seq: seq, title: cmd.title)
    }

    private func armTimeout(seq: UInt32, title: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.commandTimeout) { [weak self] in
            guard let self, self.pendingSeq == seq, self.pendingCommand != nil else { return }
            self.pendingCommand = nil
            self.lastResultOK = false
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            self.commandStatus = "\(title): no answer from pod"
            self.addLog("\(title) seq \(seq): no answer in \(Int(Self.commandTimeout)) s")
        }
    }

    /// Persistent, strictly increasing sequence number (pod rejects anything not above the last one).
    private func nextSeq() -> UInt32 {
        let d = UserDefaults.standard
        let next = UInt32(truncatingIfNeeded: d.integer(forKey: Self.seqKey) + 1)
        d.set(Int(next), forKey: Self.seqKey)
        return next
    }

    private func handleChallenge(_ data: Data) {
        guard let ch = CommandChallenge(data) else {
            addLog("Bad 0x41 (\(data.count) B): \(data.hex)")
            return
        }
        let slot = enrolledSlot ?? 0
        let seq: UInt32
        var param: UInt8 = 0
        if let p = pendingCommand, p.rawValue == ch.cmd, ch.reason == PodReason.appButton.rawValue {
            seq = pendingSeq
            param = pendingParam
            commandStep = 2
        } else if (ch.cmd == PodCommand.unlock.rawValue && ch.reason == PodReason.walkUp.rawValue)
                    || (ch.cmd == PodCommand.lock.rawValue && ch.reason == PodReason.walkAway.rawValue) {
            // Hands-free walk-up unlock / walk-away lock: the only commands signed without a tap (P3).
            seq = nextSeq()
            pendingCommand = PodCommand(rawValue: ch.cmd)
            pendingSeq = seq
            pendingAt = Date()
            lastCommand = PodCommand(rawValue: ch.cmd)
            commandStep = 2
            lastResultOK = nil
            armTimeout(seq: seq, title: PodCommand(rawValue: ch.cmd)?.title ?? "Command")
            addLog("Pod asks hands-free \(PodCommand(rawValue: ch.cmd)?.title ?? "?")")
        } else {
            addLog("Refused to sign cmd \(ch.cmd) reason \(ch.reason): not requested")
            return
        }
        do {
            let t0 = Date()
            let sig = try CommandKey.sign(ch.signedBytes(slot: slot, seq: seq, param: param))
            var payload = Data([slot])
            payload.append(contentsOf: seq.littleEndianBytes)
            payload.append(sig)
            send(.cmdAuth, payload: payload)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            addLog("Signed cmd \(ch.cmd) seq \(seq) in \(ms) ms, vid \(ch.vehicleID.hex)")
            commandStep = 3
            commandStatus = "\(pendingCommand?.title ?? "Command"): signed, waiting for result"
        } catch {
            addLog("Sign failed: \(error)")
            commandStatus = "Sign failed: \(error)"
            pendingCommand = nil
            lastResultOK = false
        }
    }

    private func handleResult(_ data: Data) {
        guard data.count >= 4 else { addLog("Short 0x43: \(data.hex)"); return }
        let cmd = PodCommand(rawValue: data[1])?.title ?? "cmd \(data[1])"
        var text = "\(cmd): \(PodCodes.result(data[2]))"
        if let d = PodCodes.detail(data[3]) { text += " (\(d))" }
        if let t = pendingAt, pendingCommand != nil {
            text += String(format: ", %.2f s", Date().timeIntervalSince(t))
        }
        commandStatus = text
        pendingCommand = nil
        lastCommand = PodCommand(rawValue: data[1]) ?? lastCommand
        commandStep = 4
        lastResultOK = data[2] == 0
        if data[1] == PodCommand.remoteStart.rawValue && data[2] == 0 && !(vehicle?.remoteRunning ?? false) {
            awaitingEngine = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                guard let self, self.awaitingEngine else { return }
                self.awaitingEngine = false
                self.commandStatus = "Start accepted, but no running engine reported within 30 s"
                self.addLog("Start accepted, but no running engine reported within 30 s")
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            }
        }
        UINotificationFeedbackGenerator().notificationOccurred(data[2] == 0 ? .success : .error)
        addLog("Result \(text)")
    }

    private func handleEnrollResult(_ data: Data) {
        guard data.count >= 3 else { addLog("Short 0x4A: \(data.hex)"); return }
        let slot = data[1], result = data[2]
        if result == 0 {
            UserDefaults.standard.set(Int(slot), forKey: Self.slotKey)
            enrolledSlot = slot
            commandStatus = "Enrolled in slot \(slot)"
        } else {
            commandStatus = "Enrolment refused (code \(result))"
        }
        addLog(commandStatus ?? "")
    }

    // MARK: Internals
    private func startScanOrReconnect() {
        guard let central, central.state == .poweredOn else { return }
        if let idString = UserDefaults.standard.string(forKey: Self.savedPodKey),
           let id = UUID(uuidString: idString),
           let known = central.retrievePeripherals(withIdentifiers: [id]).first {
            // Pending connect never times out: iOS completes it (and wakes us)
            // when the pod comes into range, even with the app in background.
            connect(known)
            return
        }
        if let up = central.retrieveConnectedPeripherals(withServices: [PodUUID.qnisService]).first {
            addLog("Pod already connected at OS level; attaching")
            UserDefaults.standard.set(up.identifier.uuidString, forKey: Self.savedPodKey)
            connect(up)
            return
        }
        state = .scanning
        addLog("Scanning for pod")
        central.scanForPeripherals(withServices: [PodUUID.qnisService], options: nil)
    }

    private func connect(_ p: CBPeripheral) {
        guard let central else { return }
        if peripheral === p && (p.state == .connecting || p.state == .connected) && state != .lost {
            return // already in hand: a second connect() makes iOS report didConnect twice
        }
        peripheral = p
        p.delegate = self
        podName = p.name
        state = .connecting
        addLog("Connecting to \(p.name ?? p.identifier.uuidString)")
        central.connect(p, options: nil)
        // Fallback: if the pending connect to the saved pod hasn't completed in 8 s,
        // also scan for the pod's service (it may advertise under a new address).
        let id = p.identifier
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, let central = self.central, central.state == .poweredOn,
                  self.peripheral?.identifier == id, self.peripheral?.state != .connected,
                  !central.isScanning else { return }
            self.addLog("Still not connected after 8 s: scanning for any pod")
            central.scanForPeripherals(withServices: [PodUUID.qnisService], options: nil)
        }
    }

    private func scheduleRecover(reason: String) {
        guard !recoverPending else { return }
        let delays: [TimeInterval] = [5, 15, 30, 60]
        let delay = delays[min(recoverStep, delays.count - 1)]
        recoverStep += 1
        recoverPending = true
        addLog("Pod stopped UWB (\(reason)): new handshake in \(Int(delay)) s")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.recoverPending = false
            guard self.rxChar != nil else { return }
            self.restartRanging()
        }
    }

    func send(_ id: PodMessageID, payload: Data = Data()) {
        guard let p = peripheral, let rx = rxChar else {
            addLog("Can't send \(id): not connected")
            return
        }
        if id == .initialize { handshakeStartedAt = Date() }
        if id == .configureAndStart { podSessionMaybeRunning = true }
        var msg = Data([id.rawValue])
        msg.append(payload)
        p.writeValue(msg, for: rx, type: .withResponse)
        addLog("-> \(id) (\(msg.count) B): \(msg.prefix(12).hex)\(msg.count > 12 ? " …" : "")")
    }

    private func handleMessage(_ data: Data) {
        hbNotify += 1
        markPacket()
        lastNotifyAt = Date()
        guard let first = data.first else { return }
        guard let id = PodMessageID(rawValue: first) else {
            addLog("<- unknown 0x\(String(format: "%02X", first)) (\(data.count) B)")
            return
        }
        if id != .podRange { addLog("<- \(id) (\(data.count) B)") }
        switch id {
        case .accessoryConfigurationData:
            guard let p = peripheral else { return }
            shareableSentAfterConfig = false
            ranging.start(accessoryData: data.dropFirst(), peerID: p.identifier)
            // A3: retry at 15 s and only in the foreground; in background iOS may still be preparing it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self, !self.shareableSentAfterConfig, self.rxChar != nil,
                      UIApplication.shared.applicationState == .active else { return }
                self.addLog("NI made no shareable config 15 s after 0x01: redoing handshake")
                self.restartRanging()
            }
        case .accessoryUwbDidStart:
            handshakeStartedAt = nil
            recoverStep = 0
            ranging.podSaysStarted()
        case .accessoryUwbDidStop:
            podSessionMaybeRunning = false
            ranging.podSaysStopped()
            if stopRequestedAt != nil {
                // Answer to our own 0x0C: carry on with the redo.
                stopRequestedAt = nil
                sendInit()
            } else {
                // A4: the pod ended UWB by itself. The notification also wakes us in background.
                scheduleRecover(reason: data.count > 1 ? "reason \(data[1])" : "no reason")
            }
        case .podRange:
            guard data.count >= 5 else { return }
            let cm = Int(data[1]) | (Int(data[2]) << 8)
            guard cm > 0 else { return } // 0 cm = invalid reading, ignore
            podDistanceCm = cm
            podRssi = Int(Int8(bitPattern: data[3]))
            podRangeAt = Date()
            podRangeCount += 1
            hbRange += 1
            if podRangeCount == 1 { addLog("First pod range (0x30): \(cm) cm, seq \(data[4])") }
        case .cmdChallenge:
            handleChallenge(data)
        case .cmdResult:
            handleResult(data)
        case .enrollResult:
            handleEnrollResult(data)
        case .vehicleStatus:
            vehicleStatus = data.dropFirst()
            let old = vehicle
            vehicle = VehicleStatus(data)
            if let v = vehicle, v != old {
                addLog("Vehicle: ign \(v.ignitionText), F20 \(v.f20 ? 1 : 0), \(v.locked ? "locked" : "unlocked"), remote \(v.remoteText)")
                if awaitingEngine && v.remoteRunning {
                    awaitingEngine = false
                    commandStatus = "Engine running (remote start, \(remoteRunMinutes) min)"
                    addLog(commandStatus ?? "")
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
            }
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
        rangingWatchdog()
        quietWatchdog()
        heartbeat()
    }

    private func heartbeat() {
        let now = Date()
        guard now.timeIntervalSince(hbAt) >= 10 else { return }
        hbAt = now
        guard let p = peripheral, p.state == .connected else { return }
        let app: String
        switch UIApplication.shared.applicationState {
        case .active: app = "fg"
        case .inactive: app = "inactive"
        default: app = "bg"
        }
        addLog("hb \(app): notify \(hbNotify), 0x30 \(hbRange), rssi \(hbRssi), NI \(hbNI), \(ranging.status)")
        hbNotify = 0; hbRange = 0; hbRssi = 0; hbNI = 0
    }

    /// Connected and in the foreground, but nothing at all from the pod for 10 s (the pod
    /// sends 0x30 at ~2 Hz while ranging): redo the handshake. If the pod doesn't answer,
    /// the zombie check in sendInit() drops the link and reconnects.
    private func quietWatchdog() {
        guard let p = peripheral, p.state == .connected, rxChar != nil,
              UIApplication.shared.applicationState == .active,
              stopRequestedAt == nil else { return }
        if let h = handshakeStartedAt, Date().timeIntervalSince(h) < 15 { return }
        let quietFor = lastNotifyAt.map { Date().timeIntervalSince($0) } ?? .infinity
        guard quietFor >= 10 else { return }
        if let k = quietKickAt, Date().timeIntervalSince(k) < 20 { return }
        quietKickAt = Date()
        addLog("Nothing from pod for \(quietFor.isFinite ? "\(Int(quietFor)) s" : "ever"): redoing handshake")
        restartRanging()
    }

    // MARK: NI watchdog
    // The NI handshake (0x0A -> 0x01 -> NISession -> 0x0B) can fail silently, e.g. if it ran
    // before the link was encrypted, or iOS invalidated the session. While connected with no
    // UWB distance (phone or pod) for a while, redo the handshake, backing off up to 60 s.
    private var niKickAt: Date?
    private var niBackoff: TimeInterval = 30
    /// Set on 0x0A, cleared when the pod confirms UWB start (0x02). A restart
    /// inside this window would tear down a session that is still coming up
    /// (after a reconnect iOS takes ~9 s to start ranging).
    private var handshakeStartedAt: Date?

    private func rangingWatchdog() {
        guard rxChar != nil, state == .ready || state == .connected,
              UIApplication.shared.applicationState == .active else {
            niKickAt = nil; niBackoff = 30; return
        }
        if let h = handshakeStartedAt, Date().timeIntervalSince(h) < 30 { return }
        let lastRange = [ranging.lastUpdate, podRangeAt].compactMap { $0 }.max()
        let now = Date()
        if let r = lastRange, now.timeIntervalSince(r) < 5 {
            niBackoff = 30; niKickAt = nil; return
        }
        if niKickAt == nil { niKickAt = now; return } // start the clock
        if now.timeIntervalSince(niKickAt!) >= niBackoff {
            addLog("No UWB distance for \(Int(niBackoff)) s: restarting NI handshake")
            niKickAt = now
            niBackoff = min(niBackoff * 2, 120)
            restartRanging()
        }
    }

    /// Buttons work whenever the BLE link is connected (Alan, 2026-12-16): no RSSI or
    /// staleness gate. Signal strength is still shown on the status card.
    private func updateInRange() {
        let next = state == .ready || state == .connected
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
                linkSetUp = true
                notifyHandled = false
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
        addLog("Found \(peripheral.name ?? "pod") at \(RSSI) dBm, id \(peripheral.identifier.uuidString.prefix(8))")
        central.stopScan()
        if let old = self.peripheral {
            if old.state == .connected { return }
            if old.identifier != peripheral.identifier {
                addLog("Pod has a new identity; dropping the old pending connect")
            }
            central.cancelPeripheralConnection(old) // then connect to what we just saw
        }
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.savedPodKey)
        connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        if central.isScanning { central.stopScan() }
        if linkSetUp && peripheral === self.peripheral {
            addLog("Duplicate didConnect ignored")
            return
        }
        linkSetUp = true
        notifyHandled = false
        connectedHere = true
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
        podSessionMaybeRunning = false // pod stops UWB on disconnect
        linkSetUp = false
        notifyHandled = false
        stopRequestedAt = nil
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
        let found = (peripheral.services ?? []).map { $0.uuid.uuidString }
        addLog("Services: \(found.joined(separator: ", "))")
        if !(peripheral.services ?? []).contains(where: { $0.uuid == PodUUID.anisService }) {
            addLog("No Apple NI service visible; enrol still allowed (pod checks bonding)")
        }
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
            if notifyHandled { addLog("Duplicate notify-on ignored"); return }
            notifyHandled = true
            addLog("Pod notifications on")
            // A link we didn't open ourselves (restored by iOS, or already up at OS level)
            // may have a pod UWB session running from before: stop it before 0x0A (A1).
            if !connectedHere { podSessionMaybeRunning = true }
            connectedHere = false
            restartRanging()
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
        hbRssi += 1
        markPacket()
        rssiRaw = r
        // ~2 s smoothing at 2 Hz reads
        rssiSmoothed = rssiSmoothed.map { $0 * 0.75 + Double(r) * 0.25 } ?? Double(r)
        updateInRange()
    }
}
