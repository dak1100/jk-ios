import SwiftUI

/// Connection monitor: link state, signal, UWB distance and the three
/// command buttons (greyed whenever the pod is out of range).
struct MonitorView: View {
    @EnvironmentObject var pod: PodLink
    @ObservedObject private var ranging = PodLink.shared.ranging
    @State private var now = Date()
    private let clock = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationView {
            List {
                Section("Link") {
                    row("State", linkText, color: linkColor)
                    row("Pod", pod.podName ?? "—")
                    row("Last packet", ageText)
                    row("Signal", rssiText)
                }
                Section("UWB") {
                    row("Distance (phone)", ranging.distance.map { String(format: "%.2f m", $0) } ?? "—")
                    row("Distance (pod)", podDistanceText)
                    row("Pod range msgs", "\(pod.podRangeCount)")
                    row("Session", ranging.status)
                    Toggle("Background mode", isOn: $ranging.backgroundMode)
                    Button("Restart ranging") { pod.restartRanging() }
                }
                Section("Phone key") {
                    row("Key", CommandKey.fingerprint())
                    row("Enrolled", pod.enrolledSlot.map { "slot \($0)" } ?? "no")
                    Button("Enrol this phone") { pod.enroll() }
                        .disabled(!(pod.state == .ready || pod.state == .connected))
                    if pod.enrolledSlot != nil {
                        Button("Forget enrolment on phone", role: .destructive) { pod.forgetEnrolment() }
                    }
                }
                Section {
                    HStack(spacing: 8) {
                        command(.lock, "lock.fill")
                        command(.unlock, "lock.open.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    HStack(spacing: 8) {
                        command(.remoteStart, "power")
                        command(.stop, "stop.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    if let s = pod.commandStatus {
                        Text(s).font(.footnote)
                    }
                    if let v = pod.vehicleStatus {
                        row("Vehicle status", v.hex)
                    }
                    if !pod.inRange {
                        Text(pod.state == .ready || pod.state == .connected ? "Out of range" : "Not connected")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                } header: { Text("Commands") }
                Section("Log") {
                    ForEach(pod.log.prefix(60), id: \.self) { line in
                        Text(line).font(.system(.caption2, design: .monospaced))
                    }
                    Button("Forget pod", role: .destructive) { pod.forgetPod() }
                }
            }
            .navigationTitle("Jeep Key")
        }
        .onReceive(clock) { now = $0 }
    }

    // MARK: Pieces
    private func row(_ k: String, _ v: String, color: Color = .primary) -> some View {
        HStack { Text(k); Spacer(); Text(v).foregroundColor(color).monospacedDigit() }
    }

    private func command(_ cmd: PodCommand, _ icon: String) -> some View {
        Button {
            pod.sendCommand(cmd)
        } label: {
            Label(cmd.title, systemImage: icon).frame(maxWidth: .infinity)
        }
        .disabled(!pod.inRange || pod.pendingCommand != nil)
    }

    private var stale: Bool {
        guard let t = pod.lastPacket else { return true }
        return now.timeIntervalSince(t) >= PodLink.staleAfter
    }

    private var linkText: String {
        if (pod.state == .ready || pod.state == .connected) && stale { return "Lost" }
        return pod.state.rawValue
    }

    private var linkColor: Color {
        switch linkText {
        case PodLink.LinkState.ready.rawValue: return .green
        case PodLink.LinkState.connected.rawValue: return .blue
        case "Lost", PodLink.LinkState.lost.rawValue, PodLink.LinkState.bluetoothOff.rawValue: return .red
        default: return .secondary
        }
    }

    private var ageText: String {
        guard let t = pod.lastPacket else { return "—" }
        return String(format: "%.1f s ago", now.timeIntervalSince(t))
    }

    private var podDistanceText: String {
        guard let cm = pod.podDistanceCm, let t = pod.podRangeAt,
              now.timeIntervalSince(t) < PodLink.staleAfter else { return "—" }
        let r = pod.podRssi.map { ", \($0) dBm" } ?? ""
        return String(format: "%.2f m", Double(cm) / 100) + r
    }

    private var rssiText: String {
        guard let raw = pod.rssiRaw, let s = pod.rssiSmoothed else { return "—" }
        return "\(raw) dBm (avg \(Int(s.rounded())))"
    }
}
