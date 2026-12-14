import Foundation
import CoreBluetooth

/// BLE identifiers and message IDs used by the pod (Qorvo QANI-based firmware).
/// Values checked against the pod firmware (ble_qnis.c, ble_anis.c, ble_niq.c, niq.h).
/// Max 97 bytes per write/notify (pod MTU 100). Only one phone can own NI at a time.
enum PodUUID {
    /// Qorvo Nearby Interaction service (QNIS): carries the OOB messages below.
    static let qnisService = CBUUID(string: "2E938FD0-6A61-11ED-A1EB-0242AC120002")
    /// Phone -> pod (write).
    static let qnisRx = CBUUID(string: "2E93998A-6A61-11ED-A1EB-0242AC120002")
    /// Pod -> phone (notify).
    static let qnisTx = CBUUID(string: "2E939AF2-6A61-11ED-A1EB-0242AC120002")

    /// Apple Nearby Interaction service (ANIS), from Apple's NI Accessory Protocol spec R4.
    static let anisService = CBUUID(string: "48FE3E40-0817-4BB2-8633-3073689C2DBA")
    /// Accessory Configuration Data (read needs encryption -> first read triggers iOS pairing).
    static let anisConfigData = CBUUID(string: "95E8D9D5-D8EF-4721-9A4E-807375F53328")
}

/// First byte of every QNIS message.
enum PodMessageID: UInt8 {
    // Pod -> phone
    case accessoryConfigurationData = 0x01
    case accessoryUwbDidStart = 0x02
    case accessoryUwbDidStop = 0x03
    /// [0x2F][N][dist_cm u8][ASCII text]; sent when crossing 40 cm / 120 cm.
    case iOSNotify = 0x2F
    /// [0x30][dist_cm u16 LE][rssi i8][seq u8]: the pod's own UWB distance.
    /// Needs pod firmware support; ignored if the pod never sends it.
    case podRange = 0x30
    // Phone -> pod
    case initialize = 0x0A
    case configureAndStart = 0x0B
    case stop = 0x0C
}
