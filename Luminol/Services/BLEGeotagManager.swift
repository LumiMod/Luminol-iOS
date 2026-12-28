import Foundation
import CoreBluetooth
import CoreLocation
import Combine
import NetworkExtension
import Synchronization
import UIKit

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
/// 1. Runs CoreBluetooth on `.main` to avoid dual-state shadow properties and queue hops.
/// 2. `CBCentralManagerOptionRestoreIdentifierKey` enables CoreBluetooth State Preservation
///    and Restoration so `bluetoothd` wakes or relaunches this app when the camera boots.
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
            appendLog("Power mode -> \(powerMode.title) (\(powerMode.subtitle))")
        }
    }

    @Published var autoClockSync: Bool {
        didSet {
            UserDefaults.standard.set(autoClockSync, forKey: Self.kAutoClockSync)
            appendLog("Auto clock sync -> \(autoClockSync ? "ON" : "OFF")")
        }
    }

    @Published var autoReconnect: Bool {
        didSet {
            UserDefaults.standard.set(autoReconnect, forKey: Self.kAutoReconnect)
            if autoReconnect {
                armPendingReconnect()
            } else {
                stopFallbackScanIfNeeded()
                let hasSaved = (savedCameraID != nil)
                if let p = activePeripheral, p.state != .connected {
                    centralManager.cancelPeripheralConnection(p)
                    publishPeripheralState(p)
                    phase = hasSaved ? .disconnected : .unpaired
                } else if activePeripheral == nil && !phase.isConnected && phase != .scanning {
                    phase = hasSaved ? .disconnected : .unpaired
                }
            }
            appendLog("Auto reconnect -> \(autoReconnect ? "ON" : "OFF")")
        }
    }

    @Published var debugMode: Bool {
        didSet { UserDefaults.standard.set(debugMode, forKey: Self.kDebugMode) }
    }

    @Published var appLanguage: AppLanguage {
        didSet { UserDefaults.standard.set(appLanguage.rawValue, forKey: Self.kAppLanguage) }
    }

    @Published var prefer5GHzHotspot: Bool {
        didSet { UserDefaults.standard.set(prefer5GHzHotspot, forKey: Self.kPrefer5GHzHotspot) }
    }

    var preferredHotspotBand: Int { prefer5GHzHotspot ? 5 : 2 }

    // Live Sync & Telemetry State
    @Published private(set) var cameraStatus: GeotagProtocol.CameraStatus?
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

    // Rich Diagnostics State
    @Published private(set) var connectedAt: Date?
    @Published private(set) var disconnectedAt: Date?
    @Published private(set) var lastDisconnectReason: String = "-"
    @Published private(set) var peripheralStateLabel: String = "None"
    @Published private(set) var lastRSSI: Int?
    @Published private(set) var isFallbackScanActive: Bool = false
    @Published private(set) var isNotifySubscribed: Bool = false
    @Published private(set) var maxWriteNoRespLen: Int = 0
    @Published private(set) var gattCharsReady: String = "----"
    @Published private(set) var reconnectCount: Int = 0
    @Published private(set) var restoreCount: Int = 0
    @Published private(set) var gpsRunning: Bool = false
    @Published private(set) var lastRawAccuracy: Double?
    @Published private(set) var lastRawAt: Date?
    @Published private(set) var gpsFilteredCount: Int = 0
    @Published private(set) var lastFilterReason: String = "-"

    // MARK: - Private BLE / Location State

    private var centralManager: CBCentralManager!
    private let locationService = LocationSyncService()

    private var activePeripheral: CBPeripheral?
    private var discoveredPeripherals: [UUID: (peripheral: CBPeripheral, name: String)] = [:]
    private var gpsFixChar: CBCharacteristic?
    private var timeSyncChar: CBCharacteristic?
    private var camStatusChar: CBCharacteristic?
    private var servicesReadyForPeripheralID: UUID?
    private var wifiCtrlChar: CBCharacteristic?
    private var authChar: CBCharacteristic?
    private var isBLEAuthed: Bool = false
    private var bleAuthPromptInFlight: Bool = false
    private var bleAuthUserCancelled: Bool = false
    private var bleAuthLockedUntil: Date?
    private var bleAuthLockoutWork: DispatchWorkItem?
    private var latestAuthNonce: Data?
    private var authProofInFlightNonce: Data?
    private var stagedKAuth: Data?
    private var pendingKAuth: Data?
    private var authTask: Task<Void, Never>?
    private var wifiCmdSeq: UInt8 = 0
    private var wifiTruncReadKey: UInt16 = 0xFFFF
    private var wifiWaiters: [UUID: (predicate: (GeotagProtocol.CameraWifiStatus) -> Bool, resume: (GeotagProtocol.CameraWifiStatus?) -> Void)] = [:]
    private var wifiWorkflowTask: Task<Void, Never>?
    private var wifiWorkflowGen: UInt64 = 0
    private var autoRejoinAttemptedSSID: String?

    private var latestLocation: CLLocation?
    private var isFallbackScanning: Bool = false
    private var isManualScanning: Bool = false
    private var suppressAutoPushUntilMove: Bool = false
    private var suppressRefLoc: CLLocation?
    private var waitingForFixLogged: Bool = false

    private var lastSentLocation: CLLocation?
    private var lastSentDate: Date?
    private var lastClockSyncDate: Date?
    private var keepaliveTimer: Timer?
    private var needFixFallbackWork: DispatchWorkItem?
    private var tzObserver: NSObjectProtocol?

    private override init() {
        let ud = UserDefaults.standard
        self.powerMode = ud.string(forKey: Self.kPowerMode).flatMap(SyncPowerMode.init(rawValue:)) ?? .eco
        self.autoClockSync = ud.object(forKey: Self.kAutoClockSync) as? Bool ?? true
        self.autoReconnect = ud.object(forKey: Self.kAutoReconnect) as? Bool ?? true
        self.debugMode = ud.object(forKey: Self.kDebugMode) as? Bool ?? false
        self.appLanguage = ud.string(forKey: Self.kAppLanguage).flatMap(AppLanguage.init(rawValue:)) ?? .system
        self.prefer5GHzHotspot = ud.object(forKey: Self.kPrefer5GHzHotspot) as? Bool ?? true

        if let idStr = ud.string(forKey: Self.kSavedCameraID), let uuid = UUID(uuidString: idStr) {
            self.savedCameraID = uuid
            self.savedCameraName = ud.string(forKey: Self.kSavedCameraName) ?? "Luminol-S5"
        }

        super.init()

        locationService.applyMode(powerMode)
        locationAuth = locationService.authorizationStatus
        needsLocationSettings = locationService.needsManualSettingsUpgrade
        isReducedAccuracy = locationService.isReducedAccuracy

        locationService.onAuthorizationChange = { [weak self] status in
            guard let self else { return }
            self.locationAuth = status
            self.needsLocationSettings = self.locationService.needsManualSettingsUpgrade
            self.isReducedAccuracy = self.locationService.isReducedAccuracy
            if self.phase.isConnected && (status == .authorizedAlways || status == .authorizedWhenInUse) {
                self.locationService.start()
                self.gpsRunning = self.locationService.isRunning
            }
        }
        locationService.onLocationUpdate = { [weak self] loc in
            self?.handleNewLocation(loc)
        }
        locationService.onRawSample = { [weak self] loc, accepted, reason in
            guard let self else { return }
            self.lastRawAccuracy = loc.horizontalAccuracy
            self.lastRawAt = loc.timestamp
            self.gpsFilteredCount = self.locationService.filteredCount
            if !accepted {
                self.lastFilterReason = reason
                self.appendLog("GPS drop (\(reason))")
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
            self.sendTimeSync(force: true)
        }

        centralManager = CBCentralManager(
            delegate: self,
            queue: .main,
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
        needsLocationSettings = locationService.needsManualSettingsUpgrade
        isReducedAccuracy = locationService.isReducedAccuracy
    }

    func openLocationSettings() {
        locationService.openAppSettings()
    }

    func startScan() {
        guard centralManager.state == .poweredOn else {
            appendLog("Scan skipped: BT state=\(Self.btStateLabel(centralManager.state))")
            return
        }
        let alreadyConnected = (activePeripheral?.state == .connected && gpsFixChar != nil)
        isManualScanning = true
        isFallbackScanning = false
        isFallbackScanActive = false
        discoveredCameras.removeAll()
        discoveredPeripherals.removeAll()
        if !alreadyConnected {
            phase = .scanning
        }
        centralManager.scanForPeripherals(
            withServices: [GeotagProtocol.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        appendLog("Manual scan started (svc=7C4E0001...)")
    }

    func stopScan() {
        isManualScanning = false
        if !isFallbackScanning && centralManager.state == .poweredOn {
            centralManager.stopScan()
        }
        let connectedReady = (activePeripheral?.state == .connected && gpsFixChar != nil)
        if connectedReady {
            phase = .connected
        } else if phase == .scanning {
            if savedCameraID != nil {
                phase = autoReconnect ? .waitingForCamera : .disconnected
            } else {
                phase = .unpaired
            }
        }
    }

    func selectAndConnect(cameraID: UUID) {
        isManualScanning = false
        isFallbackScanning = false
        isFallbackScanActive = false
        if centralManager.state == .poweredOn {
            centralManager.stopScan()
        }
        let cachedEntry = discoveredPeripherals[cameraID]
        guard let peripheral = cachedEntry?.peripheral
                ?? centralManager.retrievePeripherals(withIdentifiers: [cameraID]).first else {
            appendLog("Camera not found in CoreBluetooth cache")
            return
        }
        bleAuthUserCancelled = false
        if let old = activePeripheral, old.identifier != peripheral.identifier {
            stopKeepaliveTimer()
            needFixFallbackWork?.cancel()
            needFixFallbackWork = nil
            clearGattState()
            latestLocation = nil
            lastSentLocation = nil
            lastSentDate = nil
            centralManager.cancelPeripheralConnection(old)
        }
        let name = cachedEntry?.name ?? peripheral.name ?? discoveredCameras.first(where: { $0.id == cameraID })?.name ?? "Luminol-S5"
        persistCamera(id: peripheral.identifier, name: name)
        connectPeripheral(peripheral)
    }

    func reconnectSavedCamera() {
        appendLog("Manual reconnect requested")
        bleAuthUserCancelled = false
        if let p = activePeripheral, p.state == .connecting {
            centralManager.cancelPeripheralConnection(p)
            activePeripheral = nil
        }
        armPendingReconnect(allowFallbackScan: true, forceManual: true)
    }

    func forgetCamera() {
        let oldName = savedCameraName
        let oldSSID = lastJoinedHotspotSSID
        isManualScanning = false
        isFallbackScanning = false
        if centralManager.state == .poweredOn {
            centralManager.stopScan()
        }
        if let p = activePeripheral {
            centralManager.cancelPeripheralConnection(p)
        }
        activePeripheral = nil
        clearGattState()
        MainActor.assumeIsolated { CameraAuthStore.shared.cancelPendingPrompt(channel: .ble) }
        authTask?.cancel()
        authTask = nil
        bleAuthPromptInFlight = false
        if let oldSSID, !oldSSID.isEmpty {
            NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: oldSSID)
        }
        latestLocation = nil
        lastSentLocation = nil
        lastSentDate = nil
        lastClockSyncDate = nil
        suppressAutoPushUntilMove = false
        suppressRefLoc = nil
        waitingForFixLogged = false
        stopKeepaliveTimer()
        needFixFallbackWork?.cancel()
        needFixFallbackWork = nil
        wifiWorkflowTask?.cancel()
        wifiWorkflowTask = nil
        wifiWorkflowGen &+= 1
        locationService.stop()
        gpsRunning = false
        savedCameraID = nil
        savedCameraName = nil
        cameraStatus = nil
        lastLocation = nil
        lastFixSentAt = nil
        lastFixReason = "-"
        lastClockSentAt = nil
        lastStatusRxAt = nil
        lastStatusCmd = "-"
        lastRSSI = nil
        connectedAt = nil
        disconnectedAt = nil
        lastDisconnectReason = "-"
        totalFixesSent = 0
        totalClocksSent = 0
        cameraWifiStatus = nil
        lastJoinedHotspotSSID = nil
        autoRejoinAttemptedSSID = nil
        wifiJoinPhase = .idle
        isFallbackScanActive = false
        isNotifySubscribed = false
        peripheralStateLabel = "None"
        phase = .unpaired
        UserDefaults.standard.removeObject(forKey: Self.kSavedCameraID)
        UserDefaults.standard.removeObject(forKey: Self.kSavedCameraName)
        // Always wipe K_auth (including "__last__") using the captured camera name.
        CameraAuthStore.shared.clearKAuth(for: oldName)
        stagedKAuth = nil
        bleAuthUserCancelled = false
        bleAuthLockedUntil = nil
        bleAuthLockoutWork?.cancel()
        bleAuthLockoutWork = nil
        appendLog("Forgot saved camera")
    }

    func syncNow() {
        suppressAutoPushUntilMove = false
        suppressRefLoc = nil
        if let p = activePeripheral, p.state == .connected {
            p.readRSSI()
        }
        sendTimeSync(force: true, bypassAutoGate: true)
        if let loc = latestLocation, abs(loc.timestamp.timeIntervalSinceNow) <= 60 {
            sendGPSFix(loc, reason: "manual")
        } else {
            locationService.requestImmediateFix()
            appendLog("Manual sync: nudged GPS for fresh fix...")
        }
        if let p = activePeripheral, let stChar = camStatusChar {
            p.readValue(for: stChar)
        }
    }

    func clearCameraFix() {
        guard let p = activePeripheral, let ch = gpsFixChar else { return }
        suppressRefLoc = latestLocation
        suppressAutoPushUntilMove = true
        latestLocation = nil
        lastSentLocation = nil
        lastSentDate = nil
        needFixFallbackWork?.cancel()
        needFixFallbackWork = nil

        let pkt = GeotagProtocol.encodeGPSClear()
        let writeType: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse)
            ? .withoutResponse : .withResponse
        p.writeValue(pkt, for: ch, type: writeType)
        appendLog("TX clear-fix ('V') type=\(writeType == .withoutResponse ? "NR" : "RSP") (auto-push paused until movement/manual sync)")
        if let stChar = camStatusChar, !stChar.isNotifying {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self, weak p] in
                guard let self, let p, p.identifier == self.activePeripheral?.identifier,
                      p.state == .connected, let ch = self.camStatusChar else { return }
                p.readValue(for: ch)
            }
        }
    }

    func clearLogs() {
        logs.removeAll()
    }

    // MARK: - BLE Remote Wi-Fi Control & Auto-Join

    private func writeWifiCommand(
        op: GeotagProtocol.WifiControlOp,
        flags: GeotagProtocol.WifiControlCmdFlags,
        seqOverride: UInt8? = nil
    ) -> UInt8? {
        guard isBLEAuthed, let p = activePeripheral, p.state == .connected, let ch = wifiCtrlChar else {
            return nil
        }
        let seq: UInt8
        if let fixed = seqOverride {
            seq = fixed
        } else {
            wifiCmdSeq &+= 1
            if wifiCmdSeq == 0 { wifiCmdSeq = 1 }
            seq = wifiCmdSeq
            wifiTruncReadKey = 0xFFFF
        }
        let pkt = GeotagProtocol.encodeWifiCommand(op: op, flags: flags, seq: seq)
        let writeType: CBCharacteristicWriteType = ch.properties.contains(.write)
            ? .withResponse : .withoutResponse
        p.writeValue(pkt, for: ch, type: writeType)
        appendLog("TX WIFI_CTRL op=\(op.rawValue) flags=0x\(String(format: "%02X", flags.rawValue)) seq=\(seq)")
        return seq
    }

    /// Called by `GalleryStore` when app returns to foreground.
    func handleAppWillEnterForeground() {
        if let p = activePeripheral, p.state == .connected {
            p.readRSSI()
            if isBLEAuthed {
                if let wc = wifiCtrlChar {
                    p.readValue(for: wc)
                }
            } else if let nonce = latestAuthNonce, !bleAuthUserCancelled,
                      !(bleAuthLockedUntil.map { $0 > Date() } ?? false) {
                promptAndSendBLEAuth(serverNonce: nonce, reason: .initial)
            }
        } else if centralManager.state == .poweredOn,
                  autoReconnect,
                  savedCameraID != nil,
                  !(bleAuthLockedUntil.map { $0 > Date() } ?? false),
                  activePeripheral?.state != .connecting {
            armPendingReconnect(allowFallbackScan: true)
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

    /// Clear any stale failure banner & scrub cached AP PSK once the album connects.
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

    /// One-tap remote flow (optionally reusing an already-active hotspot on the target band):
    /// 1. Send BLE `WIFI_CTRL` command to power on camera 5 GHz (or 2.4 GHz) AP + Wireless Album.
    /// 2. Wait for camera `AP_READY` (with unique per-camera SSID + PSK) or `STA_READY`.
    /// 3. Automatically join camera Wi-Fi via `NEHotspotConfigurationManager` (`joinOnce = true`).
    /// 4. Auto-connect `GalleryStore` to the camera's TCP album endpoint.
    @MainActor
    func enableCameraWifiAndConnect(band: Int? = nil, reuseExisting: Bool = false) {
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

        if !reuseExisting,
           let cur = cameraWifiStatus, cur.state == .apReady, Int(cur.bandGHz) != targetBand,
           GalleryStore.shared.connectionState != .disconnected {
            GalleryStore.shared.disconnect(userInitiated: false)
        }

        wifiWorkflowTask?.cancel()
        wifiWorkflowGen &+= 1
        let gen = wifiWorkflowGen
        wifiJoinPhase = .requestingCamera(bandGHz: targetBand)
        wifiWorkflowTask = Task { [weak self] in
            guard let self else { return }
            if reuseExisting {
                let res = await self.sendAndWaitForWifiStatus(
                    op: .query,
                    flags: [],
                    timeoutSeconds: 4.0,
                    pollDelays: [1.5]
                ) { st, seq in
                    st.lastSeq == seq
                }
                guard !Task.isCancelled else { return }
                if case .received(let st) = res,
                   st.state == .apReady,
                   (band == nil || Int(st.bandGHz) == targetBand),
                   !st.ssid.isEmpty,
                   !st.psk.isEmpty {
                    await self.continueEnableCameraWifiFlow(
                        status: st,
                        gen: gen,
                        lang: lang,
                        skipHotspotIfOnSubnet: (band == nil)
                    )
                    return
                }
                await MainActor.run {
                    if let cur = self.cameraWifiStatus, cur.state == .apReady,
                       band != nil, Int(cur.bandGHz) != targetBand,
                       GalleryStore.shared.connectionState != .disconnected {
                        GalleryStore.shared.disconnect(userInitiated: false)
                    }
                }
            }
            await self.runEnableCameraWifiFlow(band: targetBand, gen: gen, lang: lang)
        }
    }

    /// Disconnect gallery, power off camera Wi-Fi/AP over BLE, and drop temporary iOS hotspot config.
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
        case .timedOut:
            await MainActor.run {
                guard self.wifiWorkflowGen == gen else { return }
                self.wifiJoinPhase = .failed(lang.t(
                    "Camera Wi-Fi startup timed out. Make sure s5netd is installed and try again.",
                    "相机 Wi-Fi 启动超时，请确认已部署核心网络组件后重试。"
                ))
            }
        case .received(let st):
            await continueEnableCameraWifiFlow(status: st, gen: gen, lang: lang)
        }
    }

    private func continueEnableCameraWifiFlow(
        status st: GeotagProtocol.CameraWifiStatus,
        gen: UInt64,
        lang: AppLanguage,
        skipHotspotIfOnSubnet: Bool = false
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

        let alreadyOnAPSubnet = GalleryClient.isAnyIPv4InCameraAPSubnet(GalleryClient.currentWifiIPv4s())
        let needsHotspotJoin = (st.state == .apReady) && !(skipHotspotIfOnSubnet && alreadyOnAPSubnet)
        if needsHotspotJoin {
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

            let (prevSSID, needDisconnect) = await MainActor.run { () -> (String?, Bool) in
                (self.lastJoinedHotspotSSID, GalleryStore.shared.connectionState != .disconnected)
            }
            if needDisconnect {
                await GalleryStore.shared.disconnectAndWait(userInitiated: false)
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

        if st.state == .apReady {
            // Wait for DHCP lease (192.168.54.x) instead of firing TCP SYN into a blind 800ms sleep.
            let dhcpDeadline = CFAbsoluteTimeGetCurrent() + 6.0
            while !Task.isCancelled && !GalleryClient.isAnyIPv4InCameraAPSubnet(GalleryClient.currentWifiIPv4s()) {
                if CFAbsoluteTimeGetCurrent() >= dhcpDeadline { break }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            if !GalleryClient.isAnyIPv4InCameraAPSubnet(GalleryClient.currentWifiIPv4s()) {
                appendLog("DHCP lease wait timed out for AP \(st.ssid) (proceeding to TCP connect)")
            }
        }
        guard !Task.isCancelled else { return }

        var connected = false
        for attempt in 1...4 {
            if Task.isCancelled { return }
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
            let stopRetry = await MainActor.run {
                GalleryStore.shared.isUserManuallyDisconnected || GalleryStore.shared.isAuthLocked
            }
            if stopRetry { break }
            if case .failed(let reason) = await MainActor.run(body: { GalleryStore.shared.connectionState }) {
                appendLog("Gallery connect attempt \(attempt)/4 to \(host):\(port) failed: \(reason)")
            }
            if attempt < 4 {
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 800_000_000)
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

    private enum WifiCommandWaitResult {
        case sendFailed
        case timedOut
        case received(GeotagProtocol.CameraWifiStatus)
    }

    private func sendAndWaitForWifiStatus(
        op: GeotagProtocol.WifiControlOp,
        flags: GeotagProtocol.WifiControlCmdFlags,
        seqOverride: UInt8? = nil,
        timeoutSeconds: Double,
        pollDelays: [Double],
        predicate: @escaping (GeotagProtocol.CameraWifiStatus, UInt8) -> Bool
    ) async -> WifiCommandWaitResult {
        let waiterID = UUID()
        let cancelled = Atomic<Bool>(false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                DispatchQueue.main.async { [weak self] in
                    guard let self else {
                        cont.resume(returning: .sendFailed)
                        return
                    }
                    if cancelled.load(ordering: .acquiring) {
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
                        cont.resume(returning: st.map(WifiCommandWaitResult.received) ?? .timedOut)
                    }

                    guard self.activePeripheral?.state == .connected,
                          self.wifiCtrlChar != nil else {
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

                    guard self.writeWifiCommand(op: op, flags: flags, seqOverride: seqOverride) != nil else {
                        self.wifiWaiters.removeValue(forKey: waiterID)
                        cont.resume(returning: .sendFailed)
                        return
                    }

                    for d in pollDelays {
                        let pw = DispatchWorkItem { [weak self] in
                            guard let self, self.wifiWaiters[waiterID] != nil,
                                  let per = self.activePeripheral, per.state == .connected,
                                  let wc = self.wifiCtrlChar, wc.properties.contains(.read) else { return }
                            per.readValue(for: wc)
                        }
                        pollWorks.append(pw)
                        DispatchQueue.main.asyncAfter(deadline: .now() + d, execute: pw)
                    }

                    let work = DispatchWorkItem { [weak self] in
                        guard let self, let entry = self.wifiWaiters.removeValue(forKey: waiterID) else { return }
                        entry.resume(nil)
                    }
                    timeoutWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: work)
                }
            }
        } onCancel: { [weak self] in
            cancelled.store(true, ordering: .releasing)
            DispatchQueue.main.async {
                guard let self, let entry = self.wifiWaiters.removeValue(forKey: waiterID) else { return }
                entry.resume(nil)
            }
        }
    }

    private func notifyWifiWaiters(_ status: GeotagProtocol.CameraWifiStatus) {
        for id in Array(wifiWaiters.keys) {
            guard let entry = wifiWaiters[id], entry.predicate(status) else { continue }
            wifiWaiters.removeValue(forKey: id)
            entry.resume(status)
        }
    }

    private func failAllWifiWaiters() {
        let entries = Array(wifiWaiters.values)
        wifiWaiters.removeAll()
        for entry in entries {
            entry.resume(nil)
        }
    }

    private func resetBLEConnectionState() {
        stopKeepaliveTimer()
        stopFallbackScanIfNeeded()
        locationService.stop()
        gpsRunning = false
        isNotifySubscribed = false
        needFixFallbackWork?.cancel()
        needFixFallbackWork = nil
        wifiWorkflowTask?.cancel()
        wifiWorkflowTask = nil
        wifiWorkflowGen &+= 1
        wifiJoinPhase = .idle
        cameraStatus = nil
        cameraWifiStatus = nil
        bleAuthLockoutWork?.cancel()
        bleAuthLockoutWork = nil
        MainActor.assumeIsolated { CameraAuthStore.shared.cancelPendingPrompt(channel: .ble) }
        activePeripheral = nil
        clearGattState()
    }

    private func clearGattState() {
        gpsFixChar = nil
        timeSyncChar = nil
        camStatusChar = nil
        wifiCtrlChar = nil
        authChar = nil
        isBLEAuthed = false
        latestAuthNonce = nil
        authProofInFlightNonce = nil
        pendingKAuth = nil
        wifiTruncReadKey = 0xFFFF
        failAllWifiWaiters()
        updateCharFlags()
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
            if allowStaleRetry && !GalleryClient.isAnyIPv4InCameraAPSubnet(GalleryClient.currentWifiIPv4s()) {
                let waitDeadline = CFAbsoluteTimeGetCurrent() + 2.0
                while !Task.isCancelled && CFAbsoluteTimeGetCurrent() < waitDeadline {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    if GalleryClient.isAnyIPv4InCameraAPSubnet(GalleryClient.currentWifiIPv4s()) {
                        return .success(())
                    }
                }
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
            lines.append("WifiCtrl: st=\(ws.state.rawValue) band=\(ws.bandGHz)G ch=\(ws.channel) ip=\(ws.ipAddress.isEmpty ? "-" : ws.ipAddress):\(ws.tcpPort) ssid=\(ws.ssid.isEmpty ? "-" : ws.ssid) fl=0x\(String(format: "%02X", ws.flags.rawValue)) err=\(ws.errCode.rawValue) seq=\(ws.lastSeq) lastAP=\(lastJoinedHotspotSSID ?? "-")")
        } else {
            lines.append("WifiCtrl: (no status yet) lastAP=\(lastJoinedHotspotSSID ?? "-")")
        }
        lines.append("--- Logs (\(logs.count)) ---")
        for e in logs {
            lines.append("[\(df.string(from: e.timestamp))] \(e.message)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Internal Connection & Adaptive Sync Logic

    private func persistCamera(id: UUID, name: String) {
        savedCameraID = id
        savedCameraName = name
        UserDefaults.standard.set(id.uuidString, forKey: Self.kSavedCameraID)
        UserDefaults.standard.set(name, forKey: Self.kSavedCameraName)
    }

    private func stopFallbackScanIfNeeded() {
        guard isFallbackScanning else { return }
        isFallbackScanning = false
        isFallbackScanActive = false
        if !isManualScanning {
            centralManager.stopScan()
        }
    }

    private func startFallbackScan() {
        guard centralManager.state == .poweredOn, !isManualScanning else { return }
        isFallbackScanning = true
        isFallbackScanActive = true
        phase = .waitingForCamera
        centralManager.scanForPeripherals(
            withServices: [GeotagProtocol.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        appendLog("CB cache miss -> fallback service scan active (7C4E0001)")
    }

    private func armPendingReconnect(allowFallbackScan: Bool = true, forceManual: Bool = false) {
        guard centralManager.state == .poweredOn else { return }
        if !forceManual && bleAuthUserCancelled {
            appendLog("BLE auto-reconnect paused (user cancelled auth)")
            return
        }
        if !forceManual, let until = bleAuthLockedUntil, until > Date() {
            appendLog("BLE auto-reconnect paused (auth locked)")
            return
        }
        guard let savedID = savedCameraID else {
            stopFallbackScanIfNeeded()
            if !phase.isConnected && phase != .scanning {
                phase = .unpaired
            }
            return
        }
        guard autoReconnect || forceManual else {
            stopFallbackScanIfNeeded()
            if !phase.isConnected && phase != .scanning {
                phase = .disconnected
            }
            return
        }
        if let p = activePeripheral, (p.state == .connected || p.state == .connecting) {
            publishPeripheralState(p)
            if p.state == .connecting { phase = .waitingForCamera }
            return
        }

        if let connected = centralManager.retrieveConnectedPeripherals(withServices: [GeotagProtocol.serviceUUID]).first(where: { p in
            p.identifier == savedID || (savedCameraName != nil && p.name == savedCameraName)
        }) {
            stopFallbackScanIfNeeded()
            activePeripheral = connected
            connected.delegate = self
            phase = .waitingForCamera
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
            phase = forceManual ? .connecting : .waitingForCamera
            centralManager.connect(peripheral, options: nil)
            publishPeripheralState(peripheral)
            appendLog("Pending auto-reconnect armed for \(savedCameraName ?? savedID.uuidString)")
        } else if allowFallbackScan {
            startFallbackScan()
        } else {
            phase = .waitingForCamera
        }
    }

    private func connectPeripheral(_ peripheral: CBPeripheral) {
        stopFallbackScanIfNeeded()
        activePeripheral = peripheral
        peripheral.delegate = self
        phase = .connecting
        centralManager.connect(peripheral, options: nil)
        publishPeripheralState(peripheral)
        appendLog("Connecting to \(peripheral.name ?? peripheral.identifier.uuidString)...")
    }

    private func handleNewLocation(_ loc: CLLocation) {
        lastLocation = loc
        let mode = powerMode
        if suppressAutoPushUntilMove {
            if let ref = suppressRefLoc,
               loc.distance(from: ref) < max(mode.distanceFilterMeters, 15.0) {
                return
            }
            suppressAutoPushUntilMove = false
            suppressRefLoc = nil
            appendLog("Auto-push resumed after movement")
        }
        latestLocation = loc
        waitingForFixLogged = false
        guard let p = activePeripheral, p.state == .connected, gpsFixChar != nil else { return }
        let now = Date()
        let maxKeepalive = min(mode.keepaliveInterval, 180.0)
        if let prevDate = lastSentDate, let prevLoc = lastSentLocation {
            let dt = now.timeIntervalSince(prevDate)
            let dist = loc.distance(from: prevLoc)
            let improvedAcc = (loc.horizontalAccuracy + 8.0) < prevLoc.horizontalAccuracy
            if dt < mode.minPushInterval && !improvedAcc { return }
            if dist < mode.distanceFilterMeters && dt < maxKeepalive && !improvedAcc { return }
        }
        needFixFallbackWork?.cancel()
        needFixFallbackWork = nil
        sendGPSFix(loc, reason: "move")
    }

    private func sendGPSFix(_ loc: CLLocation, reason: String) {
        guard isBLEAuthed, let p = activePeripheral, p.state == .connected, let ch = gpsFixChar else {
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
        lastFixSentAt = now
        lastFixReason = reason
        totalFixesSent += 1
        let latStr = String(format: "%.4f", loc.coordinate.latitude)
        let lonStr = String(format: "%.4f", loc.coordinate.longitude)
        let altStr = (loc.verticalAccuracy >= 0) ? "\(Int(loc.altitude.rounded()))m" : "--m"
        appendLog("TX GPS (\(reason)): \(latStr), \(lonStr) alt=\(altStr) ±\(Int(loc.horizontalAccuracy))m")
    }

    private func sendTimeSync(force: Bool, bypassAutoGate: Bool = false) {
        guard isBLEAuthed, (autoClockSync || bypassAutoGate),
              let p = activePeripheral, p.state == .connected, let ch = timeSyncChar else { return }
        let now = Date()
        if !force, let last = lastClockSyncDate, now.timeIntervalSince(last) < 3600 { return }
        let tz = TimeZone.autoupdatingCurrent
        guard let pkt = GeotagProtocol.encodeTimeSync(date: now, timeZone: tz) else { return }
        let writeType: CBCharacteristicWriteType = ch.properties.contains(.write)
            ? .withResponse : .withoutResponse
        p.writeValue(pkt, for: ch, type: writeType)
        lastClockSyncDate = now
        lastClockSentAt = now
        totalClocksSent += 1
        let tzHours = Double(tz.secondsFromGMT(for: now)) / 3600.0
        appendLog(String(format: "TX Time: UTC%+.1f DST=%d", tzHours, tz.isDaylightSavingTime(for: now) ? 1 : 0))
    }

    private func startKeepaliveTimer() {
        stopKeepaliveTimer()
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            guard let self, let p = self.activePeripheral, p.state == .connected, self.gpsFixChar != nil else { return }
            let now = Date()
            if self.autoClockSync, let lastClk = self.lastClockSyncDate, now.timeIntervalSince(lastClk) >= 4 * 3600 {
                self.sendTimeSync(force: true)
            }
            if self.suppressAutoPushUntilMove {
                return
            }
            let maxKeepalive = min(self.powerMode.keepaliveInterval, 180.0)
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
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        keepaliveTimer = timer
    }

    private func stopKeepaliveTimer() {
        keepaliveTimer?.invalidate()
        keepaliveTimer = nil
    }

    private func bindOrDiscoverServices(for peripheral: CBPeripheral) {
        if let svc = peripheral.services?.first(where: { $0.uuid == GeotagProtocol.serviceUUID }),
           let chars = svc.characteristics, !chars.isEmpty {
            var foundGps: CBCharacteristic?
            var foundClk: CBCharacteristic?
            var foundStat: CBCharacteristic?
            var foundWifi: CBCharacteristic?
            var foundAuth: CBCharacteristic?
            for ch in chars {
                switch ch.uuid {
                case GeotagProtocol.gpsFixCharUUID:    foundGps = ch
                case GeotagProtocol.timeSyncCharUUID:  foundClk = ch
                case GeotagProtocol.camStatusCharUUID: foundStat = ch
                case GeotagProtocol.wifiCtrlCharUUID:  foundWifi = ch
                case GeotagProtocol.authCharUUID:      foundAuth = ch
                default: break
                }
            }
            if let authCh = foundAuth, foundGps != nil && foundClk != nil {
                gpsFixChar = foundGps
                timeSyncChar = foundClk
                camStatusChar = foundStat
                wifiCtrlChar = foundWifi
                authChar = authCh
                if let st = foundStat, st.properties.contains(.notify) && !st.isNotifying {
                    peripheral.setNotifyValue(true, for: st)
                }
                if let wf = foundWifi, wf.properties.contains(.notify) && !wf.isNotifying {
                    peripheral.setNotifyValue(true, for: wf)
                }
                if authCh.properties.contains(.notify) && !authCh.isNotifying {
                    peripheral.setNotifyValue(true, for: authCh)
                }
                if authCh.properties.contains(.read) {
                    peripheral.readValue(for: authCh)
                }
                updateCharFlags()
                appendLog("Restored cached GATT chars -> authenticating via 7C4E0006")
                return
            }
        }
        phase = .discovering
        appendLog("Discovering GATT service 7C4E0001...")
        peripheral.discoverServices([GeotagProtocol.serviceUUID])
    }

    private func handleBluetoothDown(phase newPhase: ConnectionPhase) {
        resetBLEConnectionState()
        latestLocation = nil
        lastSentLocation = nil
        lastSentDate = nil
        waitingForFixLogged = false
        servicesReadyForPeripheralID = nil
        phase = newPhase
    }

    private func onServicesReady() {
        guard isBLEAuthed, let p = activePeripheral, p.state == .connected else { return }
        guard servicesReadyForPeripheralID != p.identifier else { return }
        servicesReadyForPeripheralID = p.identifier
        maxWriteNoRespLen = p.maximumWriteValueLength(for: .withoutResponse)
        p.readRSSI()
        phase = .connected
        connectedAt = Date()
        locationService.start()
        gpsRunning = locationService.isRunning
        startKeepaliveTimer()

        sendTimeSync(force: true)
        if !suppressAutoPushUntilMove,
           let cached = latestLocation,
           abs(cached.timestamp.timeIntervalSinceNow) <= 60 {
            sendGPSFix(cached, reason: "cached")
        }
    }

    private func updateCharFlags() {
        let g = (gpsFixChar != nil) ? "G" : "-"
        let t = (timeSyncChar != nil) ? "T" : "-"
        let s = (camStatusChar != nil) ? "S" : "-"
        let w = (wifiCtrlChar != nil) ? "W" : "-"
        let a = (authChar != nil) ? (isBLEAuthed ? "A" : "a") : "-"
        gattCharsReady = "\(g)\(t)\(s)\(w)\(a)"
    }

    private static func peripheralStateLabel(_ state: CBPeripheralState?) -> String {
        switch state {
        case .disconnected:  return "Disconnected"
        case .connecting:    return "Connecting"
        case .connected:     return "Connected"
        case .disconnecting: return "Disconnecting"
        case .none:          return "None"
        @unknown default:    return "Unknown"
        }
    }

    private func publishPeripheralState(_ p: CBPeripheral?) {
        peripheralStateLabel = Self.peripheralStateLabel(p?.state)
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
        let entry = SyncLogEntry(timestamp: Date(), message: msg)
        let publish = {
            self.logs.insert(entry, at: 0)
            if self.logs.count > 200 {
                self.logs.removeLast(self.logs.count - 200)
            }
        }
        if Thread.isMainThread {
            publish()
        } else {
            DispatchQueue.main.async(execute: publish)
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEGeotagManager: CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        restoreCount += 1
        if let scanSvcs = dict[CBCentralManagerRestoredStateScanServicesKey] as? [CBUUID],
           scanSvcs.contains(GeotagProtocol.serviceUUID) {
            isFallbackScanning = true
            isFallbackScanActive = true
            appendLog("BG restore: active fallback scan restored")
        }
        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
           !peripherals.isEmpty {
            let matched = savedCameraID.flatMap { id in peripherals.first(where: { $0.identifier == id }) }
                ?? (savedCameraID == nil ? peripherals.first : nil)
            if let target = matched {
                activePeripheral = target
                target.delegate = self
                publishPeripheralState(target)
                appendLog("BG restore: \(target.name ?? target.identifier.uuidString) state=\(Self.peripheralStateLabel(target.state)) svcs=\(target.services?.count ?? 0)")
            } else {
                appendLog("BG restore: \(peripherals.count) unrelated peripheral(s) ignored")
            }
        } else {
            appendLog("BG restore: 0 peripherals in state dict")
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bluetoothState = central.state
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

        if isFallbackScanning && autoReconnect {
            let idMatch = (savedCameraID == peripheral.identifier)
            let nameMatch = (savedCameraName != nil && savedCameraName != "Luminol-S5" && localName == savedCameraName)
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
        if let idx = discoveredCameras.firstIndex(where: { $0.id == item.id }) {
            discoveredCameras[idx] = item
        } else {
            discoveredCameras.append(item)
        }
        discoveredCameras.sort { $0.rssi > $1.rssi }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        stopFallbackScanIfNeeded()
        activePeripheral = peripheral
        peripheral.delegate = self
        publishPeripheralState(peripheral)
        clearGattState()
        servicesReadyForPeripheralID = nil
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
        reconnectCount += 1
        isNotifySubscribed = false
        appendLog("Connected to \(peripheral.name ?? "Luminol-S5") -> binding/discovering GATT...")
        bindOrDiscoverServices(for: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard activePeripheral == nil || peripheral.identifier == activePeripheral?.identifier else { return }
        publishPeripheralState(peripheral)
        let errStr = error?.localizedDescription ?? "unknown"
        appendLog("Connect failed: \(errStr)")
        lastDisconnectReason = "Fail: \(errStr)"
        armPendingReconnect()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else {
            appendLog("Ignoring stale disconnect callback from \(peripheral.identifier.uuidString.prefix(8))")
            return
        }
        publishPeripheralState(peripheral)
        clearGattState()
        servicesReadyForPeripheralID = nil
        latestLocation = nil
        lastSentLocation = nil
        lastSentDate = nil
        waitingForFixLogged = false
        suppressAutoPushUntilMove = false
        suppressRefLoc = nil
        stopKeepaliveTimer()
        needFixFallbackWork?.cancel()
        needFixFallbackWork = nil
        let errDesc = (error as NSError?).map { "\($0.domain)#\($0.code): \($0.localizedDescription)" } ?? "Clean disconnect"

        wifiWorkflowTask?.cancel()
        wifiWorkflowTask = nil
        wifiWorkflowGen &+= 1
        locationService.stop()
        gpsRunning = false
        cameraStatus = nil
        cameraWifiStatus = nil
        autoRejoinAttemptedSSID = nil
        let hasSaved = (savedCameraID != nil)
        MainActor.assumeIsolated {
            if !GalleryStore.shared.connectionState.isConnected {
                if let ssid = self.lastJoinedHotspotSSID, !ssid.isEmpty {
                    NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
                }
                self.lastJoinedHotspotSSID = nil
            }
            GalleryStore.shared.handleCameraBLEDisconnected()
        }
        wifiJoinPhase = .idle
        isNotifySubscribed = false
        disconnectedAt = Date()
        lastDisconnectReason = errDesc
        phase = hasSaved ? (autoReconnect ? .waitingForCamera : .disconnected) : .unpaired
        appendLog("Disconnected (\(errDesc)) -> GPS stopped")
        armPendingReconnect()
    }
}

// MARK: - CBPeripheralDelegate

extension BLEGeotagManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier, error == nil else { return }
        lastRSSI = RSSI.intValue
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
        appendLog("Service 7C4E0001 found -> discovering 5 chars")
        peripheral.discoverCharacteristics(
            [
                GeotagProtocol.gpsFixCharUUID,
                GeotagProtocol.timeSyncCharUUID,
                GeotagProtocol.camStatusCharUUID,
                GeotagProtocol.wifiCtrlCharUUID,
                GeotagProtocol.authCharUUID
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
                if ch.properties.contains(.notify) { peripheral.setNotifyValue(true, for: ch) }
            case GeotagProtocol.wifiCtrlCharUUID:
                wifiCtrlChar = ch
                if ch.properties.contains(.notify) { peripheral.setNotifyValue(true, for: ch) }
            case GeotagProtocol.authCharUUID:
                authChar = ch
                if ch.properties.contains(.notify) {
                    peripheral.setNotifyValue(true, for: ch)
                } else if ch.properties.contains(.read) {
                    peripheral.readValue(for: ch)
                }
            default:
                break
            }
        }
        updateCharFlags()
        appendLog("Chars ready: GPS=\(gpsFixChar != nil) CLK=\(timeSyncChar != nil) STAT=\(camStatusChar != nil) WIFI=\(wifiCtrlChar != nil) AUTH=\(authChar != nil)")
        if authChar == nil {
            // Fail-closed: never bypass Stage-1 auth if 7C4E0006 is absent.
            appendLog("AUTH char 7C4E0006 missing — disconnecting (fail-closed)")
            centralManager.cancelPeripheralConnection(peripheral)
        }
    }

    private func writeBLEAuthProof(kAuth: Data, serverNonce: Data) {
        guard let p = activePeripheral, p.state == .connected, let ch = authChar else { return }
        if authProofInFlightNonce == serverNonce { return }
        let cnonce = CameraAuthStore.randomNonce16()
        let proof = CameraAuthStore.computeProof(
            kAuth: kAuth,
            xportID: CameraAuthStore.xportBLE,
            serverNonce: serverNonce,
            clientNonce: cnonce
        )
        guard let pkt = GeotagProtocol.encodeBLEAuthProof(clientNonce: cnonce, proof: proof) else { return }
        pendingKAuth = kAuth
        authProofInFlightNonce = serverNonce
        let writeType: CBCharacteristicWriteType = ch.properties.contains(.write)
            ? .withResponse : .withoutResponse
        p.writeValue(pkt, for: ch, type: writeType)
        appendLog("TX AUTH proof (50B)")
    }

    private func promptAndSendBLEAuth(serverNonce: Data, reason: CameraAuthStore.PromptReason) {
        guard !bleAuthPromptInFlight, !bleAuthUserCancelled else { return }
        guard UIApplication.shared.applicationState == .active else {
            appendLog("BLE auth prompt deferred (app backgrounded)")
            return
        }
        bleAuthPromptInFlight = true
        let camName = savedCameraName ?? activePeripheral?.name ?? "LUMIX DC-S5"
        authTask = Task { @MainActor [weak self] in
            defer { self?.bleAuthPromptInFlight = false }
            let entered = await CameraAuthStore.shared.requestKey(cameraName: camName, reason: reason, channel: .ble)
            guard let self else { return }
            if case .locked = reason { return }
            guard let entered else {
                self.bleAuthUserCancelled = true
                self.stagedKAuth = nil
                self.appendLog("BLE auth prompt cancelled -> disconnecting")
                if let p = self.activePeripheral {
                    self.centralManager.cancelPeripheralConnection(p)
                }
                return
            }
            guard let kAuth = await CameraAuthStore.deriveKAuthAsync(key: entered) else { return }
            self.bleAuthUserCancelled = false
            self.stagedKAuth = kAuth
            if let p = self.activePeripheral, p.state == .connected, let curNonce = self.latestAuthNonce {
                self.writeBLEAuthProof(kAuth: kAuth, serverNonce: curNonce)
            } else {
                // Camera dropped on idle timeout while typing; reconnect and send stagedKAuth against fresh nonce.
                self.appendLog("BLE disconnected during entry — staged key for reconnect")
                self.armPendingReconnect(allowFallbackScan: true)
            }
        }
    }

    private func handleAuthStatus(_ data: Data, peripheral: CBPeripheral) {
        guard let st = GeotagProtocol.decodeAuthStatus(data) else { return }
        let camKey = savedCameraName ?? peripheral.name
        latestAuthNonce = st.serverNonce
        switch st.status {
        case .challenge:
            appendLog("RX AUTH challenge")
            bleAuthLockedUntil = nil
            bleAuthLockoutWork?.cancel()
            bleAuthLockoutWork = nil
            if let staged = stagedKAuth {
                writeBLEAuthProof(kAuth: staged, serverNonce: st.serverNonce)
            } else if let kAuth = CameraAuthStore.shared.loadKAuth(for: camKey) {
                writeBLEAuthProof(kAuth: kAuth, serverNonce: st.serverNonce)
            } else {
                promptAndSendBLEAuth(serverNonce: st.serverNonce, reason: .initial)
            }
        case .ok:
            authProofInFlightNonce = nil
            stagedKAuth = nil
            bleAuthUserCancelled = false
            bleAuthLockedUntil = nil
            bleAuthLockoutWork?.cancel()
            bleAuthLockoutWork = nil
            if let k = pendingKAuth {
                CameraAuthStore.shared.saveKAuth(k, for: camKey)
                pendingKAuth = nil
            }
            guard !isBLEAuthed else { return }
            isBLEAuthed = true
            updateCharFlags()
            appendLog("RX AUTH OK")
            if let sc = camStatusChar, sc.properties.contains(.read) { peripheral.readValue(for: sc) }
            if let wc = wifiCtrlChar, wc.properties.contains(.read) { peripheral.readValue(for: wc) }
            if gpsFixChar != nil && timeSyncChar != nil {
                onServicesReady()
            }
            _ = writeWifiCommand(op: .query, flags: [])
        case .denied:
            appendLog("RX AUTH DENIED")
            authProofInFlightNonce = nil
            pendingKAuth = nil
            stagedKAuth = nil
            bleAuthLockedUntil = nil
            bleAuthLockoutWork?.cancel()
            bleAuthLockoutWork = nil
            CameraAuthStore.shared.clearKAuth(for: camKey)
            promptAndSendBLEAuth(serverNonce: st.serverNonce, reason: .wrongKey)
        case .locked:
            appendLog("RX AUTH LOCKED retry=\(st.retrySeconds)s")
            authProofInFlightNonce = nil
            pendingKAuth = nil
            stagedKAuth = nil
            let waitSec = max(1, st.retrySeconds)
            bleAuthLockedUntil = Date().addingTimeInterval(TimeInterval(waitSec))
            bleAuthLockoutWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.bleAuthLockedUntil = nil
                self.bleAuthLockoutWork = nil
                MainActor.assumeIsolated { CameraAuthStore.shared.cancelPendingPrompt(channel: .ble) }
                self.bleAuthPromptInFlight = false
                if let p = self.activePeripheral, p.state == .connected, !self.isBLEAuthed {
                    if let nonce = self.latestAuthNonce {
                        self.promptAndSendBLEAuth(serverNonce: nonce, reason: .wrongKey)
                    } else if let ac = self.authChar, ac.properties.contains(.read) {
                        p.readValue(for: ac)
                    }
                } else if self.autoReconnect && !self.bleAuthUserCancelled {
                    self.armPendingReconnect(allowFallbackScan: true)
                }
            }
            bleAuthLockoutWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + TimeInterval(waitSec) + 0.5, execute: work)
            promptAndSendBLEAuth(serverNonce: st.serverNonce, reason: .locked(st.retrySeconds))
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        if let error {
            appendLog("Notify subscribe error: \(error.localizedDescription)")
            return
        }
        if characteristic.uuid == GeotagProtocol.authCharUUID && characteristic.isNotifying {
            if characteristic.properties.contains(.read) {
                peripheral.readValue(for: characteristic)
            }
        } else if characteristic.uuid == GeotagProtocol.camStatusCharUUID {
            isNotifySubscribed = characteristic.isNotifying
            appendLog("CAM_STATUS notify -> \(characteristic.isNotifying ? "ON" : "OFF")")
        } else if characteristic.uuid == GeotagProtocol.wifiCtrlCharUUID && characteristic.isNotifying {
            // Refresh AP status once notifications are active (avoids cold read staying on ST_OFF).
            if isBLEAuthed {
                _ = writeWifiCommand(op: .query, flags: [])
            }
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
        rawByteCount: Int,
        peripheral: CBPeripheral,
        characteristic: CBCharacteristic
    ) {
        if wifiSt.isTruncated {
            let key = (UInt16(wifiSt.lastSeq) << 8) | UInt16(wifiSt.state.rawValue)
            if wifiTruncReadKey != key && characteristic.properties.contains(.read) {
                wifiTruncReadKey = key
                appendLog("RX WIFI_CTRL truncated (\(rawByteCount)B) -> issuing full Read")
                peripheral.readValue(for: characteristic)
                return
            }
            appendLog("RX WIFI_CTRL still truncated (\(rawByteCount)B) -> dropping corrupted credentials")
            return
        }
        wifiTruncReadKey = 0xFFFF

        MainActor.assumeIsolated {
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
            case .starting, .error, .locked:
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
        case .locked:   stName = "LOCKED"
        }
        appendLog("RX WIFI_CTRL \(stName) band=\(wifiSt.bandGHz)G ch=\(wifiSt.channel) ip=\(wifiSt.ipAddress.isEmpty ? "-" : wifiSt.ipAddress) ssid=\(wifiSt.ssid.isEmpty ? "-" : wifiSt.ssid) psk=\(wifiSt.psk.count)B seq=\(wifiSt.lastSeq)")
        notifyWifiWaiters(wifiSt)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        if let error {
            appendLog("Char RX error (\(characteristic.uuid.uuidString.prefix(8))): \(error.localizedDescription)")
            return
        }
        if characteristic.uuid == GeotagProtocol.authCharUUID {
            if let data = characteristic.value {
                handleAuthStatus(data, peripheral: peripheral)
            }
            return
        }
        if characteristic.uuid == GeotagProtocol.wifiCtrlCharUUID {
            guard let data = characteristic.value,
                  let wifiSt = GeotagProtocol.decodeWifiStatus(data) else { return }
            handleDecodedWifiStatus(wifiSt, rawByteCount: data.count, peripheral: peripheral, characteristic: characteristic)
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

        cameraStatus = status
        lastStatusRxAt = Date()
        lastStatusCmd = cmdName

        let ageStr = status.fixAgeSeconds.map { "\($0)s" } ?? "none"
        let lpStr = status.flags.contains(.lowPowerActive) ? "LP=1" : "LP=0"
        appendLog("RX Status cmd=\(cmdName) fix=\(status.flags.contains(.hasFix) ? 1 : 0) \(lpStr) age=\(ageStr) gps=\(status.gpsRxCount) clk=\(status.clkSyncCount)")

        switch status.command {
        case .needFix:
            guard !suppressAutoPushUntilMove else { return }
            if let loc = latestLocation, abs(loc.timestamp.timeIntervalSinceNow) <= 30 {
                sendGPSFix(loc, reason: "need_fix")
            } else {
                locationService.requestImmediateFix()
                needFixFallbackWork?.cancel()
                let fallback = DispatchWorkItem { [weak self] in
                    guard let self, !self.suppressAutoPushUntilMove,
                          let p = self.activePeripheral, p.state == .connected else { return }
                    if let last = self.lastSentDate, Date().timeIntervalSince(last) < 10 { return }
                    if let loc = self.latestLocation {
                        self.sendGPSFix(loc, reason: "need_fix_fallback")
                    } else {
                        self.appendLog("NEED_FIX fallback skipped: no cached GPS fix yet")
                    }
                }
                needFixFallbackWork = fallback
                DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: fallback)
            }
        case .needTime:
            sendTimeSync(force: true)
        case .timeAck, .info:
            break
        }
    }
}
