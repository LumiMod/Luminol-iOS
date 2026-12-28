import SwiftUI
import CoreLocation
import UIKit

struct ContentView: View {
    @EnvironmentObject private var manager: BLEGeotagManager
    @ObservedObject private var authStore = CameraAuthStore.shared

    private var lang: AppLanguage { manager.appLanguage }

    var body: some View {
        TabView {
            SyncTabView()
                .tabItem {
                    Label(lang.t("Sync", "同步"), systemImage: "antenna.radiowaves.left.and.right")
                }

            GalleryTabView()
                .tabItem {
                    Label(lang.t("Gallery", "相册"), systemImage: "photo.on.rectangle.angled")
                }

            SettingsTabView()
                .tabItem {
                    Label(lang.t("Settings", "设置"), systemImage: "gearshape")
                }
        }
        .environment(\.locale, lang.locale)
        .sheet(item: $authStore.pendingPrompt) { prompt in
            CameraPairingKeySheet(prompt: prompt, lang: lang)
        }
    }
}

private struct CameraPairingKeySheet: View {
    let prompt: CameraAuthStore.PromptRequest
    let lang: AppLanguage
    @State private var input = ""
    @FocusState private var isFieldFocused: Bool

    private var normalized: String? {
        CameraAuthStore.normalizeKey(input)
    }

    private var isLocked: Bool {
        if case .locked = prompt.reason { return true }
        return false
    }

    private var cleanedCount: Int {
        input.filter { !($0 == " " || $0 == "-" || $0 == "\t" || $0 == "\n" || $0 == "\r") }.count
    }

    private var messageText: String {
        switch prompt.reason {
        case .initial:
            return lang.t("Enter the 6-character Pairing Key shown on the camera menu (Network → Security → Pairing Key).",
                          "请输入相机菜单（网络 → 安全 → 配对密钥）显示的 6 位配对密钥。")
        case .wrongKey:
            return lang.t("Pairing key rejected. Check the 6-character key on the camera menu (Network → Security → Pairing Key).",
                          "配对密钥不正确，请在相机菜单（网络 → 安全 → 配对密钥）查看 6 位密钥。")
        case .locked(let sec):
            return lang.t("Too many failed attempts. Please wait \(sec)s before trying again.",
                          "配对失败次数过多，请等待 \(sec) 秒后重试。")
        }
    }

    private var isWarning: Bool {
        switch prompt.reason {
        case .initial: return false
        case .wrongKey, .locked: return true
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(messageText)
                        .font(.subheadline)
                        .foregroundStyle(isWarning ? .red : .secondary)

                    if !isLocked {
                        TextField("XXXXXX", text: $input)
                            .font(.title2.monospaced().bold())
                            .keyboardType(.asciiCapable)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.center)
                            .focused($isFieldFocused)
                            .submitLabel(.done)
                            .onSubmit {
                                if let norm = normalized { prompt.submit(norm) }
                            }

                        if cleanedCount > 0 && normalized == nil {
                            Text(
                                cleanedCount == CameraAuthStore.keyLength
                                    ? lang.t("Contains unsupported character (use 0-9, A-Z except I/L/O/U).",
                                             "包含不支持的字符（请使用 0-9 及不含 U 的字母）。")
                                    : lang.t("\(cleanedCount)/6 characters", "已输入 \(cleanedCount)/6 位")
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text(prompt.cameraName)
                }
            }
            .navigationTitle(lang.t("Pairing Key", "配对密钥"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(lang.t("Cancel", "取消")) {
                        prompt.cancel()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(lang.t("Confirm", "确认")) {
                        if let norm = normalized { prompt.submit(norm) }
                    }
                    .disabled(isLocked || normalized == nil)
                }
            }
        }
        .presentationDetents([.medium])
        .onAppear {
            if !isLocked { isFieldFocused = true }
        }
        .onChange(of: prompt.id) { _, _ in
            input = ""
            if !isLocked { isFieldFocused = true }
        }
        .onDisappear {
            prompt.cancel()
        }
    }
}

// MARK: - Tab 1: Sync

private struct SyncTabView: View {
    @EnvironmentObject private var manager: BLEGeotagManager
    @State private var showScanner = false
    @State private var copiedBanner = false
    @State private var copyResetWork: DispatchWorkItem?

