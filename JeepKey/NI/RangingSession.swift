import Foundation
import NearbyInteraction
import os

/// Wraps one NISession with the pod.
final class RangingSession: NSObject, ObservableObject, NISessionDelegate {
    @Published private(set) var distance: Float?
    @Published private(set) var status = "Not started"
    @Published private(set) var lastUpdate: Date?
    /// Use the background-capable configuration (needs the pod bonded).
    @Published var backgroundMode = true

    var onShareableConfig: ((Data) -> Void)?
    var onLog: ((String) -> Void)?
    var onPacket: (() -> Void)?
    /// Called when the session needs the 0x0A handshake again.
    var onNeedsRestart: (() -> Void)?

    private var session: NISession?
    private let logger = Logger(subsystem: "JeepKey", category: "ni")

    static var supported: Bool {
        NISession.deviceCapabilities.supportsPreciseDistanceMeasurement
    }

    func start(accessoryData: Data, peerID: UUID) {
        guard Self.supported else {
            setStatus("This iPhone has no UWB")
            return
        }
        let s = session ?? NISession()
        s.delegate = self
        session = s
        do {
            let config: NINearbyAccessoryConfiguration
            if backgroundMode {
                config = try NINearbyAccessoryConfiguration(
                    accessoryData: Data(accessoryData), bluetoothPeerIdentifier: peerID)
            } else {
                config = try NINearbyAccessoryConfiguration(data: Data(accessoryData))
            }
            s.run(config)
            setStatus(backgroundMode ? "Starting (background mode)" : "Starting (foreground only)")
        } catch {
            setStatus("Config rejected: \(error.localizedDescription)")
        }
    }

    func podSaysStarted() { setStatus("Ranging") }
    func podSaysStopped() { setStatus("Pod stopped UWB"); distance = nil }

    func stop() {
        session?.delegate = nil // our own invalidate must not trigger onNeedsRestart
        session?.invalidate()
        session = nil
        distance = nil
        setStatus("Stopped")
    }

    func reset() { stop() }

    private func setStatus(_ s: String) {
        status = s
        onLog?("NI: \(s)")
    }

    // MARK: NISessionDelegate
    func session(_ session: NISession, didGenerateShareableConfigurationData data: Data,
                 for object: NINearbyObject) {
        onLog?("NI: shareable config \(data.count) B")
        onShareableConfig?(data)
    }

    func session(_ session: NISession, didUpdate nearbyObjects: [NINearbyObject]) {
        guard let d = nearbyObjects.first?.distance, d > 0 else { return } // 0 m = invalid
        distance = d
        lastUpdate = Date()
        onPacket?()
    }

    func session(_ session: NISession, didRemove nearbyObjects: [NINearbyObject],
                 reason: NINearbyObject.RemovalReason) {
        distance = nil
        setStatus(reason == .timeout ? "Pod timed out" : "Pod ended session")
    }

    func sessionWasSuspended(_ session: NISession) { setStatus("Suspended by iOS") }

    func sessionSuspensionEnded(_ session: NISession) {
        setStatus("Resumed; restart needed")
        onNeedsRestart?()
    }

    func session(_ session: NISession, didInvalidateWith error: Error) {
        self.session = nil
        distance = nil
        setStatus("Invalidated: \(error.localizedDescription)")
        onNeedsRestart?()
    }
}
