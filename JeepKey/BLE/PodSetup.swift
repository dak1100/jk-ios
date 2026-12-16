import Foundation
import CoreBluetooth
import UIKit
#if canImport(AccessorySetupKit)
import AccessorySetupKit
#endif

/// Pairs the pod through AccessorySetupKit (ASK).
///
/// Why: from iOS 26, Bluetooth state restoration relaunches an app that the user swiped
/// away (or after a reboot) only if the app set up the accessory with ASK (TN3115).
///
/// Apple: ASK and plain CoreBluetooth discovery are mutually exclusive, and once the app
/// declares ASK in Info.plist, CBCentralManager only reaches accessories set up through
/// ASK. So PodLink must not create its CBCentralManager until the pod is in ASK's list,
/// and must drop it while the picker is on screen (forum thread 811101 workaround).
final class PodSetup: NSObject, ObservableObject {
    enum Phase: Equatable {
        case starting          // ASK session not activated yet
        case needsSetup        // no pod in ASK's list: show the setup screen
        case picking           // system picker on screen
        case done              // pod authorised; PodLink owns the link
        case unsupported       // iOS < 18: old CoreBluetooth pairing
        case failed(String)
    }

    @Published private(set) var phase: Phase = .starting
    /// A pod paired by an older app build (CoreBluetooth only) that can be migrated.
    @Published private(set) var legacyPodID: UUID?

    /// Called with the pod's CoreBluetooth identifier once ASK has authorised it.
    var onReady: ((UUID) -> Void)?
    /// Called before the picker shows: PodLink drops its central manager.
    var onPickerWillShow: (() -> Void)?
    /// Called when ASK reports the pod was removed (e.g. in iOS Settings).
    var onRemoved: (() -> Void)?
    var onLog: ((String) -> Void)?

    static let doneKey = "askSetupDone"
    static var isDone: Bool {
        get { UserDefaults.standard.bool(forKey: doneKey) }
        set { UserDefaults.standard.set(newValue, forKey: doneKey) }
    }

    #if canImport(AccessorySetupKit)
    private var sessionBox: AnyObject?
    private var pickedID: UUID?
    #endif

    func start(legacyPodID: UUID?) {
        self.legacyPodID = legacyPodID
        #if canImport(AccessorySetupKit)
        if #available(iOS 18.0, *) {
            let session = ASAccessorySession()
            sessionBox = session
            session.activate(on: .main) { [weak self] event in self?.handle(event) }
            return
        }
        #endif
        phase = .unsupported
    }

    /// Shows the system picker: migration of the existing pod if there is one, else discovery.
    func showPicker() {
        #if canImport(AccessorySetupKit)
        guard #available(iOS 18.0, *), let session = sessionBox as? ASAccessorySession else { return }
        let descriptor = ASDiscoveryDescriptor()
        descriptor.bluetoothServiceUUID = PodUUID.qnisService
        let image = Self.productImage()
        let item: ASPickerDisplayItem
        if let old = legacyPodID {
            let m = ASMigrationDisplayItem(name: "Jeep key pod", productImage: image, descriptor: descriptor)
            m.peripheralIdentifier = old
            item = m
            onLog?("ASK: migrating existing pod \(old.uuidString.prefix(8))")
        } else {
            item = ASPickerDisplayItem(name: "Jeep key pod", productImage: image, descriptor: descriptor)
            onLog?("ASK: showing picker")
        }
        onPickerWillShow?()
        phase = .picking
        pickedID = nil
        session.showPicker(for: [item]) { [weak self] error in
            guard let self, let error else { return }
            self.onLog?("ASK picker error: \(error.localizedDescription)")
            self.phase = .failed(error.localizedDescription)
        }
        #endif
    }

    /// Set up from scratch (ignore any old pairing) on the next picker.
    func dropLegacy() { legacyPodID = nil }

    /// Removes the pod from ASK (this also removes the iOS Bluetooth pairing).
    func removePod() {
        Self.isDone = false
        #if canImport(AccessorySetupKit)
        if #available(iOS 18.0, *), let session = sessionBox as? ASAccessorySession {
            for a in session.accessories where a.bluetoothIdentifier != nil {
                session.removeAccessory(a) { [weak self] error in
                    self?.onLog?("ASK remove: \(error?.localizedDescription ?? "ok")")
                }
            }
            legacyPodID = nil
            phase = .needsSetup
        }
        #endif
    }

    #if canImport(AccessorySetupKit)
    @available(iOS 18.0, *)
    private func ourPod(_ session: ASAccessorySession) -> UUID? {
        session.accessories.compactMap { $0.bluetoothIdentifier }.first
    }

    @available(iOS 18.0, *)
    private func handle(_ event: ASAccessoryEvent) {
        guard let session = sessionBox as? ASAccessorySession else { return }
        switch event.eventType {
        case .activated:
            if let id = ourPod(session) {
                onLog?("ASK: pod \(id.uuidString.prefix(8)) authorised")
                finish(id)
            } else {
                onLog?("ASK: no pod set up yet")
                Self.isDone = false
                phase = .needsSetup
            }
        case .accessoryAdded, .migrationComplete:
            // Don't connect yet: wait for the picker to close (central must not exist while it's up).
            if let id = event.accessory?.bluetoothIdentifier ?? ourPod(session) {
                pickedID = id
                onLog?("ASK: pod added \(id.uuidString.prefix(8))")
                // v0.5.1: after a migration no pickerDidDismiss came, so the app never
                // connected until relaunched. Finish anyway after 3 s.
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self, self.phase == .picking, let id = self.pickedID else { return }
                    self.onLog?("ASK: no picker-dismiss event; continuing")
                    self.finish(id)
                }
            }
        case .pickerDidDismiss:
            if let id = pickedID ?? ourPod(session) {
                finish(id)
            } else if phase == .picking {
                onLog?("ASK: picker closed without a pod")
                phase = .needsSetup
            }
        case .accessoryRemoved:
            if ourPod(session) == nil {
                onLog?("ASK: pod removed")
                Self.isDone = false
                phase = .needsSetup
                onRemoved?()
            }
        case .invalidated:
            onLog?("ASK session invalidated")
        default:
            break
        }
    }

    private func finish(_ id: UUID) {
        pickedID = nil
        legacyPodID = nil
        Self.isDone = true
        phase = .done
        onReady?(id)
    }
    #endif

    private static func productImage() -> UIImage {
        let cfg = UIImage.SymbolConfiguration(pointSize: 160, weight: .regular)
        let symbol = UIImage(systemName: "car.side.fill", withConfiguration: cfg)
            ?? UIImage(systemName: "car.fill", withConfiguration: cfg)
        let size = CGSize(width: 256, height: 256)
        return UIGraphicsImageRenderer(size: size).image { _ in
            guard let s = symbol?.withTintColor(.systemGreen, renderingMode: .alwaysOriginal) else { return }
            let r = CGRect(x: (size.width - s.size.width) / 2, y: (size.height - s.size.height) / 2,
                           width: s.size.width, height: s.size.height)
            s.draw(in: r)
        }
    }
}