    private var lang: AppLanguage { manager.appLanguage }

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let logTimeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    var body: some View {
        NavigationStack {
            List {
                cameraStatusSection

                if manager.locationAuth != .authorizedAlways {
                    permissionBannerSection
                } else if manager.isReducedAccuracy {
                    preciseLocationBannerSection
                }

                syncSummarySection
                quickActionsSection
                syncPowerSection

                if manager.debugMode {
                    debugDiagnosticsSection
                    debugLogSection
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Luminol")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showScanner = true
                        manager.startScan()
                    } label: {
                        Label(lang.t("Scan", "扫描"), systemImage: "dot.radiowaves.left.and.right")
                    }
                }
            }
            .sheet(isPresented: $showScanner, onDismiss: {
                manager.stopScan()
            }) {
                CameraScannerSheet(isPresented: $showScanner)
                    .environmentObject(manager)
                    .environment(\.locale, lang.locale)
            }
        }
    }

    // MARK: - Sync Sections

    private var cameraStatusSection: some View {
        Section(lang.t("Camera", "相机")) {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(statusColor.opacity(0.18))
                        .frame(width: 44, height: 44)
                    Image(systemName: statusIcon)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(statusColor)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(manager.savedCameraName ?? "LUMIX DC-S5")
                        .font(.headline)
                    HStack(spacing: 6) {
                        Text(manager.phase.label(in: lang))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        if let st = manager.cameraStatus, st.flags.contains(.lowPowerActive) {
                            Text(lang.t("Power Saving", "省电模式"))
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.2))
                                .foregroundStyle(.green)
                                .clipShape(Capsule())
                        }
                        if manager.debugMode && manager.isFallbackScanActive {
                            Text("SCAN")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.2))
                                .foregroundStyle(.orange)
                                .clipShape(Capsule())
                        }
                    }
                }

                Spacer()

                if manager.savedCameraID == nil {
                    Button(lang.t("Pair", "配对")) {
                        showScanner = true
                        manager.startScan()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(.vertical, 4)

            if manager.savedCameraID != nil && !manager.phase.isConnected {
                Button {
                    manager.reconnectSavedCamera()
                } label: {
                    Label(
                        manager.phase == .waitingForCamera
                            ? lang.t("Reconnect Now", "立即重连")
                            : lang.t("Reconnect Saved Camera", "重连已保存相机"),
                        systemImage: "arrow.clockwise"
                    )
                }
            }
        }
    }

    private var permissionBannerSection: some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "location.slash.fill")
                    .foregroundStyle(.orange)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 4) {
                    Text(lang.t("Enable Always Location", "开启「始终允许」定位权限"))
                        .font(.subheadline.weight(.semibold))
                    Text(lang.t(
                        "Needed for automatic GPS sync when your camera powers on with the phone locked. GPS stays OFF while disconnected.",
                        "用于在锁屏状态下相机开机时自动启动 GPS 同步；相机断开后定位立即关闭，不耗电。"
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(
                        manager.needsLocationSettings
                            ? lang.t("Open iOS Settings → Always", "前往系统设置 → 始终")
                            : lang.t("Grant Permission", "授予权限")
                    ) {
                        manager.requestLocationPermission()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.top, 4)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var preciseLocationBannerSection: some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "scope")
                    .foregroundStyle(.orange)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 4) {
                    Text(lang.t("Enable Precise Location", "开启「精确位置」"))
                        .font(.subheadline.weight(.semibold))
                    Text(lang.t(
                        "Approximate location (~3 km) is filtered out to protect EXIF accuracy. Turn on Precise Location in iOS Settings.",
                        "关闭精确位置时系统仅提供公里级粗定位，会被自动过滤。请在系统设置中开启「精确位置」。"
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(lang.t("Open iOS Settings", "前往系统设置")) {
                        manager.openLocationSettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.top, 4)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var syncSummarySection: some View {
        Section(lang.t("Sync Status", "同步状态")) {
            LabeledContent(lang.t("Last GPS Sync", "上次定位同步")) {
                if let sent = manager.lastFixSentAt {
                    VStack(alignment: .trailing, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(Self.timeFmt.string(from: sent))
                                .font(.system(.subheadline, design: .monospaced))
                            if manager.debugMode {
                                Text("(\(manager.lastFixReason))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text(sent, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(lang.t("Never", "未同步"))
                        .foregroundStyle(.secondary)
                }
            }

            LabeledContent(lang.t("Last Clock Sync", "上次时间同步")) {
                if let clk = manager.lastClockSentAt {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(Self.timeFmt.string(from: clk))
                            .font(.system(.subheadline, design: .monospaced))
                        Text(clk, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(lang.t("Never", "未同步"))
                        .foregroundStyle(.secondary)
                }
            }

            if let loc = manager.lastLocation {
                LabeledContent(lang.t("Location", "当前坐标")) {
                    Text(formatCoordinates(loc.coordinate))
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                LabeledContent(lang.t("Altitude / Accuracy", "海拔 / 精度")) {
                    let altText = (loc.verticalAccuracy >= 0) ? "\(Int(loc.altitude.rounded())) m" : "-- m"
                    Text("\(altText)  (±\(Int(loc.horizontalAccuracy.rounded())) m)")
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            } else {
                LabeledContent(lang.t("Location", "当前坐标")) {
                    Text(manager.phase.isConnected
                         ? lang.t("Acquiring GPS...", "正在获取定位...")
                         : lang.t("Idle (0% drain)", "已待机（零耗电）"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            if let st = manager.cameraStatus {
                LabeledContent(lang.t("Camera Location", "相机定位状态")) {
                    HStack(spacing: 6) {
                        Text(st.flags.contains(.hasFix) ? lang.t("Active", "有效") : lang.t("Empty", "空"))
                            .font(.subheadline)
                            .foregroundStyle(st.flags.contains(.hasFix) ? .green : .secondary)
                        if let age = st.fixAgeSeconds {
                            Text("(\(age)s)")
                                .font(.system(.subheadline, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if manager.debugMode {
                LabeledContent(lang.t("Last Status RX", "上次状态回包")) {
                    if let rx = manager.lastStatusRxAt {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("\(Self.timeFmt.string(from: rx)) · \(manager.lastStatusCmd)")
                                .font(.system(.caption, design: .monospaced))
                            Text(rx, style: .relative)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(lang.t("Never", "无"))
                            .foregroundStyle(.secondary)
                    }
                }

                if let st = manager.cameraStatus {
                    LabeledContent(lang.t("Camera RX Counters", "相机接收计数")) {
                        Text("GPS \(st.gpsRxCount)  ·  CLK \(st.clkSyncCount)")
                            .font(.system(.subheadline, design: .monospaced))
                    }
                    LabeledContent(lang.t("Camera Flags", "相机状态标志")) {
                        Text(formatCameraFlags(st))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    LabeledContent(lang.t("Session Sent", "本次发送计数")) {
                        Text("GPS \(manager.totalFixesSent)  ·  CLK \(manager.totalClocksSent)")
                            .font(.system(.subheadline, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var quickActionsSection: some View {
        Section {
            Button {
                manager.syncNow()
            } label: {
                Label(lang.t("Sync Location & Time Now", "立即同步定位与时间"), systemImage: "paperplane.fill")
            }
            .disabled(!manager.phase.isConnected)

            Button {
                manager.clearCameraFix()
            } label: {
                Label(lang.t("Clear Camera Location", "清除相机当前定位"), systemImage: "xmark.circle")
            }
            .disabled(!manager.phase.isConnected)
        }
    }

    private var syncPowerSection: some View {
        Section {
            Picker(lang.t("Power Profile", "功耗模式"), selection: $manager.powerMode) {
                ForEach(SyncPowerMode.allCases) { mode in
                    Text(mode.title(in: lang)).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Text(manager.powerMode.subtitle(in: lang))
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle(lang.t("Auto Clock & Timezone Sync", "自动同步时间与时区"), isOn: $manager.autoClockSync)
            Toggle(lang.t("Background Auto-Reconnect", "后台自动重连"), isOn: $manager.autoReconnect)
        } header: {
            Text(lang.t("Sync & Power", "同步与功耗"))
        } footer: {
            Text(lang.t(
                "Keep Luminol suspended in the background (do not force-swipe it away) so iOS automatically reconnects when your DC-S5 powers on.",
                "请保持 Luminol 在后台挂起（不要在多任务中手动上划杀掉），相机开机后 iOS 会自动唤醒并重连。"
            ))
        }
    }

    // MARK: - Debug Mode Sections

    private var debugDiagnosticsSection: some View {
        Section(lang.t("Debug Diagnostics", "调试诊断")) {
            LabeledContent(lang.t("BLE / CBState", "蓝牙 / 外设状态")) {
                Text("\(BLEGeotagManager.btStateLabel(manager.bluetoothState)) · \(manager.peripheralStateLabel)")
                    .font(.system(.caption, design: .monospaced))
            }
            LabeledContent(lang.t("GATT / Notify / MTU", "GATT / 订阅 / MTU")) {
                Text("\(manager.gattCharsReady) · Sub=\(manager.isNotifySubscribed ? "Y" : "N") · \(manager.maxWriteNoRespLen)B")
                    .font(.system(.caption, design: .monospaced))
            }
            LabeledContent(lang.t("RSSI / Reconn / BG", "信号 / 重连 / 后台唤醒")) {
                let rssiStr = manager.lastRSSI.map { "\($0)dBm" } ?? "--"
                Text("\(rssiStr) · #\(manager.reconnectCount) · BG:\(manager.restoreCount)")
                    .font(.system(.caption, design: .monospaced))
            }
            if let connAt = manager.connectedAt, manager.phase.isConnected {
                LabeledContent(lang.t("Connected Since", "本次建连时间")) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(Self.timeFmt.string(from: connAt))
                            .font(.system(.caption, design: .monospaced))
                        Text(connAt, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if let discAt = manager.disconnectedAt {
                LabeledContent(lang.t("Last Disconnect", "上次断连")) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(Self.timeFmt.string(from: discAt))
                            .font(.system(.caption, design: .monospaced))
                        Text(manager.lastDisconnectReason)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            LabeledContent(lang.t("GPS Engine / Auth", "定位引擎 / 权限")) {
                Text("\(manager.gpsRunning ? "ON" : "OFF") · \(LocationSyncService.authLabel(manager.locationAuth, in: lang))")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(manager.gpsRunning ? .green : .secondary)
            }
            LabeledContent(lang.t("Raw GPS / Dropped", "原始定位 / 过滤数")) {
                let accStr = manager.lastRawAccuracy.map { "±\(Int($0.rounded()))m" } ?? "--"
                let tStr = manager.lastRawAt.map { Self.timeFmt.string(from: $0) } ?? "--"
                Text("\(accStr) @\(tStr) · drop=\(manager.gpsFilteredCount)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            if let id = manager.savedCameraID {
                LabeledContent(lang.t("Saved UUID", "已保存 UUID")) {
                    Text(String(id.uuidString.prefix(18)) + "...")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var debugLogSection: some View {
        Section {
            HStack(spacing: 10) {
                Button {
                    UIPasteboard.general.string = manager.exportLogsText()
                    copiedBanner = true
                    copyResetWork?.cancel()
                    let work = DispatchWorkItem { copiedBanner = false }
                    copyResetWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
                } label: {
                    Label(
                        copiedBanner ? lang.t("Copied!", "已复制！") : lang.t("Copy Debug Dump", "复制完整调试日志"),
                        systemImage: copiedBanner ? "checkmark" : "doc.on.doc"
                    )
                    .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button(role: .destructive) {
                    manager.clearLogs()
                } label: {
                    Text(lang.t("Clear", "清空"))
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(manager.logs.isEmpty)
            }

            if manager.logs.isEmpty {
                Text(lang.t("No events yet", "暂无日志"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(manager.logs.prefix(60)) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(Self.logTimeFmt.string(from: entry.timestamp))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text(entry.message)
                            .font(.system(.caption2, design: .monospaced))
                    }
                }
            }
        } header: {
            Text(lang.t("Activity Log (\(manager.logs.count))", "活动日志 (\(manager.logs.count))"))
        }
    }

    // MARK: - Helpers

    private var statusColor: Color {
        switch manager.phase {
        case .connected:            return .green
        case .waitingForCamera, .connecting, .discovering, .scanning:
            return .orange
        case .unpaired, .disconnected:
            return .gray
        case .bluetoothUnavailable: return .red
        }
    }

    private var statusIcon: String {
        switch manager.phase {
        case .connected:            return "camera.aperture"
        case .waitingForCamera:     return "antenna.radiowaves.left.and.right"
        case .connecting, .discovering, .scanning:
            return "dot.radiowaves.left.and.right"
        case .unpaired, .disconnected:
            return "camera"
        case .bluetoothUnavailable: return "exclamationmark.triangle.fill"
        }
    }

    private func formatCoordinates(_ c: CLLocationCoordinate2D) -> String {
        let latH = c.latitude >= 0 ? "N" : "S"
        let lonH = c.longitude >= 0 ? "E" : "W"
        return String(format: "%.5f°%@ %.5f°%@", abs(c.latitude), latH, abs(c.longitude), lonH)
    }

    private func formatCameraFlags(_ st: GeotagProtocol.CameraStatus) -> String {
        var parts: [String] = ["v\(st.protoVersion)"]
        if st.flags.contains(.geotagEnabled)  { parts.append("EN") }
        if st.flags.contains(.hasFix)         { parts.append("FIX") }
        if st.flags.contains(.clockSyncOn)    { parts.append("CLK") }
        if st.flags.contains(.lowPowerActive) { parts.append("LP") }
        return parts.joined(separator: " ")
    }
}

// MARK: - Tab 2: Settings

private struct SettingsTabView: View {
    @EnvironmentObject private var manager: BLEGeotagManager
    @ObservedObject private var galleryStore = GalleryStore.shared
    @State private var showForgetConfirm = false
    @State private var showClearCacheConfirm = false
    @State private var showClearThumbsConfirm = false
    @State private var showDisableThumbsConfirm = false
    @State private var copiedBanner = false
    @State private var copyResetWork: DispatchWorkItem?

    private var lang: AppLanguage { manager.appLanguage }

    var body: some View {
        NavigationStack {
            List {
                cameraPermissionsSection
                cameraWifiTransferSection
                galleryCollectionsSection
                galleryCacheSection
                appearanceLanguageSection
                developerSection
                aboutSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle(lang.t("Settings", "设置"))
            .onAppear {
                galleryStore.refreshCacheSize()
            }
            .confirmationDialog(
                lang.t("Clear temporary preview cache?", "清空临时预览缓存？"),
                isPresented: $showClearCacheConfirm,
                titleVisibility: .visible
            ) {
                Button(lang.t("Clear Preview Cache", "清空临时预览缓存"), role: .destructive) {
                    galleryStore.clearCache()
                }
                Button(lang.t("Cancel", "取消"), role: .cancel) {}
            } message: {
                Text(lang.t(
                    "Only temporary full-screen previews are cleared. Saved thumbnails, Favorites, Collections, and downloaded photos stay untouched.",
                    "仅清除临时大图预览缓存，已保留的缩略图、收藏集和已下载原图不会被删除。"
                ))
            }
            .confirmationDialog(
                lang.t("Clear camera browsing thumbnails?", "清除已缓存的相机缩略图？"),
                isPresented: $showClearThumbsConfirm,
                titleVisibility: .visible
            ) {
                Button(lang.t("Clear Browsing Thumbnails", "清除浏览缩略图"), role: .destructive) {
                    galleryStore.clearCameraOnlyPersistentThumbnails()
                }
                Button(lang.t("Cancel", "取消"), role: .cancel) {}
            } message: {
                Text(lang.t(
                    "Thumbnails for Favorites, Collections, and downloaded photos are kept.",
                    "个人收藏、收藏集及已下载照片的缩略图仍会保留。"
                ))
            }
            .confirmationDialog(
                lang.t("Also clear existing browsing thumbnails?", "同时清除已有浏览缩略图？"),
                isPresented: $showDisableThumbsConfirm,
                titleVisibility: .visible
            ) {
                Button(lang.t("Clear Existing Thumbnails", "清除已有缩略图"), role: .destructive) {
                    galleryStore.clearCameraOnlyPersistentThumbnails()
                }
                Button(lang.t("Keep Existing Only", "保留现有缩略图"), role: .cancel) {}
            } message: {
                Text(lang.t(
                    "New camera thumbnails will no longer be saved to disk. Favorites and downloaded photos remain intact.",
                    "之后不再持久保存新的浏览缩略图；收藏集与已下载照片不受影响。"
                ))
            }
            .confirmationDialog(
                lang.t("Forget saved camera?", "忘记已保存的相机？"),
                isPresented: $showForgetConfirm,
                titleVisibility: .visible
            ) {
                Button(lang.t("Forget Camera", "忘记相机"), role: .destructive) {
                    manager.forgetCamera()
                }
                Button(lang.t("Cancel", "取消"), role: .cancel) {}
            } message: {
                Text(lang.t(
                    "Background auto-reconnect will stop until you pair again.",
                    "忘记后将停止后台自动重连，下次需要重新扫描配对。"
                ))
            }
        }
    }

    private var cameraPermissionsSection: some View {
        Section(lang.t("Camera & Permissions", "相机与权限")) {
            LabeledContent(lang.t("Saved Camera", "已保存相机")) {
                Text(manager.savedCameraName ?? lang.t("None", "无"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            LabeledContent(lang.t("Location Permission", "定位权限")) {
                HStack(spacing: 8) {
                    Text(LocationSyncService.authLabel(manager.locationAuth, in: lang))
                        .font(.subheadline)
                        .foregroundStyle(manager.locationAuth == .authorizedAlways ? .green : .orange)
                    if manager.locationAuth != .authorizedAlways {
                        Button(
                            manager.needsLocationSettings
                                ? lang.t("Settings", "去设置")
                                : lang.t("Grant", "授权")
                        ) {
                            manager.requestLocationPermission()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            if manager.savedCameraID != nil {
                Button(role: .destructive) {
                    showForgetConfirm = true
                } label: {
                    Text(lang.t("Forget Saved Camera", "忘记已保存相机"))
                }
            }
        }
    }

    private var cameraWifiTransferSection: some View {
        Section {
            Toggle(lang.t("5 GHz Camera Hotspot", "使用 5G 相机热点"), isOn: $manager.prefer5GHzHotspot)
            Toggle(
                lang.t("High-Speed Wireless Transfer", "高速无线传输"),
                isOn: Binding(
                    get: { galleryStore.preferHighSpeed },
                    set: { galleryStore.setHighSpeedMode($0) }
                )
            )
        } header: {
            Text(lang.t("Camera Wi-Fi & Transfer", "相机热点与传输"))
        } footer: {
            Text(lang.t(
                "5 GHz is enabled by default for faster photo transfers. Turn it off to use 2.4 GHz if your environment has interference (applies on next hotspot start). High-speed transfer accelerates preview loading and downloads.",
                "默认开启 5G 相机热点以获得更快的传输速率；如遇环境干扰可关闭改用 2.4G（下次开启热点生效）。高速无线传输可提升预览加载与原图下载速度。"
            ))
        }
    }

    private var galleryCollectionsSection: some View {
        Section {
            Toggle(lang.t("Auto-Copy on Favorite", "收藏时自动拷贝副本"), isOn: $galleryStore.autoCopyOnFavorite)
            if galleryStore.autoCopyOnFavorite {
                Picker(lang.t("Auto-Copy Format", "自动拷贝格式"), selection: $galleryStore.autoCopyPreferRAW) {
                    Text(lang.t("JPEG (Recommended)", "JPEG（推荐）")).tag(false)
                    Text(lang.t("RAW (.RW2)", "RAW (.RW2)")).tag(true)
                }
            }
        } header: {
            Text(lang.t("Collections", "收藏集"))
        } footer: {
            Text(lang.t(
                "Un-downloaded photos added to Favorites or Collections are automatically copied inside Luminol for offline viewing. Only tapping Download saves to Apple Photos.",
                "将未下载的照片加入收藏或收藏集时，会自动拷贝一份保存在 App 内供离线回看；只有点击「下载」才会存入系统相册。"
            ))
        }
    }

    private var galleryCacheSection: some View {
        Section {
            Toggle(
                lang.t("Keep Streamed Thumbnails", "保留已浏览缩略图"),
                isOn: Binding(
                    get: { galleryStore.keepStreamedThumbnails },
                    set: { newVal in
                        galleryStore.keepStreamedThumbnails = newVal
                        if !newVal && galleryStore.storageBreakdown.persistentThumbsBytes > 0 {
                            showDisableThumbsConfirm = true
                        }
                    }
                )
            )

            if galleryStore.keepStreamedThumbnails {
                Toggle(
                    lang.t("Save HD Thumbnails (1080p HEIC)", "保存高清缩略图（1080p HEIC）"),
                    isOn: $galleryStore.saveHDThumbnails
                )
            }

            LabeledContent(lang.t("Saved Thumbnails", "已保留缩略图")) {
                Text(formatByteCount64(galleryStore.storageBreakdown.persistentThumbsBytes))
                    .font(.system(.subheadline, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            LabeledContent(lang.t("In-App Collection Copies", "收藏集本地副本")) {
                Text(formatByteCount64(galleryStore.storageBreakdown.vaultOriginalsBytes))
                    .font(.system(.subheadline, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            LabeledContent(lang.t("Temporary Preview Cache", "临时预览缓存")) {
                Text(formatByteCount64(galleryStore.storageBreakdown.ephemeralCacheBytes))
                    .font(.system(.subheadline, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            if galleryStore.storageBreakdown.orphanedDeletedThumbCount > 0 {
                Button(role: .destructive) {
                    galleryStore.cleanOrphanedDeletedThumbnails()
                } label: {
                    Text(lang.t(
                        "Clean Deleted-Camera Thumbnails (\(galleryStore.storageBreakdown.orphanedDeletedThumbCount))",
                        "清理已删相机孤立缩略图 (\(galleryStore.storageBreakdown.orphanedDeletedThumbCount))"
                    ))
                }
            }

            Button(role: .destructive) {
                showClearCacheConfirm = true
            } label: {
                Text(lang.t("Clear Temporary Previews", "清空临时预览缓存"))
            }
            .disabled(galleryStore.storageBreakdown.ephemeralCacheBytes == 0)

            Button(role: .destructive) {
                showClearThumbsConfirm = true
            } label: {
                Text(lang.t("Clear Browsing Thumbnails", "清除浏览缩略图"))
            }
            .disabled(galleryStore.storageBreakdown.persistentThumbsBytes == 0)
        } header: {
            Text(lang.t("Gallery Storage & Cache", "相册存储与缓存"))
        } footer: {
            Text(lang.t(
                "Low-res thumbnails load first for instant browsing. When HD Thumbnails (1080p HEIC) is on, viewed or saved photos replace low-res thumbnails with 1620×1080 HEIC (~170 MB per 1,000 photos) without auto-eviction.",
                "浏览时先快速加载低清缩略图；开启「高清缩略图（1080p HEIC）」后，已查看或已保存的照片会自动替换为 1620×1080 HEIC（约 170 MB / 1000 张）并长期保留不自动删除。"
            ))
        }
    }

    private var appearanceLanguageSection: some View {
        Section(lang.t("Language", "语言")) {
            Picker(lang.t("App Language", "界面语言"), selection: $manager.appLanguage) {
                ForEach(AppLanguage.allCases) { opt in
                    Text(opt.optionTitle(in: lang)).tag(opt)
                }
            }
        }
    }

    private var developerSection: some View {
        Section {
            Toggle(lang.t("Debug Mode", "调试模式"), isOn: $manager.debugMode)

            if manager.debugMode {
                Button {
                    UIPasteboard.general.string = manager.exportLogsText()
                    copiedBanner = true
                    copyResetWork?.cancel()
                    let work = DispatchWorkItem { copiedBanner = false }
                    copyResetWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
                } label: {
                    Text(
                        copiedBanner ? lang.t("Copied Debug Dump!", "已复制调试日志！") : lang.t("Copy Debug Dump", "复制完整调试日志")
                    )
                }
            }
        } header: {
            Text(lang.t("Developer", "开发者"))
        } footer: {
            Text(lang.t(
                "When enabled, the Sync tab displays detailed BLE/GATT/GPS diagnostics, camera flags, and millisecond activity logs.",
                "开启后，「同步」页将显示 BLE/GATT/GPS 底层诊断、相机状态标志与毫秒级活动日志。"
            ))
        }
    }

    private var aboutSection: some View {
        let appVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        return Section(lang.t("About", "关于")) {
            LabeledContent(lang.t("Version", "版本")) {
                Text(appVer)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            LabeledContent(lang.t("Camera", "支持机型")) {
                Text("LUMIX DC-S5 / S5D")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Camera Scanner Sheet

private struct CameraScannerSheet: View {
    @EnvironmentObject private var manager: BLEGeotagManager
    @Binding var isPresented: Bool

    private var lang: AppLanguage { manager.appLanguage }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if manager.bluetoothState != .poweredOn {
                        HStack(spacing: 12) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(manager.phase.label(in: lang))
                                    .font(.subheadline.weight(.medium))
                                Text(lang.t(
                                    "Turn on Bluetooth and grant Bluetooth permission in iOS Settings.",
                                    "请打开蓝牙并在系统设置中授予蓝牙权限。"
                                ))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 6)
                    } else if manager.discoveredCameras.isEmpty {
                        HStack(spacing: 12) {
                            ProgressView()
                            VStack(alignment: .leading, spacing: 2) {
                                Text(lang.t("Searching for Luminol-S5...", "正在搜索 Luminol-S5..."))
                                    .font(.subheadline)
                                Text(lang.t(
                                    "Enable Luminol → Location Sync on your DC-S5.",
                                    "请在 DC-S5 的 Luminol 菜单中开启「蓝牙定位」。"
                                ))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 6)
                    } else {
                        ForEach(manager.discoveredCameras) { cam in
                            Button {
                                manager.selectAndConnect(cameraID: cam.id)
                                isPresented = false
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(cam.name)
                                            .font(.headline)
                                            .foregroundStyle(.primary)
                                        Text(cam.id.uuidString.prefix(13) + "...")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("\(cam.rssi) dBm")
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } header: {
                    Text(lang.t("Nearby Cameras", "附近的相机"))
                }
            }
            .navigationTitle(lang.t("Pair Camera", "配对相机"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(lang.t("Close", "关闭")) {
                        isPresented = false
                    }
                }
            }
        }
    }
}
