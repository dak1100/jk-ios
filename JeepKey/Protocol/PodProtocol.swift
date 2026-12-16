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
    /// [0x41][cmd][reason][nonce 6][pod_nonce 8][vehicle_id 8] (25 B)
    case cmdChallenge = 0x41
    /// [0x43][cmd][result][detail]
    case cmdResult = 0x43
    /// [0x44][ign][F20][locked][permit][remote] (6 B), on connect and on change
    case vehicleStatus = 0x44
    /// [0x4A][slot][result]
    case enrollResult = 0x4A
    // Phone -> pod
    case initialize = 0x0A
    case configureAndStart = 0x0B
    case stop = 0x0C
    /// [0x40][slot][cmd][reason][phone_seq u32 LE][param] (9 B; param = run minutes for REMOTE_START)
    case cmdRequest = 0x40
    /// [0x42][slot][phone_seq u32 LE][r||s 64 B] (70 B)
    case cmdAuth = 0x42
    /// [0x48][public key 65 B uncompressed] (66 B)
    case enrollBegin = 0x48
}

/// Command codes (bridge spec 0x080 REQUEST).
enum PodCommand: UInt8, CaseIterable {
    case unlock = 1, lock = 2, startPermit = 3, remoteStart = 4, stop = 5, status = 6

    var title: String {
        switch self {
        case .unlock: return "Unlock"
        case .lock: return "Lock"
        case .startPermit: return "Start permit"
        case .remoteStart: return "Start"
        case .stop: return "Stop"
        case .status: return "Status"
        }
    }
}

/// Why a command was sent.
enum PodReason: UInt8 {
    case walkUp = 1, appButton = 2, walkAway = 3
}

enum PodCodes {
    /// 0x43 result byte (0x083 RESULT codes plus the pod's own).
    static func result(_ r: UInt8) -> String {
        switch r {
        case 0: return "done"
        case 1: return "bad signature"
        case 2: return "timeout"
        case 3: return "refused (interlock)"
        case 4: return "locked out"
        case 5: return "busy"
        case 6: return "not in range"
        case 10: return "not bonded"
        case 11: return "unknown phone (not enrolled)"
        case 12: return "replayed sequence"
        default: return "code \(r)"
        }
    }

    /// 0x43 detail byte.
    static func detail(_ d: UInt8) -> String? {
        switch d {
        case 0: return nil
        case 4: return "not yet"
        case 12: return "door open"
        case 13: return "door unknown"
        case 14: return "not a remote start / taken over"
        case 0x81: return "emulator never challenged"
        case 0x82: return "no result from emulator"
        case 0x83: return "phone didn't sign within 1 s"
        case 0xFE: return "pod has no phone key (enrol first)"
        default: return "detail \(d)"
        }
    }
}

/// Bytes the phone signs for a command:
/// "JKCMD1" | vehicle_id(8) | slot | cmd | reason | nonce(6) | pod_nonce(8) | phone_seq(4 LE) | param
struct CommandChallenge {
    let cmd: UInt8
    let reason: UInt8
    let nonce: Data      // 6 B, from the emulator's 0x081
    let podNonce: Data   // 8 B
    let vehicleID: Data  // 8 B

    init?(_ msg: Data) {
        let b = [UInt8](msg)
        guard b.count >= 25, b[0] == PodMessageID.cmdChallenge.rawValue else { return nil }
        cmd = b[1]
        reason = b[2]
        nonce = Data(b[3..<9])
        podNonce = Data(b[9..<17])
        vehicleID = Data(b[17..<25])
    }

    func signedBytes(slot: UInt8, seq: UInt32, param: UInt8) -> Data {
        var d = Data("JKCMD1".utf8)
        d.append(vehicleID)
        d.append(contentsOf: [slot, cmd, reason])
        d.append(nonce)
        d.append(podNonce)
        d.append(contentsOf: seq.littleEndianBytes)
        d.append(param) // v0.4: run time (min) for REMOTE_START, else 0
        return d
    }
}

extension UInt32 {
    var littleEndianBytes: [UInt8] {
        [UInt8(self & 0xFF), UInt8((self >> 8) & 0xFF), UInt8((self >> 16) & 0xFF), UInt8(self >> 24)]
    }
}

extension Data {
    var hex: String { map { String(format: "%02X", $0) }.joined(separator: " ") }
}


/// 0x44 VEHICLE_STATUS: [ign][F20][locked][permit][remote].
struct VehicleStatus: Equatable {
    let ign: UInt8      // 0x0A0 codes: 00 off, 01 key, 61 ACC, 81 run, A1 crank
    let f20: Bool
    let locked: Bool
    let permit: Bool
    let remote: UInt8   // 0 none, 1 remote start running, 2 taken over this drive

    init?(_ msg: Data) {
        let b = [UInt8](msg)
        guard b.count >= 6, b[0] == PodMessageID.vehicleStatus.rawValue else { return nil }
        ign = b[1]; f20 = b[2] != 0; locked = b[3] != 0; permit = b[4] != 0; remote = b[5]
    }

    var ignitionText: String {
        switch ign {
        case 0x00: return "Off"
        case 0x01: return "Key"
        case 0x61: return "ACC"
        case 0x81: return "Run"
        case 0xA1: return "Cranking"
        default: return String(format: "0x%02X", ign)
        }
    }

    /// Engine running on a remote start (the real confirmation, not just the 0x43 "done").
    var remoteRunning: Bool { ign == 0x81 && f20 && remote == 1 }

    var remoteText: String {
        switch remote {
        case 0: return "No"
        case 1: return "Remote start running"
        case 2: return "Taken over"
        default: return "code \(remote)"
        }
    }
}
