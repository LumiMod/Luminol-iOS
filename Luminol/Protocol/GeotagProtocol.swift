import Foundation
import CoreBluetooth
import CoreLocation
import CryptoKit
import Security
import Combine

/// Binary BLE GATT wire protocol shared with DC-S5 `plugins/geotag.c` & `s5_geo_core.h`.
/// All packets fit inside a single 20-byte BLE 4.0 ATT PDU (zero L2CAP fragmentation).
enum GeotagProtocol {
    // Primary 128-bit Service UUID (advertised in 31B ADV_IND for iOS background restoration)
    static let serviceUUID       = CBUUID(string: "7C4E0001-5A3B-4D9E-9F1A-6C8D2B4E0001")
    static let gpsFixCharUUID    = CBUUID(string: "7C4E0002-5A3B-4D9E-9F1A-6C8D2B4E0001")
    static let timeSyncCharUUID  = CBUUID(string: "7C4E0003-5A3B-4D9E-9F1A-6C8D2B4E0001")
    static let camStatusCharUUID = CBUUID(string: "7C4E0004-5A3B-4D9E-9F1A-6C8D2B4E0001")
    static let wifiCtrlCharUUID  = CBUUID(string: "7C4E0005-5A3B-4D9E-9F1A-6C8D2B4E0001")
    static let authCharUUID      = CBUUID(string: "7C4E0006-5A3B-4D9E-9F1A-6C8D2B4E0001")

    static let wifiProtoVersion: UInt8 = 1
    static let authProtoVersion: UInt8 = 1

    /// Unix timestamp for 1980-01-06 00:00:00 UTC (DC-S5 native GPS epoch base).
    static let gpsEpochUnixOffset: Int64 = 315_964_800
    /// Upper guard matching `GEO_EPOCH_MAX` (0xFFFFFFFF - 432000).
    static let gpsEpochMax: UInt32 = 0xFFF9_687F

    struct StatusFlags: OptionSet, Equatable {
        let rawValue: UInt8
        static let hasFix         = StatusFlags(rawValue: 1 << 0)
        static let clockSyncOn    = StatusFlags(rawValue: 1 << 1)
        static let lowPowerActive = StatusFlags(rawValue: 1 << 2)
        static let geotagEnabled  = StatusFlags(rawValue: 1 << 3)
    }

    enum CameraCommand: UInt8, Equatable {
        case info     = 0x00
        case needFix  = 0x01
        case needTime = 0x02
        case timeAck  = 0x03
    }

    struct CameraStatus: Equatable {
        let protoVersion: UInt8
        let flags: StatusFlags
        let command: CameraCommand
        let fixAgeSeconds: Int?
        let gpsRxCount: UInt16
        let clkSyncCount: UInt16
    }

    // MARK: - BLE Remote Wi-Fi Control (7C4E0005)

    enum WifiControlOp: UInt8, Equatable {
        case query     = 0x00
        case startAP5G = 0x01
        case startAP2G = 0x02
        case stopWifi  = 0x03
    }

    struct WifiControlCmdFlags: OptionSet, Equatable {
        let rawValue: UInt8
        static let highSpeed   = WifiControlCmdFlags(rawValue: 1 << 0)
        static let stopGallery = WifiControlCmdFlags(rawValue: 1 << 1)
    }

    enum CameraWifiState: UInt8, Equatable {
        case off      = 0
        case starting = 1
        case apReady  = 2
        case staReady = 3
        case error    = 4
        case locked   = 5

        var isReady: Bool { self == .apReady || self == .staReady }
    }

    // MARK: - BLE Hardware Key Auth (7C4E0006)

    enum AuthStatus: UInt8, Equatable {
        case challenge = 0
        case ok        = 1
        case denied    = 2
        case locked    = 3
    }

    struct CameraAuthChallenge: Equatable {
        let protoVersion: UInt8
        let status: AuthStatus
        let retrySeconds: Int
        let serverNonce: Data
    }

