import SwiftUI

/// Connection monitor: link state, signal, UWB distance and the three
/// command buttons (greyed whenever the pod is out of range).
struct MonitorView: View {
    @EnvironmentObject var pod: PodLink
    @ObservedObject private var ranging = PodLink.shared.ranging
    @State private var now = Date()
    @State private var note: String?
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
                    row("Session", ranging.status)
                    Toggle("Background mode", isOn: $ranging.backgroundMode)
                    Button("Restart ranging") { pod.restartRanging() }
                }
                Section {
                    HStack(spacing: 12) {
                        command("Lock", "lock.fill")
                        command("Unlock", "lock.open.fill")
                        command("Start", "power")
                    }
                    .buttonStyle(.borderedProminent)
                    if !pod.inRange {
                        Text(pod.state == .ready || pod.state == .connected ? "Out of range" : "Not connected")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    if let note { Text(note).font(.footnote).foregroundColor(.orange) }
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

    private func command(_ title: String, _ icon: String) -> some View {
        Button {
            // Signed commands come in the next step (challenge-response with the pod).
            note = "\(title): not wired yet in this test build"
        } label: {
            Label(title, systemImage: icon).frame(maxWidth: .infinity)
        }
        .disabled(!pod.inRange)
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
