import SwiftUI

/// Main screen: Bluetooth link status, four large command buttons, and
/// a one-line confirmation for the last command (details in the log).
struct MainView: View {
    @EnvironmentObject var pod: PodLink
    @ObservedObject private var ranging = PodLink.shared.ranging
    @ObservedObject private var setup = PodLink.shared.setup
    @State private var now = Date()
    private let clock = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 16) {
                    if showSetup { setupCard }
                    statusCard
                    if let v = pod.vehicle { vehicleCard(v) }
                    commandBanner
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)],
                              spacing: 12) {
                        bigButton(.lock, "lock.fill", .blue)
                        bigButton(.unlock, "lock.open.fill", .blue)
                        bigButton(.remoteStart, "power", .green)
                        bigButton(.stop, "stop.fill", .red)
                    }
                    Stepper(value: $pod.remoteRunMinutes, in: 5...30, step: 5) {
                        Text("Remote start run time: \(pod.remoteRunMinutes) min").lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .padding(.horizontal, 4)
                    if pod.enrolledSlot == nil {
                        Text("This phone isn't enrolled yet. Open Details and tap \"Enrol this phone\".")
                            .font(.footnote).foregroundColor(.orange).multilineTextAlignment(.center)
                    }
                }
                .padding()
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("Jeep Remote").font(.title3.weight(.bold))
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    NavigationLink("Details") { MonitorView() }
                }
            }
        }
        .navigationViewStyle(.stack)
        .onReceive(clock) { now = $0 }
    }

    // MARK: Pod setup (AccessorySetupKit)

    private var showSetup: Bool {
        switch setup.phase {
        case .needsSetup, .picking, .failed: return true
        default: return false
        }
    }

    private var setupCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Set up your key pod").font(.headline)
            if setup.legacyPodID != nil {
                Text("This phone is already paired with a pod. Move that pairing to Apple's accessory setup so iOS can reopen the app in the background, even after you swipe it away or restart the phone.")
                    .font(.footnote).foregroundColor(.secondary)
            } else {
                Text("Make sure the pod is powered and near the phone, then pick it in the list iOS shows.")
                    .font(.footnote).foregroundColor(.secondary)
            }
            if case .failed(let why) = setup.phase {
                Text(why).font(.footnote).foregroundColor(.red)
            }
            Button {
                setup.showPicker()
            } label: {
                Text(setup.legacyPodID != nil ? "Move existing pod" : "Set up pod")
                    .font(.headline).frame(maxWidth: .infinity, minHeight: 50)
            }
            .buttonStyle(.borderedProminent)
            .disabled(setup.phase == .picking)
            if setup.legacyPodID != nil {
                Button("Pair a pod from scratch instead") { setup.dropLegacy() }
                    .font(.footnote)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.orange.opacity(0.15)))
    }

    // MARK: Status

    private var linkUp: Bool { pod.state == .ready || pod.state == .connected }
    private var stale: Bool {
        guard let t = pod.lastPacket else { return true }
        return now.timeIntervalSince(t) >= PodLink.staleAfter
    }

    private var statusText: String {
        if linkUp && stale { return "Signal lost" }
        if linkUp && pod.inRange { return "Connected" }
        if linkUp { return "Connected, weak signal" }
        return pod.state.rawValue
    }

    private var statusColor: Color {
        if linkUp && !stale && pod.inRange { return .green }
        if linkUp && !stale { return .orange }
        if pod.state == .scanning || pod.state == .connecting { return .yellow }
        return .red
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Circle().fill(statusColor).frame(width: 16, height: 16)
                Text(statusText).font(.title3.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                Spacer()
                Image(systemName: "dot.radiowaves.left.and.right").foregroundColor(statusColor)
            }
            HStack {
                label("Signal", pod.rssiSmoothed.map { "\(Int($0.rounded())) dBm" } ?? "—")
                Spacer()
                label("Distance", distanceText)
                Spacer()
                label("Last heard", pod.lastPacket.map { String(format: "%.0f s", now.timeIntervalSince($0)) } ?? "—")
            }
        }
        .padding()
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(.secondarySystemBackground)))
    }

    private var distanceText: String {
        if let cm = pod.podDistanceCm, let t = pod.podRangeAt, now.timeIntervalSince(t) < PodLink.staleAfter {
            return String(format: "%.1f m", Double(cm) / 100)
        }
        if let d = ranging.distance, let t = ranging.lastUpdate, now.timeIntervalSince(t) < PodLink.staleAfter {
            return String(format: "%.1f m", d)
        }
        return "—"
    }

    private func label(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(k).font(.caption).foregroundColor(.secondary)
            Text(v).font(.body.monospacedDigit()).lineLimit(1)
        }
    }

    // MARK: Buttons

    private func bigButton(_ cmd: PodCommand, _ icon: String, _ tint: Color) -> some View {
        Button {
            pod.sendCommand(cmd)
        } label: {
            VStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 34, weight: .semibold))
                Text(cmd.title)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .frame(maxWidth: .infinity, minHeight: 110)
        }
        .buttonStyle(.borderedProminent)
        .tint(tint)
        .disabled(!pod.inRange || pod.pendingCommand != nil)
    }

    // MARK: Command confirmation
    // One status line per command; the step-by-step text stays in the Details log.

    private enum BannerState { case working, done, warning, failed }

    private func banner(for cmd: PodCommand) -> (BannerState, String) {
        let ok = pod.lastResultOK
        if ok == nil {
            switch cmd {
            case .lock: return (.working, "Locking…")
            case .unlock: return (.working, "Unlocking…")
            case .remoteStart: return (.working, "Starting…")
            case .stop: return (.working, "Stopping…")
            default: return (.working, "\(cmd.title)…")
            }
        }
        if ok == false {
            if pod.commandStep < 4 { return (.failed, "\(cmd.title) failed: no answer") }
            return (.failed, "\(cmd.title) not done")
        }
        switch cmd {
        case .lock: return (.done, "Doors locked")
        case .unlock: return (.done, "Doors unlocked")
        case .stop: return (.done, "Engine stopped")
        case .remoteStart:
            if pod.vehicle?.remoteRunning ?? false { return (.done, "Engine running") }
            if pod.awaitingEngine { return (.working, "Starting engine…") }
            return (.warning, "Engine not confirmed")
        default: return (.done, "\(cmd.title) done")
        }
    }

    @ViewBuilder private var commandBanner: some View {
        if let cmd = pod.lastCommand {
            let b = banner(for: cmd)
            let st = b.0, text = b.1
            let color: Color = st == .done ? .green : (st == .failed ? .red : (st == .warning ? .orange : .accentColor))
            VStack(spacing: 8) {
                HStack(spacing: 12) {
                    Group {
                        switch st {
                        case .working: ProgressView()
                        case .done: Image(systemName: "checkmark.circle.fill")
                        case .warning: Image(systemName: "exclamationmark.triangle.fill")
                        case .failed: Image(systemName: "xmark.octagon.fill")
                        }
                    }
                    .font(.title2).foregroundColor(color).frame(width: 30)
                    Text(text).font(.headline).lineLimit(1).minimumScaleFactor(0.7)
                    Spacer()
                }
                if st == .failed || st == .warning, let why = pod.commandStatus {
                    Text(why).font(.caption).foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).lineLimit(2)
                }
                if st == .working && pod.lastResultOK == nil {
                    ProgressView(value: Double(min(pod.commandStep, 4)), total: 4).tint(color)
                }
            }
            .padding()
            .background(RoundedRectangle(cornerRadius: 14).fill(color.opacity(0.12)))
            .animation(.easeInOut(duration: 0.2), value: text)
        }
    }

    private func vehicleCard(_ v: VehicleStatus) -> some View {
        HStack {
            label("Ignition", v.ignitionText)
            Spacer()
            label("Doors", v.locked ? "Locked" : "Unlocked")
            Spacer()
            label("Remote", v.remote == 1 ? "Running" : (v.remote == 2 ? "Taken over" : "Off"))
        }
        .padding()
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(.secondarySystemBackground)))
    }
}
