import Foundation
import CoreBluetooth
import CoreLocation
import Combine
import NetworkExtension
import UIKit

enum CameraWifiProbeState: Equatable {
    case disconnected
    case probing
    case confirmed(transport: String)
    case noResponse

    var isConfirmed: Bool {
        if case .confirmed = self { return true }
        return false
    }

    var debugLabel: String {
        switch self {
        case .disconnected:          return "disc"
        case .probing:               return "probing"
        case .confirmed(let xport):  return "ok(\(xport))"
        case .noResponse:            return "no_rsp"
        }
    }
}

enum CameraWifiJoinPhase: Equatable {
    case idle
    case requestingCamera(bandGHz: Int)
    case joiningHotspot(ssid: String)
    case connectingGallery(host: String)
    case connected(ssid: String)
    case stopping
    case failed(String)

    var isBusy: Bool {
        switch self {
        case .requestingCamera, .joiningHotspot, .connectingGallery, .stopping:
            return true
        case .idle, .connected, .failed:
            return false
        }
    }

    func label(in lang: AppLanguage) -> String {
        switch self {
        case .idle:
            return ""
        case .requestingCamera(let band):
            return lang.t("Starting camera \(band) GHz Wi-Fi...", "正在通过蓝牙开启相机 \(band) GHz Wi-Fi...")
        case .joiningHotspot(let ssid):
            return lang.t("Joining \(ssid)...", "正在自动加入 \(ssid)...")
        case .connectingGallery(let host):
            return lang.t("Connecting album (\(host))...", "正在连接无线相册 (\(host))...")
        case .connected(let ssid):
            return ssid.isEmpty
                ? lang.t("Camera Wi-Fi connected", "已连接相机 Wi-Fi")
                : lang.t("Connected to \(ssid)", "已连接 \(ssid)")
        case .stopping:
            return lang.t("Turning off camera Wi-Fi...", "正在关闭相机 Wi-Fi...")
        case .failed(let msg):
            return msg
        }
    }
}

/// Central BLE + GPS orchestrator for Luminol DC-S5 `geotag.s5p`.
///
/// Key iOS background reliability guarantees:
/// 1. `CBCentralManagerOptionRestoreIdentifierKey` enables CoreBluetooth State Preservation
///    and Restoration so `bluetoothd` wakes or relaunches this app when the camera boots.
/// 2. Pending `central.connect(peripheral, options: nil)` without active scanning lets iOS
///    hardware wait indefinitely at near-zero power for the DC-S5's fixed Public BD_ADDR.
///    If CoreBluetooth's peripheral cache is ever cleared (e.g. after iPhone reboot), falls
///    back to a filtered Service UUID scan to recover automatically.
/// 3. GPS is strictly gated on an active BLE connection: 0% GPS battery drain while camera is OFF.
/// 4. Guaranteed <= 3 min heartbeat (Eco 120 s / Balanced 90 s / Track 60 s) + camera `NEED_FIX`
///    notifications keep the BLE link alive and the camera's status arrow green even while stationary.
final class BLEGeotagManager: NSObject, ObservableObject {
    static let shared = BLEGeotagManager()

    private static let restoreIdentifier = "com.lumimod.luminol.geotag.central"
    private static let kSavedCameraID    = "luminol.geo.cameraUUID"
    private static let kSavedCameraName  = "luminol.geo.cameraName"
    private static let kPowerMode        = "luminol.geo.powerMode"
    private static let kAutoClockSync    = "luminol.geo.autoClockSync"
    private static let kAutoReconnect    = "luminol.geo.autoReconnect"
    private static let kDebugMode        = "luminol.geo.debugMode"
    private static let kAppLanguage      = "luminol.geo.language"
    private static let kPrefer5GHzHotspot = "luminol.wifi.prefer5GHzHotspot"

    // MARK: - Published UI State

    @Published private(set) var phase: ConnectionPhase = .unpaired
    @Published private(set) var bluetoothState: CBManagerState = .unknown
    @Published private(set) var locationAuth: CLAuthorizationStatus = .notDetermined
    @Published private(set) var needsLocationSettings: Bool = false
    @Published private(set) var isReducedAccuracy: Bool = false
    @Published private(set) var discoveredCameras: [DiscoveredCamera] = []

    @Published private(set) var savedCameraID: UUID?
    @Published private(set) var savedCameraName: String?

    @Published var powerMode: SyncPowerMode {
        didSet {
            UserDefaults.standard.set(powerMode.rawValue, forKey: Self.kPowerMode)
            locationService.applyMode(powerMode)
            let m = powerMode
            bleQueue.async { [weak self] in self?.blePowerMode = m }
            appendLog("Power mode -> \(powerMode.title) (\(powerMode.subtitle))")
        }
    }

    @Published var autoClockSync: Bool {
        didSet {
            UserDefaults.standard.set(autoClockSync, forKey: Self.kAutoClockSync)
            let v = autoClockSync
            bleQueue.async { [weak self] in self?.bleAutoClockSync = v }
            appendLog("Auto clock sync -> \(v ? "ON" : "OFF")")
        }
    }

    @Published var autoReconnect: Bool {
        didSet {
            UserDefaults.standard.set(autoReconnect, forKey: Self.kAutoReconnect)
            let v = autoReconnect
            bleQueue.async { [weak self] in
                guard let self else { return }
                self.bleAutoReconnect = v
                if v {
                    self.armPendingReconnect()
                } else {
                    self.stopFallbackScanIfNeeded()
                    let hasSaved = (self.bleSavedCameraID != nil)
                    if let p = self.activePeripheral, p.state != .connected {
                        self.centralManager.cancelPeripheralConnection(p)
                        self.publishPeripheralState(p)
                        DispatchQueue.main.async { self.phase = hasSaved ? .disconnected : .unpaired }
                    } else if self.activePeripheral == nil {
                        DispatchQueue.main.async {
                            if !self.phase.isConnected && self.phase != .scanning {
                                self.phase = hasSaved ? .disconnected : .unpaired
                            }
                        }
                    }
                }
            }
            appendLog("Auto reconnect -> \(v ? "ON" : "OFF")")
        }
    }

    @Published var debugMode: Bool {
        didSet {
            UserDefaults.standard.set(debugMode, forKey: Self.kDebugMode)
        }
    }

    @Published var appLanguage: AppLanguage {
        didSet {
            UserDefaults.standard.set(appLanguage.rawValue, forKey: Self.kAppLanguage)
        }
    }

    @Published var prefer5GHzHotspot: Bool {
        didSet {
            UserDefaults.standard.set(prefer5GHzHotspot, forKey: Self.kPrefer5GHzHotspot)
        }
    }

    var preferredHotspotBand: Int {
        prefer5GHzHotspot ? 5 : 2
    }

    // Live Sync & Telemetry State
    @Published private(set) var cameraStatus: GeotagProtocol.CameraStatus?
    @Published private(set) var cameraSupportsWifiControl: Bool = false
    @Published private(set) var wifiProbeState: CameraWifiProbeState = .disconnected
    @Published private(set) var cameraWifiStatus: GeotagProtocol.CameraWifiStatus?
    @Published private(set) var wifiJoinPhase: CameraWifiJoinPhase = .idle
    @Published private(set) var lastJoinedHotspotSSID: String?
    @Published private(set) var lastLocation: CLLocation?
    @Published private(set) var lastFixSentAt: Date?
    @Published private(set) var lastFixReason: String = "-"
    @Published private(set) var lastClockSentAt: Date?
    @Published private(set) var lastStatusRxAt: Date?
    @Published private(set) var lastStatusCmd: String = "-"
    @Published private(set) var totalFixesSent: Int = 0
    @Published private(set) var totalClocksSent: Int = 0
    @Published private(set) var logs: [SyncLogEntry] = []

    // Rich Diagnostics State (for field testing)
    @Published private(set) var connectedAt: Date?
    @Published private(set) var disconnectedAt: Date?
    @Published private(set) var lastDisconnectReason: String = "-"
    @Published private(set) var peripheralStateLabel: String = "None"
    @Published private(set) var lastRSSI: Int?
    @Published private(set) var isFallbackScanActive: Bool = false
    @Published private(set) var isNotifySubscribed: Bool = false
    @Published private(set) var maxWriteNoRespLen: Int = 0
    @Published private(set) var gattCharsReady: String = "---"
    @Published private(set) var reconnectCount: Int = 0
    @Published private(set) var restoreCount: Int = 0
    @Published private(set) var gpsRunning: Bool = false
    @Published private(set) var lastRawAccuracy: Double?
    @Published private(set) var lastRawAt: Date?
    @Published private(set) var gpsFilteredCount: Int = 0
    @Published private(set) var lastFilterReason: String = "-"

    // MARK: - Private BLE / Location State

    private let bleQueue = DispatchQueue(label: "com.lumimod.luminol.ble", qos: .utility)
    private var centralManager: CBCentralManager!
    private let locationService = LocationSyncService()

    private var activePeripheral: CBPeripheral?
    private var discoveredPeripherals: [UUID: (peripheral: CBPeripheral, name: String)] = [:]
    private var gpsFixChar: CBCharacteristic?
    private var timeSyncChar: CBCharacteristic?
    private var camStatusChar: CBCharacteristic?
    private var servicesReadyForPeripheralID: UUID?
    private var wifiCtrlChar: CBCharacteristic?
    private var wifiCmdSeq: UInt8 = 0
    private var wifiTruncReadKey: UInt16 = 0xFFFF
    private var wifiWaiters: [UUID: (predicate: (GeotagProtocol.CameraWifiStatus) -> Bool, resume: (GeotagProtocol.CameraWifiStatus?) -> Void)] = [:]
    private var wifiWorkflowTask: Task<Void, Never>?
    private var wifiProbeTask: Task<Void, Never>?
    private var wifiWorkflowGen: UInt64 = 0
    private var autoRejoinAttemptedSSID: String?

    private var latestLocation: CLLocation?
    private var blePowerMode: SyncPowerMode = .eco
    private var bleAutoClockSync: Bool = true
    private var bleAutoReconnect: Bool = true
    private var bleSavedCameraID: UUID?
    private var bleSavedCameraName: String?
    private var isFallbackScanning: Bool = false
    private var isManualScanning: Bool = false
    private var suppressAutoPushUntilMove: Bool = false
    private var suppressRefLoc: CLLocation?
    private var waitingForFixLogged: Bool = false

    private var lastSentLocation: CLLocation?
    private var lastSentDate: Date?
    private var lastClockSyncDate: Date?
    private var keepaliveTimer: DispatchSourceTimer?
    private var needFixFallbackWork: DispatchWorkItem?
    private var tzObserver: NSObjectProtocol?