    /// Decode a 20-byte `BUS_CH_AUTH` (`7C4E0006`) read/notify payload.
    static func decodeAuthStatus(_ data: Data) -> CameraAuthChallenge? {
        guard data.count >= 20 else { return nil }
        let base = data.startIndex
        let proto = data[base]
        guard proto == authProtoVersion,
              let status = AuthStatus(rawValue: data[base + 1]) else { return nil }
        let retry = Int(UInt16(data[base + 2]) | (UInt16(data[base + 3]) << 8))
        let nonce = Data(data[(base + 4)..<(base + 20)])
        return CameraAuthChallenge(
            protoVersion: proto,
            status: status,
            retrySeconds: retry,
            serverNonce: nonce
        )
    }

    /// Encode a 50-byte `BUS_CH_AUTH` proof write payload.
    static func encodeBLEAuthProof(clientNonce: Data, proof: Data) -> Data? {
        guard clientNonce.count == 16, proof.count == 32 else { return nil }
        var out = Data(capacity: 50)
        out.append(authProtoVersion)
        out.append(0x01)
        out.append(clientNonce)
        out.append(proof)
        return out
    }

    struct CameraWifiFlags: OptionSet, Equatable {
        let rawValue: UInt8
        static let galiosLoaded  = CameraWifiFlags(rawValue: 1 << 0)
        static let galiosRunning = CameraWifiFlags(rawValue: 1 << 1)
        static let highSpeed     = CameraWifiFlags(rawValue: 1 << 2)
        static let apOwned       = CameraWifiFlags(rawValue: 1 << 3)
    }

    enum CameraWifiErrorCode: UInt8, Equatable {
        case none   = 0
        case noNet  = 1
        case busy   = 2
        case failed = 3
    }

    struct CameraWifiStatus: Equatable {
        let protoVersion: UInt8
        let state: CameraWifiState
        let flags: CameraWifiFlags
        let bandGHz: UInt8
        let channel: UInt8
        let errCode: CameraWifiErrorCode
        let lastSeq: UInt8
        let ipAddress: String
        let tcpPort: UInt16
        let ssid: String
        let psk: String
        let isTruncated: Bool

        var withRedactedPSK: CameraWifiStatus {
            guard !psk.isEmpty else { return self }
            return CameraWifiStatus(
                protoVersion: protoVersion,
                state: state,
                flags: flags,
                bandGHz: bandGHz,
                channel: channel,
                errCode: errCode,
                lastSeq: lastSeq,
                ipAddress: ipAddress,
                tcpPort: tcpPort,
                ssid: ssid,
                psk: "",
                isTruncated: isTruncated
            )
        }
    }

    /// Encode a 16-byte LE native DC-S5 GPS packet (`S5GpsPkt16`).
    /// Returns `nil` for invalid or Null Island (0, 0) coordinates.
    static func encodeGPSFix(
        latitude: Double,
        longitude: Double,
        altitudeMeters: Double,
        timestamp: Date
    ) -> Data? {
        guard latitude.isFinite, longitude.isFinite else { return nil }
        guard (-90.0...90.0).contains(latitude), (-180.0...180.0).contains(longitude) else { return nil }

        let lat1e7 = Int32(clamping: Int64((latitude * 1e7).rounded()))
        let lon1e7 = Int32(clamping: Int64((longitude * 1e7).rounded()))
        guard !(lat1e7 == 0 && lon1e7 == 0) else { return nil }

        let unixDouble = timestamp.timeIntervalSince1970
        guard unixDouble.isFinite else { return nil }
        let clampedUnix = min(Double(Int64.max / 2), max(0.0, floor(unixDouble)))
        let unixSec = Int64(clampedUnix)
        let delta = max(Int64(0), unixSec - gpsEpochUnixOffset)
        let epochSec = UInt32(min(Int64(gpsEpochMax), delta))

        let clampedAlt = altitudeMeters.isFinite
            ? Int16(clamping: Int64(min(30_000.0, max(-1_000.0, altitudeMeters.rounded()))))
            : Int16(0)

        var data = Data(capacity: 16)
        appendLE(epochSec, to: &data)
        appendLE(UInt32(bitPattern: lat1e7), to: &data)
        appendLE(UInt32(bitPattern: lon1e7), to: &data)
        appendLE(UInt16(bitPattern: clampedAlt), to: &data)
        data.append(0x41) // 'A' = valid
        data.append(0x00) // pad
        return data
    }

    /// Encode a 16-byte LE explicit clear packet (`status = 'V'`).
    static func encodeGPSClear() -> Data {
        var data = Data(repeating: 0, count: 16)
        data[14] = 0x56 // 'V' = clear active camera fix
        return data
    }

    /// Encode a 10-byte LE UTC + standard timezone offset + DST packet (`geo_parse_time10`).
    static func encodeTimeSync(date: Date, timeZone: TimeZone = .current) -> Data? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard
            let year = comps.year, (2000...2099).contains(year),
            let month = comps.month, (1...12).contains(month),
            let day = comps.day, (1...31).contains(day),
            let hour = comps.hour, (0...23).contains(hour),
            let minute = comps.minute, (0...59).contains(minute),
            let second = comps.second, (0...59).contains(second)
        else { return nil }

        // DC-S5 stores base (standard) timezone area + separate DST flag (+1h).
        let isDST = timeZone.isDaylightSavingTime(for: date)
        let dstSec = isDST ? Int(timeZone.daylightSavingTimeOffset(for: date)) : 0
        let stdOffsetMin = max(-720, min(840, (timeZone.secondsFromGMT(for: date) - dstSec) / 60))

        var data = Data(capacity: 10)
        appendLE(UInt16(year), to: &data)
        data.append(UInt8(month))
        data.append(UInt8(day))
        data.append(UInt8(hour))
        data.append(UInt8(minute))
        data.append(UInt8(second))
        appendLE(UInt16(bitPattern: Int16(stdOffsetMin)), to: &data)
        data.append(isDST ? 1 : 0)
        return data
    }

    /// Decode an 8-byte LE `CAM_STATUS` characteristic value.
    static func decodeCameraStatus(_ data: Data) -> CameraStatus? {
        guard data.count >= 8 else { return nil }
        let base = data.startIndex
        let proto = data[base]
        guard proto == 1 else { return nil }
        let flags = StatusFlags(rawValue: data[base + 1])
        let cmd = CameraCommand(rawValue: data[base + 2]) ?? .info
        let ageDiv2 = data[base + 3]
        let ageSec: Int? = (ageDiv2 == 0xFF) ? nil : Int(ageDiv2) * 2
        let gpsCnt = UInt16(data[base + 4]) | (UInt16(data[base + 5]) << 8)
        let clkCnt = UInt16(data[base + 6]) | (UInt16(data[base + 7]) << 8)
        return CameraStatus(
            protoVersion: proto,
            flags: flags,
            command: cmd,
            fixAgeSeconds: ageSec,
            gpsRxCount: gpsCnt,
            clkSyncCount: clkCnt
        )
    }

    /// Encode a 4-byte `WIFI_CTRL` command for characteristic `7C4E0005`.
    static func encodeWifiCommand(
        op: WifiControlOp,
        flags: WifiControlCmdFlags = [],
        seq: UInt8
    ) -> Data {
        Data([wifiProtoVersion, op.rawValue, flags.rawValue, seq])
    }

    /// Decode a `WIFI_CTRL` status/notify payload (`16 + ssid_len + psk_len` bytes).
    /// Sets `isTruncated = true` if a small BLE MTU clipped SSID/PSK so caller can issue a full Read.
    static func decodeWifiStatus(_ data: Data) -> CameraWifiStatus? {
        guard data.count >= 16 else { return nil }
        let base = data.startIndex
        let proto = data[base]
        guard proto == wifiProtoVersion else { return nil }
        let state = CameraWifiState(rawValue: data[base + 1]) ?? .error
        let flags = CameraWifiFlags(rawValue: data[base + 2])
        let band = data[base + 3]
        let channel = data[base + 4]
        let errCode = CameraWifiErrorCode(rawValue: data[base + 5]) ?? .failed
        let lastSeq = data[base + 6]
        let ssidLen = Int(data[base + 7])
        guard ssidLen <= 31 else { return nil }

        let b0 = data[base + 8], b1 = data[base + 9], b2 = data[base + 10], b3 = data[base + 11]
        let ip = (b0 | b1 | b2 | b3) == 0 ? "" : "\(b0).\(b1).\(b2).\(b3)"
        let tcpPort = UInt16(data[base + 12]) | (UInt16(data[base + 13]) << 8)
        let pskLen = Int(data[base + 14])
        guard pskLen <= 31 else { return nil }

        let expectedLen = 16 + ssidLen + pskLen
        let truncated = data.count < expectedLen

        let ssidEnd = min(data.count, 16 + ssidLen)
        let ssid: String
        if ssidLen > 0 && ssidEnd > 16 {
            ssid = String(decoding: data[(base + 16)..<(base + ssidEnd)], as: UTF8.self)
        } else {
            ssid = ""
        }

        let pskStart = 16 + ssidLen
        let pskEnd = min(data.count, expectedLen)
        let psk: String
        if pskLen > 0 && pskEnd > pskStart {
            psk = String(decoding: data[(base + pskStart)..<(base + pskEnd)], as: UTF8.self)
        } else {
            psk = ""
        }

        return CameraWifiStatus(
            protoVersion: proto,
            state: state,
            flags: flags,
            bandGHz: band,
            channel: channel,
            errCode: errCode,
            lastSeq: lastSeq,
            ipAddress: ip,
            tcpPort: tcpPort,
            ssid: ssid,
            psk: psk,
            isTruncated: truncated
        )
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

/// Shared Stage-1 Hardware Pairing Key store & CryptoKit verifier for BLE (`7C4E0006`) and TCP (`LATH`).
final class CameraAuthStore: ObservableObject {
    static let shared = CameraAuthStore()

    static let xportBLE: UInt8 = 1
    static let xportTCP: UInt8 = 2
    static let keyLength = 6
    static let kdfRounds = 10_000
    static let crockfordAlphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    private static let crockfordSet = Set(crockfordAlphabet)

    private static let keychainService = "com.lumimod.luminol.camera-auth"
    private static let lastAccount = "__last__"

    enum PromptReason: Equatable {
        case initial
        case wrongKey
        case locked(Int)
    }

    struct PromptRequest: Identifiable {
        let id = UUID()
        let cameraName: String
        let reason: PromptReason
        fileprivate let resume: (String?) -> Void

        func submit(_ key: String) { resume(key) }
        func cancel() { resume(nil) }
    }

    private init() {}

    static func normalizeKey(_ raw: String) -> String? {
        var out = ""
        out.reserveCapacity(keyLength)
        for ch in raw.uppercased() {
            if ch == " " || ch == "-" || ch == "\t" || ch == "\n" || ch == "\r" { continue }
            let mapped: Character
            switch ch {
            case "O": mapped = "0"
            case "I", "L": mapped = "1"
            default: mapped = ch
            }
            guard crockfordSet.contains(mapped) else { return nil }
            out.append(mapped)
        }
        return out.count == keyLength ? out : nil
    }

    static func deriveKAuth(key: String) -> Data? {
        guard let norm = normalizeKey(key) else { return nil }
        var initBuf: [UInt8] = [
            UInt8(ascii: "L"), UInt8(ascii: "U"), UInt8(ascii: "M"), UInt8(ascii: "I"),
            UInt8(ascii: "N"), UInt8(ascii: "O"), UInt8(ascii: "L"), UInt8(ascii: "-"),
            UInt8(ascii: "K"), UInt8(ascii: "A"), UInt8(ascii: "U"), UInt8(ascii: "T"),
            UInt8(ascii: "H"), UInt8(ascii: "1"), 0, 0
        ]
        initBuf.append(contentsOf: norm.utf8)

        var step = [UInt8](repeating: 0, count: 36)
        SHA256.hash(data: initBuf).withUnsafeBytes { raw in
            for i in 0..<32 { step[i] = raw[i] }
        }
        for iter in UInt32(1)..<UInt32(kdfRounds) {
            let le = iter.littleEndian
            step[32] = UInt8(truncatingIfNeeded: le)
            step[33] = UInt8(truncatingIfNeeded: le >> 8)
            step[34] = UInt8(truncatingIfNeeded: le >> 16)
            step[35] = UInt8(truncatingIfNeeded: le >> 24)
            SHA256.hash(data: step).withUnsafeBytes { raw in
                for i in 0..<32 { step[i] = raw[i] }
            }
        }
        return Data(step[0..<32])
    }

    static func deriveKAuthAsync(key: String) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            Self.deriveKAuth(key: key)
        }.value
    }

    static func computeProof(kAuth: Data, xportID: UInt8, serverNonce: Data, clientNonce: Data) -> Data {
        precondition(kAuth.count == 32 && serverNonce.count == 16 && clientNonce.count == 16)
        var msg = Data(capacity: 40)
        msg.append(contentsOf: [
            UInt8(ascii: "L"), UInt8(ascii: "A"), UInt8(ascii: "T"), UInt8(ascii: "H"),
            UInt8(ascii: "V"), UInt8(ascii: "1"), 0, xportID
        ])
        msg.append(serverNonce)
        msg.append(clientNonce)
        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: kAuth))
        return Data(mac)
    }

    static func randomNonce16() -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for i in bytes.indices {
                bytes[i] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        return Data(bytes)
    }

    private func accountKey(_ cameraID: String?) -> String {
        let trimmed = cameraID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? Self.lastAccount : trimmed
    }

    func loadKAuth(for cameraID: String?) -> Data? {
        let primary = accountKey(cameraID)
        if let d = keychainRead(account: primary) { return d }
        if primary != Self.lastAccount {
            return keychainRead(account: Self.lastAccount)
        }
        return nil
    }

    func saveKAuth(_ kAuth: Data, for cameraID: String?) {
        guard kAuth.count == 32 else { return }
        let primary = accountKey(cameraID)
        keychainWrite(account: primary, data: kAuth)
        if primary != Self.lastAccount {
            keychainWrite(account: Self.lastAccount, data: kAuth)
        }
    }

    func clearKAuth(for cameraID: String?) {
        let primary = accountKey(cameraID)
        keychainDelete(account: primary)
        if primary != Self.lastAccount {
            keychainDelete(account: Self.lastAccount)
        }
    }

    private func keychainRead(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, data.count == 32 else {
            return nil
        }
        return data
    }

    private func keychainWrite(account: String, data: Data) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: account
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery.merge(attrs) { _, new in new }
            _ = SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    private func keychainDelete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: account
        ]
        _ = SecItemDelete(query as CFDictionary)
    }

    enum PromptChannel: Equatable {
        case ble
        case tcp
    }

    private struct PromptWaiter {
        let channel: PromptChannel?
        let cont: CheckedContinuation<String?, Never>
    }

    @Published var pendingPrompt: PromptRequest?
    private var promptWaiters: [PromptWaiter] = []

    @MainActor
    func cancelPendingPrompt(channel: PromptChannel? = nil) {
        if let channel {
            let matching = promptWaiters.filter { $0.channel == channel }
            guard !matching.isEmpty else { return }
            promptWaiters.removeAll { $0.channel == channel }
            for w in matching { w.cont.resume(returning: nil) }
            if promptWaiters.isEmpty {
                pendingPrompt = nil
            }
            return
        }
        guard let cur = pendingPrompt else { return }
        resolvePrompt(id: cur.id, value: nil)
    }

    @MainActor
    private func resolvePrompt(id: UUID, value: String?) {
        guard pendingPrompt?.id == id else { return }
        pendingPrompt = nil
        let waiters = promptWaiters
        promptWaiters.removeAll()
        for w in waiters {
            w.cont.resume(returning: value)
        }
    }

    @MainActor
    func requestKey(cameraName: String, reason: PromptReason, channel: PromptChannel? = nil) async -> String? {
        return await withCheckedContinuation { cont in
            promptWaiters.append(PromptWaiter(channel: channel, cont: cont))
            if let existing = pendingPrompt {
                let shouldUpgrade: Bool
                switch (existing.reason, reason) {
                case (_, .locked), (.initial, .wrongKey):
                    shouldUpgrade = true
                default:
                    shouldUpgrade = false
                }
                if shouldUpgrade {
                    var reqID = UUID()
                    let req = PromptRequest(cameraName: cameraName, reason: reason) { [weak self] value in
                        Task { @MainActor [weak self] in
                            self?.resolvePrompt(id: reqID, value: value)
                        }
                    }
                    reqID = req.id
                    self.pendingPrompt = req
                }
                return
            }
            var reqID = UUID()
            let req = PromptRequest(cameraName: cameraName, reason: reason) { [weak self] value in
                Task { @MainActor [weak self] in
                    self?.resolvePrompt(id: reqID, value: value)
                }
            }
            reqID = req.id
            self.pendingPrompt = req
        }
    }
}