    private override init() {
        let ud = UserDefaults.standard
        if let rawMode = ud.string(forKey: Self.kPowerMode),
           let parsed = SyncPowerMode(rawValue: rawMode) {
            self.powerMode = parsed
            self.blePowerMode = parsed
        } else {
            self.powerMode = .eco
            self.blePowerMode = .eco
        }
        let clk = ud.object(forKey: Self.kAutoClockSync) as? Bool ?? true
        let reconn = ud.object(forKey: Self.kAutoReconnect) as? Bool ?? true
        let dbg = ud.object(forKey: Self.kDebugMode) as? Bool ?? false
        let lang = ud.string(forKey: Self.kAppLanguage).flatMap(AppLanguage.init(rawValue:)) ?? .system
        let prefer5G = ud.object(forKey: Self.kPrefer5GHzHotspot) as? Bool ?? true
        self.autoClockSync = clk
        self.autoReconnect = reconn
        self.debugMode = dbg
        self.appLanguage = lang
        self.prefer5GHzHotspot = prefer5G
        self.bleAutoClockSync = clk
        self.bleAutoReconnect = reconn

        if let idStr = ud.string(forKey: Self.kSavedCameraID), let uuid = UUID(uuidString: idStr) {
            let nm = ud.string(forKey: Self.kSavedCameraName) ?? "Luminol-S5"
            self.savedCameraID = uuid
            self.savedCameraName = nm
            self.bleSavedCameraID = uuid
            self.bleSavedCameraName = nm
        }

        super.init()

        locationService.applyMode(powerMode)
        locationAuth = locationService.authorizationStatus
        needsLocationSettings = locationService.needsManualSettingsUpgrade
        isReducedAccuracy = locationService.isReducedAccuracy

        locationService.onAuthorizationChange = { [weak self] status in
            DispatchQueue.main.async {
                guard let self else { return }
                self.locationAuth = status
                self.needsLocationSettings = self.locationService.needsManualSettingsUpgrade
                self.isReducedAccuracy = self.locationService.isReducedAccuracy
                if self.phase.isConnected && (status == .authorizedAlways || status == .authorizedWhenInUse) {
                    self.locationService.start()
                    self.gpsRunning = self.locationService.isRunning
                }
            }
        }
        locationService.onLocationUpdate = { [weak self] loc in
            self?.handleNewLocation(loc)
        }
        locationService.onRawSample = { [weak self] loc, accepted, reason in
            DispatchQueue.main.async {
                guard let self else { return }
                self.lastRawAccuracy = loc.horizontalAccuracy
                self.lastRawAt = loc.timestamp
                self.gpsFilteredCount = self.locationService.filteredCount
                if !accepted {
                    self.lastFilterReason = reason
                }
            }
            if !accepted {
                self?.appendLog("GPS drop (\(reason))")
            }
        }
        locationService.onError = { [weak self] err in
            self?.appendLog("GPS error: \(err.localizedDescription)")
        }
        locationService.onDebugLog = { [weak self] msg in
            self?.appendLog(msg)
        }

        tzObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSSystemTimeZoneDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.phase.isConnected, self.autoClockSync else { return }
            self.appendLog("Timezone changed -> syncing camera clock")
            self.bleQueue.async { self.sendTimeSync(force: true) }
        }

        centralManager = CBCentralManager(
            delegate: self,
            queue: bleQueue,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier,
                CBCentralManagerOptionShowPowerAlertKey: true
            ]
        )
    }

    deinit {
        if let tzObserver { NotificationCenter.default.removeObserver(tzObserver) }
        stopKeepaliveTimer()
    }

    // MARK: - Public Actions

    func requestLocationPermission() {
        locationService.requestAlwaysPermission()
        DispatchQueue.main.async {
            self.needsLocationSettings = self.locationService.needsManualSettingsUpgrade
            self.isReducedAccuracy = self.locationService.isReducedAccuracy
        }
    }

    func openLocationSettings() {
        locationService.openAppSettings()
    }

    func startScan() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            guard self.centralManager.state == .poweredOn else {
                self.appendLog("Scan skipped: BT state=\(Self.btStateLabel(self.centralManager.state))")
                return
            }
            let alreadyConnected = (self.activePeripheral?.state == .connected && self.gpsFixChar != nil)
            self.isManualScanning = true
            self.isFallbackScanning = false
            DispatchQueue.main.async {
                self.isFallbackScanActive = false
                self.discoveredCameras.removeAll()
                if !alreadyConnected {
                    self.phase = .scanning
                }
            }
            self.discoveredPeripherals.removeAll()
            self.centralManager.scanForPeripherals(
                withServices: [GeotagProtocol.serviceUUID],
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )
            self.appendLog("Manual scan started (svc=7C4E0001...)")
        }
    }

    func stopScan() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.isManualScanning = false
            if !self.isFallbackScanning && self.centralManager.state == .poweredOn {
                self.centralManager.stopScan()
            }
            let connectedReady = (self.activePeripheral?.state == .connected && self.gpsFixChar != nil)
            let hasSaved = (self.bleSavedCameraID != nil)
            let autoReconn = self.bleAutoReconnect
            DispatchQueue.main.async {
                if connectedReady {
                    self.phase = .connected
                } else if self.phase == .scanning {
                    if hasSaved {
                        self.phase = autoReconn ? .waitingForCamera : .disconnected
                    } else {
                        self.phase = .unpaired
                    }
                }
            }
        }
    }

    func selectAndConnect(cameraID: UUID) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.isManualScanning = false
            self.isFallbackScanning = false
            if self.centralManager.state == .poweredOn {
                self.centralManager.stopScan()
            }
            DispatchQueue.main.async { self.isFallbackScanActive = false }

            let cachedEntry = self.discoveredPeripherals[cameraID]
            guard let peripheral = cachedEntry?.peripheral
                    ?? self.centralManager.retrievePeripherals(withIdentifiers: [cameraID]).first else {
                self.appendLog("Camera not found in CoreBluetooth cache")
                return
            }
            // If switching away from an existing peripheral, cleanly disconnect it first.
            if let old = self.activePeripheral, old.identifier != peripheral.identifier {
                self.stopKeepaliveTimer()
                self.needFixFallbackWork?.cancel()
                self.needFixFallbackWork = nil
                self.gpsFixChar = nil
                self.timeSyncChar = nil
                self.camStatusChar = nil
                self.servicesReadyForPeripheralID = nil
                self.latestLocation = nil
                self.lastSentLocation = nil
                self.lastSentDate = nil
                self.updateCharFlags()
                self.centralManager.cancelPeripheralConnection(old)
            }
            let name = cachedEntry?.name ?? peripheral.name ?? "Luminol-S5"
            self.persistCamera(id: peripheral.identifier, name: name)
            self.connectPeripheral(peripheral)
        }
    }

    func reconnectSavedCamera() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.appendLog("Manual reconnect requested")
            if let p = self.activePeripheral, p.state == .connecting {
                self.centralManager.cancelPeripheralConnection(p)
                self.activePeripheral = nil
            }
            self.armPendingReconnect(allowFallbackScan: true, forceManual: true)
        }
    }

    func forgetCamera() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.isManualScanning = false
            self.isFallbackScanning = false
            if self.centralManager.state == .poweredOn {
                self.centralManager.stopScan()
            }
            if let p = self.activePeripheral {
                self.centralManager.cancelPeripheralConnection(p)
            }
            self.activePeripheral = nil
            self.gpsFixChar = nil
            self.timeSyncChar = nil
            self.camStatusChar = nil
            self.servicesReadyForPeripheralID = nil
            self.wifiCtrlChar = nil
            self.wifiTruncReadKey = 0xFFFF
            self.failAllWifiWaitersLocked()
            self.latestLocation = nil
            self.lastSentLocation = nil
            self.lastSentDate = nil
            self.lastClockSyncDate = nil
            self.suppressAutoPushUntilMove = false
            self.suppressRefLoc = nil
            self.waitingForFixLogged = false
            self.bleSavedCameraID = nil
            self.bleSavedCameraName = nil
            UserDefaults.standard.removeObject(forKey: Self.kSavedCameraID)
            UserDefaults.standard.removeObject(forKey: Self.kSavedCameraName)
            self.stopKeepaliveTimer()
            self.needFixFallbackWork?.cancel()
            self.needFixFallbackWork = nil
            DispatchQueue.main.async {
                self.wifiWorkflowTask?.cancel()
                self.wifiWorkflowTask = nil
                self.wifiProbeTask?.cancel()
                self.wifiProbeTask = nil
                self.wifiWorkflowGen &+= 1
                self.locationService.stop()
                self.gpsRunning = false
                self.savedCameraID = nil
                self.savedCameraName = nil
                self.cameraStatus = nil
                self.lastLocation = nil
                self.lastFixSentAt = nil
                self.lastFixReason = "-"
                self.lastClockSentAt = nil
                self.lastStatusRxAt = nil
                self.lastStatusCmd = "-"
                self.lastRSSI = nil
                self.connectedAt = nil
                self.disconnectedAt = nil
                self.lastDisconnectReason = "-"
                self.totalFixesSent = 0
                self.totalClocksSent = 0
                self.cameraSupportsWifiControl = false
                self.wifiProbeState = .disconnected
                self.cameraWifiStatus = nil
                self.lastJoinedHotspotSSID = nil
                self.autoRejoinAttemptedSSID = nil
                self.wifiJoinPhase = .idle
                self.isFallbackScanActive = false
                self.isNotifySubscribed = false
                self.gattCharsReady = "----"
                self.peripheralStateLabel = "None"
                self.phase = .unpaired
            }
            self.appendLog("Forgot saved camera")
        }
    }

    func syncNow() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.suppressAutoPushUntilMove = false
            self.suppressRefLoc = nil
            if let p = self.activePeripheral, p.state == .connected {
                p.readRSSI()
            }
            self.sendTimeSync(force: true, bypassAutoGate: true)
            if let loc = self.latestLocation,
               abs(loc.timestamp.timeIntervalSinceNow) <= 60 {
                self.sendGPSFix(loc, reason: "manual")
            } else {
                DispatchQueue.main.async {
                    self.locationService.requestImmediateFix()
                }
                self.appendLog("Manual sync: nudged GPS for fresh fix...")
            }
            if let p = self.activePeripheral, let stChar = self.camStatusChar {
                p.readValue(for: stChar)
            }
        }
    }

    func clearCameraFix() {
        bleQueue.async { [weak self] in
            guard let self, let p = self.activePeripheral, let ch = self.gpsFixChar else { return }
            self.suppressRefLoc = self.latestLocation
            self.suppressAutoPushUntilMove = true
            self.latestLocation = nil
            self.lastSentLocation = nil
            self.lastSentDate = nil
            self.needFixFallbackWork?.cancel()
            self.needFixFallbackWork = nil

            let pkt = GeotagProtocol.encodeGPSClear()
            let writeType: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse)
                ? .withoutResponse : .withResponse
            p.writeValue(pkt, for: ch, type: writeType)
            self.appendLog("TX clear-fix ('V') type=\(writeType == .withoutResponse ? "NR" : "RSP") (auto-push paused until movement/manual sync)")
            // Camera uiTSK timer applies clear within 500 ms and sends GEO_CMD_INFO notify;
            // schedule a delayed fallback read only if notifications aren't active.
            if let stChar = self.camStatusChar, !stChar.isNotifying {
                self.bleQueue.asyncAfter(deadline: .now() + 0.7) { [weak self, weak p] in
                    guard let self, let p, p.identifier == self.activePeripheral?.identifier,
                          p.state == .connected, let ch = self.camStatusChar else { return }
                    p.readValue(for: ch)
                }
            }
        }
    }

    func clearLogs() {
        DispatchQueue.main.async {
            self.logs.removeAll()
        }
    }

    // MARK: - BLE Remote Wi-Fi Control & Auto-Join

    /// Write a Wi-Fi control command on `bleQueue`.
    /// Uses native `7C4E0005` when discovered; otherwise automatically falls back to the
    /// zero-cache 6-byte `"WF"` tunnel over `7C4E0003` (`TIME_SYNC`) so stale iOS GATT caches
    /// can NEVER block remote Wi-Fi control!
    private func writeWifiCommandLocked(
        op: GeotagProtocol.WifiControlOp,
        flags: GeotagProtocol.WifiControlCmdFlags,
        seqOverride: UInt8? = nil
    ) -> UInt8? {
        guard let p = activePeripheral, p.state == .connected else { return nil }
        let seq: UInt8
        if let fixed = seqOverride {
            seq = fixed
        } else {
            wifiCmdSeq &+= 1
            if wifiCmdSeq == 0 { wifiCmdSeq = 1 }
            seq = wifiCmdSeq
            wifiTruncReadKey = 0xFFFF
        }

        if let ch = wifiCtrlChar {
            let pkt = GeotagProtocol.encodeWifiCommand(op: op, flags: flags, seq: seq)
            let writeType: CBCharacteristicWriteType = ch.properties.contains(.write)
                ? .withResponse : .withoutResponse
            p.writeValue(pkt, for: ch, type: writeType)
            appendLog("TX WIFI_CTRL[7C4E0005] op=\(op.rawValue) flags=0x\(String(format: "%02X", flags.rawValue)) seq=\(seq)")
            return seq
        } else if let tunCh = timeSyncChar {
            let pkt = GeotagProtocol.encodeTunneledWifiCommand(op: op, flags: flags, seq: seq)
            let writeType: CBCharacteristicWriteType = tunCh.properties.contains(.write)
                ? .withResponse : .withoutResponse
            p.writeValue(pkt, for: tunCh, type: writeType)
            appendLog("TX WIFI_CTRL[tunnel:03] op=\(op.rawValue) flags=0x\(String(format: "%02X", flags.rawValue)) seq=\(seq)")
            return seq
        }
        return nil
    }

    /// Actively probe the camera over BLE right after connect (never relying on iOS GATT cache).
    /// Sends `QUERY` via `7C4E0005` (or `"WF"` tunnel on `7C4E0003`) and confirms capability on live reply.
    func probeCameraWifiCapability(silent: Bool = false) {
        DispatchQueue.main.async {
            guard !self.wifiJoinPhase.isBusy else { return }
            self.wifiProbeTask?.cancel()
            guard self.phase.isConnected else {
                self.wifiProbeState = .disconnected
                return
            }
            if !self.wifiProbeState.isConfirmed {
                self.wifiProbeState = .probing
            }
            self.wifiProbeTask = Task { [weak self] in
                guard let self else { return }
                let res = await self.sendAndWaitForWifiStatus(
                    op: .query,
                    flags: [],
                    seqOverride: silent ? 0 : nil,
                    timeoutSeconds: 3.5,
                    pollDelays: [1.2, 2.4]
                ) { st, seq in
                    (seq != 0 && st.lastSeq == seq) || st.protoVersion == GeotagProtocol.wifiProtoVersion
                }
                guard !Task.isCancelled else { return }
                if case .received = res {
                    return // `handleWifiStatusData` already published `.confirmed`
                }
                await MainActor.run {
                    if self.phase.isConnected && !self.wifiProbeState.isConfirmed {
                        self.wifiProbeState = .noResponse
                    }
                }
                self.appendLog("WIFI_CTRL active probe timed out (update camera geotag.s5p?)")
            }
        }
    }

    func queryCameraWifiStatus() {
        probeCameraWifiCapability()
    }

    /// Called by `GalleryStore` when app returns to foreground.
    func handleAppWillEnterForeground() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            if let p = self.activePeripheral, p.state == .connected {
                p.readRSSI()
                self.probeCameraWifiCapability(silent: true)
            } else if self.centralManager.state == .poweredOn,
                      self.bleAutoReconnect,
                      self.bleSavedCameraID != nil,
                      self.activePeripheral?.state != .connecting {
                self.armPendingReconnect(allowFallbackScan: true)
            }
        }
    }

    /// Called by `GalleryStore` when iOS Wi-Fi interface IPv4s change.
    @MainActor
    func handleSystemWifiChanged(wifiIPs: Set<UInt32>) {
        guard phase.isConnected, !wifiJoinPhase.isBusy, let st = cameraWifiStatus else { return }
        if st.state == .staReady, !st.ipAddress.isEmpty,
           st.flags.contains(.galiosLoaded), st.flags.contains(.galiosRunning) {
            let port = st.tcpPort != 0 ? st.tcpPort : GalleryProtocol.defaultTCPPort
            GalleryStore.shared.autoConnectIfReachable(host: st.ipAddress, port: port, isCameraAP: false)
        } else if st.state == .apReady, GalleryClient.isAnyIPv4InCameraAPSubnet(wifiIPs) {
            let host = st.ipAddress.isEmpty ? GalleryProtocol.defaultAPHost : st.ipAddress
            let port = st.tcpPort != 0 ? st.tcpPort : GalleryProtocol.defaultTCPPort
            GalleryStore.shared.autoConnectIfReachable(host: host, port: port, isCameraAP: true)
        }
    }

    /// Fast rejoin to an already-active camera hotspot without restarting camera `hostapd`.
    @MainActor
    func joinActiveCameraHotspot() {
        guard !wifiJoinPhase.isBusy else { return }
        let lang = appLanguage
        let targetBand = preferredHotspotBand
        guard phase.isConnected else {
            wifiJoinPhase = .failed(lang.t(
                "Connect your camera over Bluetooth first.",
                "请先通过蓝牙连接相机。"
            ))
            return
        }
        wifiWorkflowTask?.cancel()
        wifiWorkflowGen &+= 1
        let gen = wifiWorkflowGen
        wifiJoinPhase = .requestingCamera(bandGHz: targetBand)
        wifiWorkflowTask = Task { [weak self] in
            guard let self else { return }
            let res = await self.sendAndWaitForWifiStatus(
                op: .query,
                flags: [],
                timeoutSeconds: 4.0,
                pollDelays: [1.5]
            ) { st, seq in
                st.lastSeq == seq || st.protoVersion == GeotagProtocol.wifiProtoVersion
            }
            guard !Task.isCancelled else { return }
            if case .received(let st) = res,
               st.state == .apReady,
               Int(st.bandGHz) == targetBand,
               !st.ssid.isEmpty,
               !st.psk.isEmpty {
                await self.continueEnableCameraWifiFlow(status: st, gen: gen, lang: lang)
            } else {
                await MainActor.run {
                    if let cur = self.cameraWifiStatus, cur.state == .apReady, Int(cur.bandGHz) != targetBand,
                       GalleryStore.shared.connectionState != .disconnected {
                        GalleryStore.shared.disconnect(userInitiated: false)
                    }
                }
                await self.runEnableCameraWifiFlow(band: targetBand, gen: gen, lang: lang)
            }
        }
    }

    @MainActor
    private func startRejoinExistingHotspot(status st: GeotagProtocol.CameraWifiStatus) {
        guard !wifiJoinPhase.isBusy else { return }
        wifiWorkflowTask?.cancel()
        wifiWorkflowGen &+= 1
        let gen = wifiWorkflowGen
        let lang = appLanguage
        wifiJoinPhase = .joiningHotspot(ssid: st.ssid)
        wifiWorkflowTask = Task { [weak self] in
            await self?.continueEnableCameraWifiFlow(status: st, gen: gen, lang: lang)
        }
    }

    /// Clear any stale failure banner & scrub cached AP PSK once the album connects (auto or manual).
    @MainActor
    func handleGalleryConnected() {
        if case .failed = wifiJoinPhase {
            wifiJoinPhase = .idle
        }
        if let st = cameraWifiStatus, !st.psk.isEmpty {
            cameraWifiStatus = st.withRedactedPSK
        }
    }

    /// Cancel an in-progress BLE Wi-Fi startup / hotspot join / album connect flow immediately.
    @MainActor
    func cancelWifiJoinFlow() {
        wifiWorkflowTask?.cancel()
        wifiWorkflowTask = nil
        wifiWorkflowGen &+= 1
        if case .connecting = GalleryStore.shared.connectionState {
            GalleryStore.shared.disconnect(userInitiated: false)
        }
        if let st = cameraWifiStatus, !st.psk.isEmpty {
            cameraWifiStatus = st.withRedactedPSK
        }
        wifiJoinPhase = .idle
    }

    /// One-tap remote flow:
    /// 1. Send BLE `WIFI_CTRL` command to power on camera 5 GHz (or 2.4 GHz) AP + Wireless Album.
    /// 2. Wait for camera `AP_READY` (with unique per-camera SSID + PSK) or `STA_READY`.
    /// 3. Automatically join camera Wi-Fi via `NEHotspotConfigurationManager` (`joinOnce = true`).
    /// 4. Auto-connect `GalleryStore` to the camera's TCP album endpoint.
    @MainActor
    func enableCameraWifiAndConnect(band: Int? = nil) {
        guard !wifiJoinPhase.isBusy else { return }
        let targetBand = ((band ?? preferredHotspotBand) == 2) ? 2 : 5
        let lang = appLanguage
        guard phase.isConnected else {
            wifiJoinPhase = .failed(lang.t(
                "Connect your camera over Bluetooth first.",
                "请先通过蓝牙连接相机。"
            ))
            return
        }

        // BUG-1: If switching AP band while already connected, close old TCP socket before camera restarts hostapd.
        if let cur = cameraWifiStatus, cur.state == .apReady, Int(cur.bandGHz) != targetBand,
           GalleryStore.shared.connectionState != .disconnected {
            GalleryStore.shared.disconnect(userInitiated: false)
        }

        wifiWorkflowTask?.cancel()
        wifiWorkflowGen &+= 1
        let gen = wifiWorkflowGen
        wifiJoinPhase = .requestingCamera(bandGHz: targetBand)
        wifiWorkflowTask = Task { [weak self] in
            await self?.runEnableCameraWifiFlow(band: targetBand, gen: gen, lang: lang)
        }
    }

    /// Disconnect gallery, power off camera Wi-Fi/AP over BLE to save battery, and drop temporary iOS hotspot config.
    @MainActor
    func stopCameraWifiOverBLE() {
        wifiWorkflowTask?.cancel()
        wifiWorkflowGen &+= 1
        let gen = wifiWorkflowGen
        let apSSID = (cameraWifiStatus?.state == .apReady) ? cameraWifiStatus?.ssid : nil
        let ssidToForget = lastJoinedHotspotSSID ?? apSSID
        wifiJoinPhase = .stopping

        if GalleryStore.shared.connectionState != .disconnected {
            GalleryStore.shared.disconnect()
        }
        if let st = cameraWifiStatus, !st.psk.isEmpty {
            cameraWifiStatus = st.withRedactedPSK
        }

        wifiWorkflowTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.sendAndWaitForWifiStatus(
                op: .stopWifi,
                flags: [.stopGallery],
                timeoutSeconds: 6.0,
                pollDelays: [2.0, 4.0]
            ) { st, seq in
                st.lastSeq == seq && (st.state == .off || st.state == .error)
            }
            if let ssid = ssidToForget, !ssid.isEmpty {
                NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
                self.appendLog("Removed temporary hotspot config for \(ssid)")
            }
            await MainActor.run {
                guard self.wifiWorkflowGen == gen else { return }
                self.lastJoinedHotspotSSID = nil
                self.autoRejoinAttemptedSSID = nil
                self.wifiJoinPhase = .idle
            }
        }
    }

    private func runEnableCameraWifiFlow(band: Int, gen: UInt64, lang: AppLanguage) async {
        let preferFast = await MainActor.run { GalleryStore.shared.preferHighSpeed }
        let op: GeotagProtocol.WifiControlOp = (band == 2) ? .startAP2G : .startAP5G
        let flags: GeotagProtocol.WifiControlCmdFlags = preferFast ? [.highSpeed] : []

        let result = await sendAndWaitForWifiStatus(
            op: op,
            flags: flags,
            timeoutSeconds: 25.0,
            pollDelays: [4.0, 9.0, 15.0, 20.0]
        ) { st, seq in
            st.lastSeq == seq && (st.state == .apReady || st.state == .staReady || st.state == .error)
        }

        guard !Task.isCancelled else { return }
        switch result {
        case .sendFailed:
            await MainActor.run {
                guard self.wifiWorkflowGen == gen else { return }
                self.wifiJoinPhase = .failed(lang.t(
                    "Failed to send BLE Wi-Fi command to camera.",
                    "向相机发送蓝牙 Wi-Fi 指令失败。"
                ))
            }
            return
        case .timedOut:
            await MainActor.run {
                guard self.wifiWorkflowGen == gen else { return }
                self.wifiJoinPhase = .failed(lang.t(
                    "Camera Wi-Fi startup timed out. Make sure s5netd is installed and try again.",
                    "相机 Wi-Fi 启动超时，请确认已部署核心网络组件后重试。"
                ))
            }
            return
        case .received(let st):
            await continueEnableCameraWifiFlow(status: st, gen: gen, lang: lang)
        }
    }

    private func continueEnableCameraWifiFlow(
        status st: GeotagProtocol.CameraWifiStatus,
        gen: UInt64,
        lang: AppLanguage
    ) async {
        if st.state == .error {
            let reason: String
            switch st.errCode {
            case .noNet:
                reason = lang.t(
                    "Camera Wi-Fi service unavailable (missing s5netd).",
                    "相机端无线网络服务不可用（缺少 s5netd）。"
                )
            case .busy:
                reason = lang.t(
                    "Camera Wi-Fi is busy. Disable stock camera Wi-Fi/Bluetooth first.",
                    "相机 Wi-Fi 正被占用，请先关闭相机原厂 Wi-Fi/蓝牙。"
                )
            default:
                reason = lang.t("Camera failed to start Wi-Fi hotspot.", "相机开启 Wi-Fi 热点失败。")
            }
            await MainActor.run {
                guard self.wifiWorkflowGen == gen else { return }
                self.wifiJoinPhase = .failed(reason)
            }
            return
        }

        // Step 2: Join camera's standalone AP if in AP_READY mode (STA_READY means camera is already on LAN Wi-Fi).
        if st.state == .apReady {
            guard !st.ssid.isEmpty, !st.psk.isEmpty else {
                await MainActor.run {
                    guard self.wifiWorkflowGen == gen else { return }
                    self.wifiJoinPhase = .failed(lang.t(
                        "Camera hotspot is active, but credentials were not received.",
                        "相机热点已开启，但未收到完整的热点账号密码，请点击刷新状态。"
                    ))
                }
                return
            }

            // Ensure any stale TCP socket from an earlier AP/band is closed before re-joining.
            let prevSSID = await MainActor.run { () -> String? in
                if GalleryStore.shared.connectionState != .disconnected {
                    GalleryStore.shared.disconnect(userInitiated: false)
                }
                return self.lastJoinedHotspotSSID
            }
            if let prevSSID, !prevSSID.isEmpty, prevSSID != st.ssid {
                NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: prevSSID)
            }

            await MainActor.run {
                guard self.wifiWorkflowGen == gen else { return }
                self.wifiJoinPhase = .joiningHotspot(ssid: st.ssid)
            }

            let joinResult = await applyHotspotConfiguration(ssid: st.ssid, passphrase: st.psk)
            guard !Task.isCancelled else {
                if case .success = joinResult {
                    NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: st.ssid)
                }
                return
            }
            switch joinResult {
            case .success:
                await MainActor.run {
                    guard self.wifiWorkflowGen == gen else { return }
                    self.lastJoinedHotspotSSID = st.ssid
                }
                appendLog("Joined camera Wi-Fi AP: \(st.ssid)")
            case .failure(let err):
                let friendly = describeHotspotError(err, ssid: st.ssid, lang: lang)
                appendLog("Hotspot join failed (\(st.ssid)): \(err.localizedDescription)")
                await MainActor.run {
                    guard self.wifiWorkflowGen == gen else { return }
                    self.wifiJoinPhase = .failed(friendly)
                }
                return
            }
        }

        // Step 3: Auto-connect GalleryStore if galios.s5p is loaded on camera.
        let host = st.ipAddress.isEmpty ? GalleryProtocol.defaultAPHost : st.ipAddress
        let port = st.tcpPort != 0 ? st.tcpPort : GalleryProtocol.defaultTCPPort

        guard st.flags.contains(.galiosLoaded) else {
            await MainActor.run {
                guard self.wifiWorkflowGen == gen else { return }
                if st.state == .apReady {
                    self.wifiJoinPhase = .failed(lang.t(
                        "Joined \(st.ssid), but Wireless Album plugin (galios.s5p) is not loaded on camera.",
                        "已连上相机 Wi-Fi (\(st.ssid))，但相机未加载无线相册插件 (galios.s5p)。"
                    ))
                } else {
                    self.wifiJoinPhase = .failed(lang.t(
                        "Camera is on LAN Wi-Fi (\(host)), but Wireless Album plugin (galios.s5p) is not loaded.",
                        "相机已连接局域网 Wi-Fi (\(host))，但未加载无线相册插件 (galios.s5p)。"
                    ))
                }
            }
            return
        }

        await MainActor.run {
            guard self.wifiWorkflowGen == gen else { return }
            self.wifiJoinPhase = .connectingGallery(host: host)
        }

        // Give iOS Wi-Fi interface route ~0.8s to finish DHCP/route assignment after AP join.
        if st.state == .apReady {
            try? await Task.sleep(nanoseconds: 800_000_000)
        }
        guard !Task.isCancelled else { return }

        var connected = false
        for attempt in 1...3 {
            if Task.isCancelled { return }
            // In STA_READY, reuse an already-live connection to the exact same host.
            if st.state == .staReady {
                let alreadySameHost = await MainActor.run { () -> Bool in
                    if case .connected(let curHost, _, _, _) = GalleryStore.shared.connectionState {
                        return curHost == host
                    }
                    return false
                }
                if alreadySameHost {
                    connected = true
                    break
                }
            }
            if await GalleryStore.shared.connectAndWait(to: host, port: port) {
                connected = true
                break
            }
            if attempt < 3 {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
        }

        guard !Task.isCancelled else { return }
        await MainActor.run {
            guard self.wifiWorkflowGen == gen else { return }
            if connected {
                self.wifiJoinPhase = .connected(ssid: st.ssid)
            } else if st.state == .apReady {
                self.wifiJoinPhase = .failed(lang.t(
                    "Joined \(st.ssid), but album connection failed. Tap Connect to retry.",
                    "已连上相机热点 \(st.ssid)，但相册服务连接失败，请点击重试连接。"
                ))
            } else {
                self.wifiJoinPhase = .failed(lang.t(
                    "Camera is on LAN Wi-Fi (\(host)), but album connection failed. Ensure iPhone is on the same Wi-Fi.",
                    "相机已连接局域网 Wi-Fi（\(host)），但相册连接失败，请确认手机与相机在同一 Wi-Fi 下。"
                ))
            }
        }
        if connected {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await MainActor.run {
                guard self.wifiWorkflowGen == gen else { return }
                if case .connected = self.wifiJoinPhase {
                    self.wifiJoinPhase = .idle
                }
            }
        }
    }

    private final class CancelBox: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }
        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }

    private enum WifiCommandWaitResult {
        case sendFailed
        case timedOut
        case received(GeotagProtocol.CameraWifiStatus)
    }

    /// Atomically register the response waiter and write the BLE command on `bleQueue`
    /// so fast camera responses can never race ahead of waiter registration, and cancel cleanly.
    private func sendAndWaitForWifiStatus(
        op: GeotagProtocol.WifiControlOp,
        flags: GeotagProtocol.WifiControlCmdFlags,
        seqOverride: UInt8? = nil,
        timeoutSeconds: Double,
        pollDelays: [Double],
        predicate: @escaping (GeotagProtocol.CameraWifiStatus, UInt8) -> Bool
    ) async -> WifiCommandWaitResult {
        let waiterID = UUID()
        let cancelBox = CancelBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                bleQueue.async { [weak self] in
                    guard let self else {
                        cont.resume(returning: .sendFailed)
                        return
                    }
                    if cancelBox.isCancelled {
                        cont.resume(returning: .timedOut)
                        return
                    }

                    var timeoutWork: DispatchWorkItem?
                    var pollWorks: [DispatchWorkItem] = []

                    let finish: (GeotagProtocol.CameraWifiStatus?) -> Void = { st in
                        timeoutWork?.cancel()
                        timeoutWork = nil
                        for pw in pollWorks { pw.cancel() }
                        pollWorks.removeAll()
                        if let st {
                            cont.resume(returning: .received(st))
                        } else {
                            cont.resume(returning: .timedOut)
                        }
                    }

                    // Peek next seq before write so waiter can be registered BEFORE writeValue (zero race gap!)
                    guard self.activePeripheral?.state == .connected,
                          (self.wifiCtrlChar != nil || self.timeSyncChar != nil) else {
                        cont.resume(returning: .sendFailed)
                        return
                    }
                    let nextSeq: UInt8
                    if let ov = seqOverride {
                        nextSeq = ov
                    } else {
                        var s = self.wifiCmdSeq &+ 1
                        if s == 0 { s = 1 }
                        nextSeq = s
                    }
                    self.wifiWaiters[waiterID] = (predicate: { predicate($0, nextSeq) }, resume: finish)

                    guard self.writeWifiCommandLocked(op: op, flags: flags, seqOverride: seqOverride) != nil else {
                        self.wifiWaiters.removeValue(forKey: waiterID)
                        cont.resume(returning: .sendFailed)
                        return
                    }

                    for d in pollDelays {
                        let pw = DispatchWorkItem { [weak self] in
                            guard let self, self.wifiWaiters[waiterID] != nil,
                                  let per = self.activePeripheral, per.state == .connected else { return }
                            if let wc = self.wifiCtrlChar, wc.properties.contains(.read) {
                                per.readValue(for: wc)
                            } else {
                                // Tunnel mode: send silent QUERY(seq=0) so camera notifies current status on 7C4E0004
                                _ = self.writeWifiCommandLocked(op: .query, flags: [], seqOverride: 0)
                            }
                        }
                        pollWorks.append(pw)
                        self.bleQueue.asyncAfter(deadline: .now() + d, execute: pw)
                    }

                    let work = DispatchWorkItem { [weak self] in
                        guard let self, let entry = self.wifiWaiters.removeValue(forKey: waiterID) else { return }
                        entry.resume(nil)
                    }
                    timeoutWork = work
                    self.bleQueue.asyncAfter(deadline: .now() + timeoutSeconds, execute: work)
                }
            }
        } onCancel: { [weak self] in
            cancelBox.cancel()
            self?.bleQueue.async {
                guard let self, let entry = self.wifiWaiters.removeValue(forKey: waiterID) else { return }
                entry.resume(nil)
            }
        }
    }

    private func notifyWifiWaitersLocked(_ status: GeotagProtocol.CameraWifiStatus) {
        let ids = Array(wifiWaiters.keys)
        for id in ids {
            guard let entry = wifiWaiters[id], entry.predicate(status) else { continue }
            wifiWaiters.removeValue(forKey: id)
            entry.resume(status)
        }
    }

    private func failAllWifiWaitersLocked() {
        let entries = Array(wifiWaiters.values)
        wifiWaiters.removeAll()
        for entry in entries {
            entry.resume(nil)
        }
    }

    private enum HotspotApplyOutcome {
        case freshSuccess
        case alreadyAssociated
        case failure(Error)
    }

    private func applyHotspotConfiguration(ssid: String, passphrase: String, allowStaleRetry: Bool = true) async -> Result<Void, Error> {
        let first: HotspotApplyOutcome = await withCheckedContinuation { cont in
            let config = NEHotspotConfiguration(ssid: ssid, passphrase: passphrase, isWEP: false)
            config.joinOnce = true
            NEHotspotConfigurationManager.shared.apply(config) { error in
                if let error {
                    let nsErr = error as NSError
                    if nsErr.domain == NEHotspotConfigurationErrorDomain,
                       nsErr.code == NEHotspotConfigurationError.alreadyAssociated.rawValue {
                        cont.resume(returning: .alreadyAssociated)
                        return
                    }
                    cont.resume(returning: .failure(error))
                } else {
                    cont.resume(returning: .freshSuccess)
                }
            }
        }
        switch first {
        case .freshSuccess:
            return .success(())
        case .failure(let err):
            return .failure(err)
        case .alreadyAssociated:
            // Only retry on stale iOS `.alreadyAssociated` ghost state if DHCP still hasn't
            // assigned a `192.168.54.0/24` IPv4 after a brief grace window.
            if allowStaleRetry && !GalleryClient.isAnyIPv4InCameraAPSubnet(GalleryClient.currentWifiIPv4s()) {
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard !Task.isCancelled else { return .success(()) }
                if !GalleryClient.isAnyIPv4InCameraAPSubnet(GalleryClient.currentWifiIPv4s()) {
                    NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard !Task.isCancelled else { return .success(()) }
                    return await applyHotspotConfiguration(ssid: ssid, passphrase: passphrase, allowStaleRetry: false)
                }
            }
            return .success(())
        }
    }

    private func describeHotspotError(_ error: Error, ssid: String, lang: AppLanguage) -> String {
        let nsErr = error as NSError
        if nsErr.domain == NEHotspotConfigurationErrorDomain {
            switch NEHotspotConfigurationError(rawValue: nsErr.code) {
            case .userDenied:
                return lang.t(
                    "Cancelled joining \(ssid). You can retry or copy the password below.",
                    "已取消加入 \(ssid)，可重试或复制下方密码手动连接。"
                )
            case .invalid, .internal, .unknown:
                return lang.t(
                    "Auto-join unavailable (requires Hotspot Configuration capability). Copy the password below to join \(ssid) in Settings.",
                    "自动加入受限（需开启 Hotspot Configuration 签名权限）。相机热点已开启，可复制下方密码前往系统 Wi-Fi 连接 \(ssid)。"
                )
            default:
                break
            }
        }
        return lang.t(
            "Could not auto-join \(ssid): \(error.localizedDescription). Copy the password below to join manually.",
            "无法自动加入 \(ssid)：\(error.localizedDescription)。可复制下方密码手动连接。"
        )
    }

    func exportLogsText() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        var lines: [String] = []
        lines.append("=== Luminol iOS Geotag Debug Dump ===")
        lines.append("Phase: \(phase.label) | BT: \(Self.btStateLabel(bluetoothState)) | CBState: \(peripheralStateLabel)")
        lines.append("Camera: \(savedCameraName ?? "-") (\(savedCameraID?.uuidString ?? "-")) | RSSI: \(lastRSSI.map { "\($0) dBm" } ?? "-")")
        lines.append("GATT: \(gattCharsReady) | Notify: \(isNotifySubscribed) | MaxWriteNR: \(maxWriteNoRespLen) B | FallbackScan: \(isFallbackScanActive)")
        lines.append("Reconnects: \(reconnectCount) | BG Restores: \(restoreCount) | LastDisc: \(lastDisconnectReason)")
        lines.append("GPS Auth: \(LocationSyncService.authLabel(locationAuth)) | Running: \(gpsRunning) | Filtered: \(gpsFilteredCount) (\(lastFilterReason))")
        lines.append("Last GPS Sync: \(lastFixSentAt.map { df.string(from: $0) } ?? "Never") (\(lastFixReason)) | Total: \(totalFixesSent)")
        lines.append("Last CLK Sync: \(lastClockSentAt.map { df.string(from: $0) } ?? "Never") | Total: \(totalClocksSent)")
        lines.append("Last Status RX: \(lastStatusRxAt.map { df.string(from: $0) } ?? "Never") cmd=\(lastStatusCmd)")
        if let st = cameraStatus {
            lines.append("CamStatus: v\(st.protoVersion) flags=0x\(String(format: "%02X", st.flags.rawValue)) age=\(st.fixAgeSeconds.map { "\($0)s" } ?? "nil") gpsRx=\(st.gpsRxCount) clkRx=\(st.clkSyncCount)")
        }
        if let ws = cameraWifiStatus {
            lines.append("WifiCtrl: probe=\(wifiProbeState.debugLabel) st=\(ws.state.rawValue) band=\(ws.bandGHz)G ch=\(ws.channel) ip=\(ws.ipAddress.isEmpty ? "-" : ws.ipAddress):\(ws.tcpPort) ssid=\(ws.ssid.isEmpty ? "-" : ws.ssid) fl=0x\(String(format: "%02X", ws.flags.rawValue)) err=\(ws.errCode.rawValue) seq=\(ws.lastSeq) lastAP=\(lastJoinedHotspotSSID ?? "-")")
        } else {
            lines.append("WifiCtrl: probe=\(wifiProbeState.debugLabel) (no status yet) lastAP=\(lastJoinedHotspotSSID ?? "-")")
        }
        lines.append("--- Logs (\(logs.count)) ---")
        for e in logs {
            lines.append("[\(df.string(from: e.timestamp))] \(e.message)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Internal Connection & Adaptive Sync Logic

    private func persistCamera(id: UUID, name: String) {
        bleSavedCameraID = id
        bleSavedCameraName = name
        UserDefaults.standard.set(id.uuidString, forKey: Self.kSavedCameraID)
        UserDefaults.standard.set(name, forKey: Self.kSavedCameraName)
        DispatchQueue.main.async {
            self.savedCameraID = id
            self.savedCameraName = name
        }
    }

    private func stopFallbackScanIfNeeded() {
        guard isFallbackScanning else { return }
        isFallbackScanning = false
        if !isManualScanning {
            centralManager.stopScan()
        }
        DispatchQueue.main.async { self.isFallbackScanActive = false }
    }

    private func startFallbackScan() {
        guard centralManager.state == .poweredOn, !isManualScanning else { return }
        isFallbackScanning = true
        centralManager.scanForPeripherals(
            withServices: [GeotagProtocol.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        DispatchQueue.main.async {
            self.isFallbackScanActive = true
            self.phase = .waitingForCamera
        }
        appendLog("CB cache miss -> fallback service scan active (7C4E0001)")
    }

    private func armPendingReconnect(allowFallbackScan: Bool = true, forceManual: Bool = false) {
        guard centralManager.state == .poweredOn else { return }
        guard let savedID = bleSavedCameraID else {
            stopFallbackScanIfNeeded()
            DispatchQueue.main.async {
                if !self.phase.isConnected && self.phase != .scanning {
                    self.phase = .unpaired
                }
            }
            return
        }
        guard bleAutoReconnect || forceManual else {
            stopFallbackScanIfNeeded()
            DispatchQueue.main.async {
                if !self.phase.isConnected && self.phase != .scanning {
                    self.phase = .disconnected
                }
            }
            return
        }
        if let p = activePeripheral, (p.state == .connected || p.state == .connecting) {
            publishPeripheralState(p)
            if p.state == .connecting {
                DispatchQueue.main.async { self.phase = .waitingForCamera }
            }
            return
        }

        if let connected = centralManager.retrieveConnectedPeripherals(withServices: [GeotagProtocol.serviceUUID]).first(where: { p in
            p.identifier == savedID || (bleSavedCameraName != nil && p.name == bleSavedCameraName)
        }) {
            stopFallbackScanIfNeeded()
            activePeripheral = connected
            connected.delegate = self
            publishPeripheralState(connected)
            DispatchQueue.main.async { self.phase = .waitingForCamera }
            // Per CoreBluetooth contract, always call connect() on this CBCentralManager instance
            // so didConnect fires, rotated UUIDs persist, and discoverServices cannot fail .notConnected.
            centralManager.connect(connected, options: nil)
            publishPeripheralState(connected)
            appendLog("Connecting OS-held BLE peripheral \(connected.name ?? savedID.uuidString)")
            return
        }

        if let peripheral = centralManager.retrievePeripherals(withIdentifiers: [savedID]).first {
            stopFallbackScanIfNeeded()
            activePeripheral = peripheral
            peripheral.delegate = self
            publishPeripheralState(peripheral)
            DispatchQueue.main.async { self.phase = forceManual ? .connecting : .waitingForCamera }
            // Pending zero-scan connect: bluetoothd waits indefinitely at ultra-low power
            // and wakes/relaunches the app in background the moment DC-S5 powers on.
            centralManager.connect(peripheral, options: nil)
            publishPeripheralState(peripheral)
            appendLog("Pending auto-reconnect armed for \(bleSavedCameraName ?? savedID.uuidString)")
        } else if allowFallbackScan {
            startFallbackScan()
        } else {
            DispatchQueue.main.async { self.phase = .waitingForCamera }
        }
    }

    private func connectPeripheral(_ peripheral: CBPeripheral) {
        stopFallbackScanIfNeeded()
        activePeripheral = peripheral
        peripheral.delegate = self
        DispatchQueue.main.async { self.phase = .connecting }
        centralManager.connect(peripheral, options: nil)
        publishPeripheralState(peripheral)
        appendLog("Connecting to \(peripheral.name ?? peripheral.identifier.uuidString)...")
    }

    private func handleNewLocation(_ loc: CLLocation) {
        DispatchQueue.main.async { self.lastLocation = loc }
        bleQueue.async { [weak self] in
            guard let self else { return }
            let mode = self.blePowerMode
            if self.suppressAutoPushUntilMove {
                if let ref = self.suppressRefLoc,
                   loc.distance(from: ref) < max(mode.distanceFilterMeters, 15.0) {
                    return
                }
                self.suppressAutoPushUntilMove = false
                self.suppressRefLoc = nil
                self.appendLog("Auto-push resumed after movement")
            }
            self.latestLocation = loc
            self.waitingForFixLogged = false
            guard let p = self.activePeripheral, p.state == .connected, self.gpsFixChar != nil else {
                return
            }
            let now = Date()
            let maxKeepalive = min(mode.keepaliveInterval, 180.0)

            if let prevDate = self.lastSentDate, let prevLoc = self.lastSentLocation {
                let dt = now.timeIntervalSince(prevDate)
                let dist = loc.distance(from: prevLoc)
                let improvedAcc = (loc.horizontalAccuracy + 8.0) < prevLoc.horizontalAccuracy

                // Throttle rapid movement updates, skip redundant stationary updates until keepalive.
                if dt < mode.minPushInterval && !improvedAcc {
                    return
                }
                if dist < mode.distanceFilterMeters && dt < maxKeepalive && !improvedAcc {
                    return
                }
            }
            self.needFixFallbackWork?.cancel()
            self.needFixFallbackWork = nil
            self.sendGPSFix(loc, reason: "move")
        }
    }

    private func sendGPSFix(_ loc: CLLocation, reason: String) {
        guard let p = activePeripheral, p.state == .connected, let ch = gpsFixChar else {
            appendLog("TX GPS skipped (\(reason)): link/char not ready")
            return
        }
        // Use current timestamp for stationary keepalive / NEED_FIX fallback so the camera
        // records a fresh sync time and keeps the status arrow green while keeping the exact coordinate.
        let useNow = (reason == "keepalive" || reason == "need_fix" || reason == "need_fix_fallback")
        let fixTime = useNow ? Date() : loc.timestamp
        let altMeters = (loc.verticalAccuracy >= 0) ? loc.altitude : 0.0
        guard let pkt = GeotagProtocol.encodeGPSFix(
            latitude: loc.coordinate.latitude,
            longitude: loc.coordinate.longitude,
            altitudeMeters: altMeters,
            timestamp: fixTime
        ) else {
            appendLog("TX GPS encode failed (\(reason))")
            return
        }

        let writeType: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse)
            ? .withoutResponse : .withResponse
        p.writeValue(pkt, for: ch, type: writeType)

        let now = Date()
        lastSentLocation = loc
        lastSentDate = now
        DispatchQueue.main.async {
            self.lastFixSentAt = now
            self.lastFixReason = reason
            self.totalFixesSent += 1
        }
        let latStr = String(format: "%.4f", loc.coordinate.latitude)
        let lonStr = String(format: "%.4f", loc.coordinate.longitude)
        let altStr = (loc.verticalAccuracy >= 0) ? "\(Int(loc.altitude.rounded()))m" : "--m"
        appendLog("TX GPS (\(reason)): \(latStr), \(lonStr) alt=\(altStr) ±\(Int(loc.horizontalAccuracy))m")
    }

    private func sendTimeSync(force: Bool, bypassAutoGate: Bool = false) {
        guard bleAutoClockSync || bypassAutoGate else { return }
        guard let p = activePeripheral, p.state == .connected, let ch = timeSyncChar else { return }
        let now = Date()
        if !force, let last = lastClockSyncDate, now.timeIntervalSince(last) < 3600 {
            return
        }
        let tz = TimeZone.autoupdatingCurrent
        guard let pkt = GeotagProtocol.encodeTimeSync(date: now, timeZone: tz) else { return }
        let writeType: CBCharacteristicWriteType = ch.properties.contains(.write)
            ? .withResponse : .withoutResponse
        p.writeValue(pkt, for: ch, type: writeType)
        lastClockSyncDate = now
        DispatchQueue.main.async {
            self.lastClockSentAt = now
            self.totalClocksSent += 1
        }
        let tzHours = Double(tz.secondsFromGMT(for: now)) / 3600.0
        appendLog(String(format: "TX Time: UTC%+.1f DST=%d", tzHours, tz.isDaylightSavingTime(for: now) ? 1 : 0))
    }

    private func startKeepaliveTimer() {
        stopKeepaliveTimer()
        let timer = DispatchSource.makeTimerSource(queue: bleQueue)
        timer.schedule(deadline: .now() + 15, repeating: 15, leeway: .seconds(3))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard let p = self.activePeripheral, p.state == .connected, self.gpsFixChar != nil else {
                return
            }
            let now = Date()
            if self.bleAutoClockSync, let lastClk = self.lastClockSyncDate, now.timeIntervalSince(lastClk) >= 4 * 3600 {
                self.sendTimeSync(force: true)
            }
            if self.suppressAutoPushUntilMove {
                return
            }
            // Guarantee at least one coordinate heartbeat every <= 3 minutes (180 s)
            // regardless of whether coordinates or loc.timestamp changed.
            let maxKeepalive = min(self.blePowerMode.keepaliveInterval, 180.0)
            if let last = self.lastSentDate, now.timeIntervalSince(last) < maxKeepalive {
                return
            }
            if let loc = self.latestLocation {
                self.sendGPSFix(loc, reason: "keepalive")
            } else if !self.waitingForFixLogged {
                self.waitingForFixLogged = true
                self.appendLog("Keepalive tick: waiting for first valid GPS fix")
            }
        }
        timer.resume()
        keepaliveTimer = timer
    }

    private func stopKeepaliveTimer() {
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
    }

    private func bindOrDiscoverServices(for peripheral: CBPeripheral) {
        if let svc = peripheral.services?.first(where: { $0.uuid == GeotagProtocol.serviceUUID }),
           let chars = svc.characteristics, !chars.isEmpty {
            var foundGps: CBCharacteristic?
            var foundClk: CBCharacteristic?
            var foundStat: CBCharacteristic?
            for ch in chars {
                switch ch.uuid {
                case GeotagProtocol.gpsFixCharUUID:    foundGps = ch
                case GeotagProtocol.timeSyncCharUUID:  foundClk = ch
                case GeotagProtocol.camStatusCharUUID: foundStat = ch
                default: break
                }
            }
            if foundGps != nil && foundClk != nil {
                gpsFixChar = foundGps
                timeSyncChar = foundClk
                camStatusChar = foundStat
                if let st = foundStat {
                    if st.properties.contains(.notify) && !st.isNotifying {
                        peripheral.setNotifyValue(true, for: st)
                    } else if st.isNotifying {
                        DispatchQueue.main.async { self.isNotifySubscribed = true }
                    }
                    if st.properties.contains(.read) {
                        peripheral.readValue(for: st)
                    }
                }
                updateCharFlags()
                appendLog("Restored cached GATT chars -> skipping full discovery")
                onServicesReady()
                return
            }
        }
        DispatchQueue.main.async { self.phase = .discovering }
        appendLog("Discovering GATT service 7C4E0001...")
        peripheral.discoverServices([GeotagProtocol.serviceUUID])
    }

    private func handleBluetoothDown(phase newPhase: ConnectionPhase) {
        stopKeepaliveTimer()
        stopFallbackScanIfNeeded()
        isManualScanning = false
        needFixFallbackWork?.cancel()
        needFixFallbackWork = nil
        activePeripheral = nil
        gpsFixChar = nil
        timeSyncChar = nil
        camStatusChar = nil
        servicesReadyForPeripheralID = nil
        latestLocation = nil
        lastSentLocation = nil
        lastSentDate = nil
        waitingForFixLogged = false
        updateCharFlags()
        DispatchQueue.main.async {
            self.locationService.stop()
            self.gpsRunning = false
            self.cameraStatus = nil
            self.isNotifySubscribed = false
            self.isFallbackScanActive = false
            self.peripheralStateLabel = "None"
            self.phase = newPhase
        }
    }

    private func onServicesReady() {
        guard let p = activePeripheral, p.state == .connected else { return }
        guard servicesReadyForPeripheralID != p.identifier else { return }
        servicesReadyForPeripheralID = p.identifier

        let mtuLen = p.maximumWriteValueLength(for: .withoutResponse)
        p.readRSSI()
        DispatchQueue.main.async {
            self.maxWriteNoRespLen = mtuLen
            self.phase = .connected
            self.connectedAt = Date()
            self.locationService.start()
            self.gpsRunning = self.locationService.isRunning
        }
        startKeepaliveTimer()

        // 1. Immediately sync RTC/Timezone on connect (once per connection).
        sendTimeSync(force: true)

        // 2. If iPhone already has a fresh cached fix (< 60 s) from this session, send immediately.
        if !suppressAutoPushUntilMove,
           let cached = latestLocation,
           abs(cached.timestamp.timeIntervalSinceNow) <= 60 {
            sendGPSFix(cached, reason: "cached")
        }

        // 3. Actively probe camera Wi-Fi control capability over BLE (bypasses iOS GATT cache!).
        probeCameraWifiCapability()
    }

    private func updateCharFlags() {
        let g = (gpsFixChar != nil) ? "G" : "-"
        let t = (timeSyncChar != nil) ? "T" : "-"
        let s = (camStatusChar != nil) ? "S" : "-"
        let w = (wifiCtrlChar != nil) ? "W" : "-"
        let str = "\(g)\(t)\(s)\(w)"
        DispatchQueue.main.async { self.gattCharsReady = str }
    }

    private func publishPeripheralState(_ p: CBPeripheral?) {
        let label: String
        switch p?.state {
        case .disconnected:  label = "Disconnected"
        case .connecting:    label = "Connecting"
        case .connected:     label = "Connected"
        case .disconnecting: label = "Disconnecting"
        case .none:          label = "None"
        @unknown default:    label = "Unknown"
        }
        DispatchQueue.main.async { self.peripheralStateLabel = label }
    }

    static func btStateLabel(_ st: CBManagerState) -> String {
        switch st {
        case .unknown:      return "Unknown"
        case .resetting:    return "Resetting"
        case .unsupported:  return "Unsupported"
        case .unauthorized: return "Unauthorized"
        case .poweredOff:   return "PoweredOff"
        case .poweredOn:    return "PoweredOn"
        @unknown default:   return "State(\(st.rawValue))"
        }
    }

    private func appendLog(_ msg: String) {
        DispatchQueue.main.async {
            self.logs.insert(SyncLogEntry(timestamp: Date(), message: msg), at: 0)
            if self.logs.count > 200 {
                self.logs.removeLast(self.logs.count - 200)
            }
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEGeotagManager: CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        DispatchQueue.main.async { self.restoreCount += 1 }
        if let scanSvcs = dict[CBCentralManagerRestoredStateScanServicesKey] as? [CBUUID],
           scanSvcs.contains(GeotagProtocol.serviceUUID) {
            isFallbackScanning = true
            DispatchQueue.main.async { self.isFallbackScanActive = true }
            appendLog("BG restore: active fallback scan restored")
        }
        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
           !peripherals.isEmpty {
            let matched = bleSavedCameraID.flatMap { id in peripherals.first(where: { $0.identifier == id }) }
                ?? (bleSavedCameraID == nil ? peripherals.first : nil)
            if let target = matched {
                activePeripheral = target
                target.delegate = self
                publishPeripheralState(target)
                let stStr: String
                switch target.state {
                case .connected:     stStr = "connected"
                case .connecting:    stStr = "connecting"
                case .disconnected:  stStr = "disconnected"
                case .disconnecting: stStr = "disconnecting"
                @unknown default:    stStr = "unknown"
                }
                appendLog("BG restore: \(target.name ?? target.identifier.uuidString) state=\(stStr) svcs=\(target.services?.count ?? 0)")
            } else {
                appendLog("BG restore: \(peripherals.count) unrelated peripheral(s) ignored")
            }
        } else {
            appendLog("BG restore: 0 peripherals in state dict")
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        DispatchQueue.main.async {
            self.bluetoothState = central.state
        }
        appendLog("BT state -> \(Self.btStateLabel(central.state))")
        switch central.state {
        case .poweredOn:
            if let p = activePeripheral, p.state == .connected {
                publishPeripheralState(p)
                bindOrDiscoverServices(for: p)
            } else {
                armPendingReconnect()
            }
        case .poweredOff:
            handleBluetoothDown(phase: .bluetoothUnavailable("Bluetooth is Off"))
        case .resetting:
            handleBluetoothDown(phase: .bluetoothUnavailable("Bluetooth Resetting"))
        case .unauthorized:
            handleBluetoothDown(phase: .bluetoothUnavailable("Bluetooth Permission Denied"))
        case .unsupported:
            handleBluetoothDown(phase: .bluetoothUnavailable("BLE Unsupported"))
        default:
            break
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name
            ?? "Luminol-S5"
        discoveredPeripherals[peripheral.identifier] = (peripheral, localName)

        // Auto-recover saved camera when fallback scan finds it (never match generic placeholder)
        if isFallbackScanning && bleAutoReconnect {
            let idMatch = (bleSavedCameraID == peripheral.identifier)
            let nameMatch = (bleSavedCameraName != nil && bleSavedCameraName != "Luminol-S5" && localName == bleSavedCameraName)
            if idMatch || nameMatch {
                appendLog("Fallback scan matched \(localName) (RSSI \(RSSI.intValue) dBm) -> connecting")
                persistCamera(id: peripheral.identifier, name: localName)
                connectPeripheral(peripheral)
                return
            }
        }

        let item = DiscoveredCamera(
            id: peripheral.identifier,
            name: localName,
            rssi: RSSI.intValue,
            lastSeen: Date()
        )
        DispatchQueue.main.async {
            if let idx = self.discoveredCameras.firstIndex(where: { $0.id == item.id }) {
                self.discoveredCameras[idx] = item
            } else {
                self.discoveredCameras.append(item)
            }
            self.discoveredCameras.sort { $0.rssi > $1.rssi }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        stopFallbackScanIfNeeded()
        activePeripheral = peripheral
        peripheral.delegate = self
        publishPeripheralState(peripheral)
        gpsFixChar = nil
        timeSyncChar = nil
        camStatusChar = nil
        servicesReadyForPeripheralID = nil
        wifiCtrlChar = nil
        wifiTruncReadKey = 0xFFFF
        failAllWifiWaitersLocked()
        updateCharFlags()
        lastSentDate = nil
        lastSentLocation = nil
        lastClockSyncDate = nil
        waitingForFixLogged = false
        suppressAutoPushUntilMove = false
        suppressRefLoc = nil
        needFixFallbackWork?.cancel()
        needFixFallbackWork = nil
        if let name = peripheral.name, !name.isEmpty {
            persistCamera(id: peripheral.identifier, name: name)
        }
        DispatchQueue.main.async {
            self.reconnectCount += 1
            self.isNotifySubscribed = false
        }
        appendLog("Connected to \(peripheral.name ?? "Luminol-S5") -> binding/discovering GATT...")
        bindOrDiscoverServices(for: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard activePeripheral == nil || peripheral.identifier == activePeripheral?.identifier else { return }
        publishPeripheralState(peripheral)
        let errStr = error?.localizedDescription ?? "unknown"
        appendLog("Connect failed: \(errStr)")
        DispatchQueue.main.async { self.lastDisconnectReason = "Fail: \(errStr)" }
        armPendingReconnect()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else {
            appendLog("Ignoring stale disconnect callback from \(peripheral.identifier.uuidString.prefix(8))")
            return
        }
        publishPeripheralState(peripheral)
        gpsFixChar = nil
        timeSyncChar = nil
        camStatusChar = nil
        servicesReadyForPeripheralID = nil
        wifiCtrlChar = nil
        wifiTruncReadKey = 0xFFFF
        failAllWifiWaitersLocked()
        latestLocation = nil
        lastSentLocation = nil
        lastSentDate = nil
        waitingForFixLogged = false
        suppressAutoPushUntilMove = false
        suppressRefLoc = nil
        updateCharFlags()
        stopKeepaliveTimer()
        needFixFallbackWork?.cancel()
        needFixFallbackWork = nil
        let shouldReconn = bleAutoReconnect
        let hasSaved = (bleSavedCameraID != nil)
        let errDesc: String
        if let err = error as NSError? {
            errDesc = "\(err.domain)#\(err.code): \(err.localizedDescription)"
        } else {
            errDesc = "Clean disconnect"
        }
        DispatchQueue.main.async {
            self.wifiWorkflowTask?.cancel()
            self.wifiWorkflowTask = nil
            self.wifiProbeTask?.cancel()
            self.wifiProbeTask = nil
            self.wifiWorkflowGen &+= 1
            // Immediately power off iPhone GPS when camera turns off / disconnects -> 0% GPS drain!
            self.locationService.stop()
            self.gpsRunning = false
            self.cameraStatus = nil
            self.cameraSupportsWifiControl = false
            self.wifiProbeState = .disconnected
            self.cameraWifiStatus = nil
            self.autoRejoinAttemptedSSID = nil
            if !GalleryStore.shared.connectionState.isConnected {
                if let ssid = self.lastJoinedHotspotSSID, !ssid.isEmpty {
                    NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
                }
                self.lastJoinedHotspotSSID = nil
            }
            self.wifiJoinPhase = .idle
            self.isNotifySubscribed = false
            self.disconnectedAt = Date()
            self.lastDisconnectReason = errDesc
            self.phase = hasSaved ? (shouldReconn ? .waitingForCamera : .disconnected) : .unpaired
            GalleryStore.shared.handleCameraBLEDisconnected()
        }
        appendLog("Disconnected (\(errDesc)) -> GPS stopped")
        armPendingReconnect()
    }
}

// MARK: - CBPeripheralDelegate

extension BLEGeotagManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier, error == nil else { return }
        let val = RSSI.intValue
        DispatchQueue.main.async { self.lastRSSI = val }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        if let error {
            appendLog("Service discovery error: \(error.localizedDescription) -> reconnecting")
            centralManager.cancelPeripheralConnection(peripheral)
            armPendingReconnect()
            return
        }
        guard let svc = peripheral.services?.first(where: { $0.uuid == GeotagProtocol.serviceUUID }) else {
            appendLog("Luminol Geotag service 7C4E0001 NOT found (count=\(peripheral.services?.count ?? 0)) -> disconnecting")
            centralManager.cancelPeripheralConnection(peripheral)
            armPendingReconnect()
            return
        }
        appendLog("Service 7C4E0001 found -> discovering 4 chars")
        peripheral.discoverCharacteristics(
            [
                GeotagProtocol.gpsFixCharUUID,
                GeotagProtocol.timeSyncCharUUID,
                GeotagProtocol.camStatusCharUUID,
                GeotagProtocol.wifiCtrlCharUUID
            ],
            for: svc
        )
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        if let error {
            appendLog("Char discovery error: \(error.localizedDescription) -> reconnecting")
            centralManager.cancelPeripheralConnection(peripheral)
            armPendingReconnect()
            return
        }
        for ch in service.characteristics ?? [] {
            switch ch.uuid {
            case GeotagProtocol.gpsFixCharUUID:
                gpsFixChar = ch
            case GeotagProtocol.timeSyncCharUUID:
                timeSyncChar = ch
            case GeotagProtocol.camStatusCharUUID:
                camStatusChar = ch
                if ch.properties.contains(.notify) {
                    peripheral.setNotifyValue(true, for: ch)
                }
                if ch.properties.contains(.read) {
                    peripheral.readValue(for: ch)
                }
            case GeotagProtocol.wifiCtrlCharUUID:
                wifiCtrlChar = ch
                if ch.properties.contains(.notify) {
                    peripheral.setNotifyValue(true, for: ch)
                }
                if ch.properties.contains(.read) {
                    peripheral.readValue(for: ch)
                }
            default:
                break
            }
        }
        let hasWifi = (wifiCtrlChar != nil)
        DispatchQueue.main.async {
            self.cameraSupportsWifiControl = hasWifi
        }
        updateCharFlags()
        appendLog("Chars ready: GPS=\(gpsFixChar != nil) CLK=\(timeSyncChar != nil) STAT=\(camStatusChar != nil) WIFI=\(hasWifi)")
        if gpsFixChar != nil && timeSyncChar != nil {
            onServicesReady()
        } else {
            appendLog("Missing required GATT chars -> disconnecting to retry")
            centralManager.cancelPeripheralConnection(peripheral)
            armPendingReconnect()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        if let error {
            appendLog("Notify subscribe error: \(error.localizedDescription)")
            return
        }
        if characteristic.uuid == GeotagProtocol.camStatusCharUUID {
            let sub = characteristic.isNotifying
            DispatchQueue.main.async { self.isNotifySubscribed = sub }
            appendLog("CAM_STATUS notify -> \(sub ? "ON" : "OFF")")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        if let error {
            appendLog("Write error (\(characteristic.uuid.uuidString.prefix(8))): \(error.localizedDescription)")
        }
    }

    private func handleDecodedWifiStatus(
        _ wifiSt: GeotagProtocol.CameraWifiStatus,
        viaTunnel: Bool,
        rawByteCount: Int,
        peripheral: CBPeripheral,
        characteristic: CBCharacteristic
    ) {
        if wifiSt.isTruncated {
            let key = (UInt16(wifiSt.lastSeq) << 8) | UInt16(wifiSt.state.rawValue)
            if wifiTruncReadKey != key && !viaTunnel && characteristic.properties.contains(.read) {
                wifiTruncReadKey = key
                appendLog("RX WIFI_CTRL truncated (\(rawByteCount)B) -> issuing full Read")
                peripheral.readValue(for: characteristic)
                return
            }
            appendLog("RX WIFI_CTRL still truncated (\(rawByteCount)B, viaTunnel=\(viaTunnel)) -> dropping corrupted credentials")
            return
        } else {
            wifiTruncReadKey = 0xFFFF
        }
        let xport = viaTunnel ? "tunnel" : "7C4E0005"
        DispatchQueue.main.async {
            self.cameraSupportsWifiControl = true
            self.wifiProbeState = .confirmed(transport: xport)
            let store = GalleryStore.shared
            let isGalleryConnecting: Bool
            if case .connecting = store.connectionState { isGalleryConnecting = true } else { isGalleryConnecting = false }
            let willAutoRejoinAP = (
                !self.wifiJoinPhase.isBusy &&
                wifiSt.state == .apReady &&
                !store.connectionState.isConnected && !isGalleryConnecting &&
                !store.isUserManuallyDisconnected &&
                !GalleryClient.isAnyIPv4InCameraAPSubnet(GalleryClient.currentWifiIPv4s()) &&
                UIApplication.shared.applicationState == .active &&
                !wifiSt.ssid.isEmpty && !wifiSt.psk.isEmpty &&
                wifiSt.flags.contains(.galiosLoaded) &&
                wifiSt.flags.contains(.galiosRunning) &&
                self.autoRejoinAttemptedSSID != wifiSt.ssid
            )
            let shouldRedact = !willAutoRejoinAP && (store.connectionState.isConnected || self.wifiJoinPhase == .idle)
            self.cameraWifiStatus = (shouldRedact && !wifiSt.psk.isEmpty) ? wifiSt.withRedactedPSK : wifiSt

            guard !self.wifiJoinPhase.isBusy else { return }
            switch wifiSt.state {
            case .off:
                self.autoRejoinAttemptedSSID = nil
                if let h = store.connectedHost, GalleryStore.isCameraAPHost(h) {
                    store.disconnect(userInitiated: false)
                }
                if let ssid = self.lastJoinedHotspotSSID, !ssid.isEmpty {
                    NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
                    self.lastJoinedHotspotSSID = nil
                }
            case .staReady:
                if let h = store.connectedHost, GalleryStore.isCameraAPHost(h) {
                    store.disconnect(userInitiated: false)
                }
                if let ssid = self.lastJoinedHotspotSSID, !ssid.isEmpty {
                    NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
                    self.lastJoinedHotspotSSID = nil
                }
                if !wifiSt.ipAddress.isEmpty,
                   wifiSt.flags.contains(.galiosLoaded),
                   wifiSt.flags.contains(.galiosRunning) {
                    let port = wifiSt.tcpPort != 0 ? wifiSt.tcpPort : GalleryProtocol.defaultTCPPort
                    store.autoConnectIfReachable(host: wifiSt.ipAddress, port: port, isCameraAP: false)
                }
            case .apReady:
                let host = wifiSt.ipAddress.isEmpty ? GalleryProtocol.defaultAPHost : wifiSt.ipAddress
                let port = wifiSt.tcpPort != 0 ? wifiSt.tcpPort : GalleryProtocol.defaultTCPPort
                if !store.connectionState.isConnected && !isGalleryConnecting && !store.isUserManuallyDisconnected {
                    if GalleryClient.isAnyIPv4InCameraAPSubnet(GalleryClient.currentWifiIPv4s()) {
                        store.autoConnectIfReachable(host: host, port: port, isCameraAP: true)
                    } else if willAutoRejoinAP {
                        self.autoRejoinAttemptedSSID = wifiSt.ssid
                        self.startRejoinExistingHotspot(status: wifiSt)
                    }
                }
            case .starting, .error:
                break
            }
        }
        let stName: String
        switch wifiSt.state {
        case .off:      stName = "OFF"
        case .starting: stName = "STARTING"
        case .apReady:  stName = "AP_READY"
        case .staReady: stName = "STA_READY"
        case .error:    stName = "ERROR"
        }
        appendLog("RX WIFI_CTRL[\(xport)] \(stName) band=\(wifiSt.bandGHz)G ch=\(wifiSt.channel) ip=\(wifiSt.ipAddress.isEmpty ? "-" : wifiSt.ipAddress) ssid=\(wifiSt.ssid.isEmpty ? "-" : wifiSt.ssid) psk=\(wifiSt.psk.count)B seq=\(wifiSt.lastSeq)")
        notifyWifiWaitersLocked(wifiSt)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        if let error {
            appendLog("Char RX error (\(characteristic.uuid.uuidString.prefix(8))): \(error.localizedDescription)")
            return
        }
        if characteristic.uuid == GeotagProtocol.wifiCtrlCharUUID {
            guard let data = characteristic.value,
                  let wifiSt = GeotagProtocol.decodeWifiStatus(data) else { return }
            handleDecodedWifiStatus(wifiSt, viaTunnel: false, rawByteCount: data.count, peripheral: peripheral, characteristic: characteristic)
            return
        }
        if characteristic.uuid == GeotagProtocol.camStatusCharUUID,
           let data = characteristic.value,
           let tunneled = GeotagProtocol.decodeTunneledWifiStatus(data) {
            handleDecodedWifiStatus(tunneled, viaTunnel: true, rawByteCount: data.count, peripheral: peripheral, characteristic: characteristic)
            return
        }
        guard characteristic.uuid == GeotagProtocol.camStatusCharUUID,
              let data = characteristic.value,
              let status = GeotagProtocol.decodeCameraStatus(data) else { return }

        let cmdName: String
        switch status.command {
        case .info:     cmdName = "INFO"
        case .needFix:  cmdName = "NEED_FIX"
        case .needTime: cmdName = "NEED_TIME"
        case .timeAck:  cmdName = "TIME_ACK"
        }

        let rxNow = Date()
        DispatchQueue.main.async {
            self.cameraStatus = status
            self.lastStatusRxAt = rxNow
            self.lastStatusCmd = cmdName
        }

        let ageStr = status.fixAgeSeconds.map { "\($0)s" } ?? "none"
        let lpStr = status.flags.contains(.lowPowerActive) ? "LP=1" : "LP=0"
        appendLog("RX Status cmd=\(cmdName) fix=\(status.flags.contains(.hasFix) ? 1 : 0) \(lpStr) age=\(ageStr) gps=\(status.gpsRxCount) clk=\(status.clkSyncCount)")

        // Handle camera demand-pull notifications (works even when app was suspended in background!)
        switch status.command {
        case .needFix:
            guard !suppressAutoPushUntilMove else { return }
            if let loc = latestLocation,
               abs(loc.timestamp.timeIntervalSinceNow) <= 30 {
                sendGPSFix(loc, reason: "need_fix")
            } else {
                DispatchQueue.main.async { self.locationService.requestImmediateFix() }
                // Indoor / stationary safety net: if no new GPS sample arrives within 5 s,
                // resend this session's last known coordinate with fresh timestamp.
                needFixFallbackWork?.cancel()
                let fallback = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    guard !self.suppressAutoPushUntilMove else { return }
                    guard let p = self.activePeripheral, p.state == .connected else { return }
                    if let last = self.lastSentDate, Date().timeIntervalSince(last) < 10 {
                        return // Fresh fix already sent during the 5 s window
                    }
                    if let loc = self.latestLocation {
                        self.sendGPSFix(loc, reason: "need_fix_fallback")
                    } else {
                        self.appendLog("NEED_FIX fallback skipped: no cached GPS fix yet")
                    }
                }
                needFixFallbackWork = fallback
                bleQueue.asyncAfter(deadline: .now() + 5, execute: fallback)
            }
        case .needTime:
            sendTimeSync(force: true)
        case .timeAck:
            break
        case .info:
            break
        }
    }
}
