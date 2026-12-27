import Foundation
import Darwin

enum GalleryClientError: LocalizedError {
    case notConnected
    case connectFailed(String)
    case socketIO(Int32)
    case protocolError(String)
    case serverStatus(UInt8)
    case protectedOnCamera
    case cancelled
    case timeout

    var errorDescription: String? {
        let isZH = Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true
        func t(_ en: String, _ zh: String) -> String { isZH ? zh : en }
        switch self {
        case .notConnected:            return t("Not connected to camera", "未连接到相机")
        case .connectFailed:           return t("Unable to connect to camera", "无法连接到相机")
        case .socketIO:                return t("Network connection interrupted", "网络连接已中断")
        case .protocolError:           return t("Unexpected response from camera", "相机响应异常")
        case .protectedOnCamera:       return t("This photo is protected on the camera and cannot be deleted", "该照片已在相机中加锁保护，无法删除")
        case .serverStatus(let st):
            if st == GalleryProtocol.Status.busy.rawValue {
                return t("Camera is busy, please try again", "相机正忙，请稍后重试")
            }
            if st == GalleryProtocol.Status.protected.rawValue {
                return t("This photo is protected on the camera and cannot be deleted", "该照片已在相机中加锁保护，无法删除")
            }
            if st == GalleryProtocol.Status.unsup.rawValue {
                return t("Camera firmware does not support this operation", "当前相机固件不支持此操作")
            }
            return t("Camera could not complete the request", "相机无法完成该请求")
        case .cancelled:               return t("Transfer cancelled", "传输已取消")
        case .timeout:                 return t("Connection timed out", "连接超时")
        }
    }
}

/// Thread-safe TCP Control + High-Speed BUDP Data client for DC-S5 `galios.s5p`.
final class GalleryClient: @unchecked Sendable {
    private static let maxControlPayloadBytes = 65_536

    private let ioQueue = DispatchQueue(label: "com.lumimod.luminol.gallery.io", qos: .userInitiated)
    private let stateLock = NSLock()

    // Protected by `stateLock` (written on ioQueue; snapshotted safely from any thread)
    private var _tcpFD: Int32 = -1
    private var _budp: BUDPReceiver?
    private var _host: String = ""
    private var _localIPv4: UInt32 = 0
    private var _tcpPort: UInt16 = GalleryProtocol.defaultTCPPort
    private var _helloInfo: GalleryProtocol.HelloResponse?

    // ioQueue-confined framing state
    private var nextReqID: UInt16 = 1
    private var rxBuffer = Data()

    private final class TransferCancelToken: @unchecked Sendable {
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

    // Monotonic connection epoch (bumped on disconnect / forceAbort) + per-transfer cancel token
    private var connectionEpoch: UInt64 = 0
    private var suppressUnexpectedDisconnect = false
    private var activeTransferToken: TransferCancelToken?
    private var activeXferID: UInt32 = 0
    private var lastActiveXferID: UInt32 = 0

    private var _onUnexpectedDisconnect: (@Sendable () -> Void)?
    /// Invoked on a background queue when an unexpected TCP drop or framing error forces disconnect.
    var onUnexpectedDisconnect: (@Sendable () -> Void)? {
        get {
            stateLock.lock(); defer { stateLock.unlock() }
            return _onUnexpectedDisconnect
        }
        set {
            stateLock.lock()
            _onUnexpectedDisconnect = newValue
            stateLock.unlock()
        }
    }

    var isConnected: Bool {
        stateLock.lock()
        let ok = (_tcpFD >= 0 && _helloInfo != nil)
        stateLock.unlock()
        return ok
    }

    var host: String {
        stateLock.lock()
        let v = _host
        stateLock.unlock()
        return v
    }

    var helloInfo: GalleryProtocol.HelloResponse? {
        stateLock.lock()
        let v = _helloInfo
        stateLock.unlock()
        return v
    }

    var localIPv4: UInt32 {
        stateLock.lock()
        let v = _localIPv4
        stateLock.unlock()
        return v
    }

    /// Returns IPv4 addresses (`sin_addr.s_addr`, network byte order) of all active non-loopback,
    /// non-link-local `en*`, `bridge*`, or `ap*` interfaces (includes iPhone Personal Hotspot).
    static func currentWifiIPv4s() -> Set<UInt32> {
        var result: Set<UInt32> = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&ifaddr) == 0, let head = ifaddr else { return result }
        defer { freeifaddrs(head) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = head
        while let cur = ptr {
            defer { ptr = cur.pointee.ifa_next }
            let flags = Int32(cur.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let sa = cur.pointee.ifa_addr,
                  sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: cur.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") || name.hasPrefix("ap") else { continue }
            let ip = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            if ip != 0 && (UInt32(bigEndian: ip) >> 16) != 0xA9FE {
                result.insert(ip)
            }
        }
        return result
    }

    /// True if any active Wi-Fi IPv4 address belongs to the camera SoftAP subnet `192.168.54.0/24`.
    static func isAnyIPv4InCameraAPSubnet(_ ips: Set<UInt32>) -> Bool {
        for ip in ips {
            var addr = ip
            let match = withUnsafeBytes(of: &addr) { raw in
                raw[0] == 192 && raw[1] == 168 && raw[2] == 54
            }
            if match { return true }
        }
        return false
    }

    // MARK: - Connect / Disconnect

    func connect(
        host: String,
        port: UInt16 = GalleryProtocol.defaultTCPPort,
        preferHighSpeed: Bool = true,
        enterStandby: Bool = false
    ) async throws -> GalleryProtocol.HelloResponse {
        try await withCheckedThrowingContinuation { cont in
            ioQueue.async {
                do {
                    let info = try self.connectSync(
                        host: host,
                        port: port,
                        preferHighSpeed: preferHighSpeed,
                        enterStandby: enterStandby
                    )
                    cont.resume(returning: info)
                } catch {
                    self.disconnectSync(notifyUnexpected: false)
                    cont.resume(throwing: error)
                }
            }
        }
    }

    func disconnect() async {
        cancelActiveTransfer()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            ioQueue.async {
                self.disconnectSync(notifyUnexpected: false)
                cont.resume()
            }
        }
    }

    /// Immediately aborts the currently active BUDP/TCP preview/download by cancelling
    /// its token and firing 3x synthetic final SACKs (`base = 0xFFFFFFFF`) so DC-S5
    /// releases its BUDP TX slot in < 2 ms!
    func cancelActiveTransfer() {
        stateLock.lock()
        let tok = activeTransferToken
        tok?.cancel()
        let xid = activeXferID != 0 ? activeXferID : lastActiveXferID
        let b = _budp
        let camPort = _helloInfo?.cameraBUDPPort ?? 0
        let h = _host
        stateLock.unlock()

        if let b, camPort != 0, !h.isEmpty {
            b.cancelActive(xferID: xid, cameraHost: h, cameraBUDPPort: camPort)
        }
    }

    private func cancelTransfer(token: TransferCancelToken) {
        token.cancel()
        stateLock.lock()
        let isActive = (activeTransferToken === token)
        let xid = activeXferID != 0 ? activeXferID : lastActiveXferID
        let b = _budp
        let camPort = _helloInfo?.cameraBUDPPort ?? 0
        let h = _host
        stateLock.unlock()

        if isActive, let b, camPort != 0, !h.isEmpty {
            b.cancelActive(xferID: xid, cameraHost: h, cameraBUDPPort: camPort)
        }
    }

    /// Immediately unblocks any in-flight `poll()`/`recv()` on `ioQueue` via `shutdown(SHUT_RDWR)`
    /// while holding `stateLock` (zero FD-reuse race against `disconnectSync`), then tears down cleanly.
    func forceAbortConnection(notifyUnexpected: Bool = true) {
        stateLock.lock()
        connectionEpoch &+= 1
        activeTransferToken?.cancel()
        if !notifyUnexpected {
            suppressUnexpectedDisconnect = true
        }
        if _tcpFD >= 0 {
            _ = Darwin.shutdown(_tcpFD, SHUT_RDWR)
        }
        let xid = activeXferID != 0 ? activeXferID : lastActiveXferID
        let b = _budp
        let camPort = _helloInfo?.cameraBUDPPort ?? 0
        let h = _host
        stateLock.unlock()

        if let b, camPort != 0, !h.isEmpty {
            b.cancelActive(xferID: xid, cameraHost: h, cameraBUDPPort: camPort)
        }
        ioQueue.async {
            self.disconnectSync(notifyUnexpected: notifyUnexpected)
        }
    }

    // MARK: - High-Level RPCs

    func listItems(slot: GallerySlotFilter, forceRescan: Bool = false) async throws -> [CameraPhotoItem] {
        try await withCheckedThrowingContinuation { cont in
            ioQueue.async {
                do {
                    var all: [CameraPhotoItem] = []
                    var start: UInt32 = 0
                    var first = true
                    while true {
                        let reqID = self.allocReqID()
                        let payload = GalleryProtocol.encodeListPayload(
                            slot: UInt8(slot.rawValue),
                            forceRescan: first && forceRescan,
                            limit: 120,
                            startIndex: start
                        )
                        first = false
                        let frame = try self.sendAndWaitResponse(
                            cmd: .list, reqID: reqID, payload: payload, expected: .list, timeoutSec: 12.0
                        )
                        guard let parsed = GalleryProtocol.decodeListResponse(frame.payload) else {
                            throw GalleryClientError.protocolError("Invalid RSP_LIST")
                        }
                        all.append(contentsOf: parsed.items)
                        start += UInt32(parsed.items.count)
                        if parsed.items.isEmpty || start >= parsed.total { break }
                    }
                    cont.resume(returning: all)
                } catch {
                    self.handleFatalIfNeeded(error)
                    cont.resume(throwing: error)
                }
            }
        }
    }

    func fetchMetadata(objID: UInt32) async throws -> PhotoExifMetadata {
        try await withCheckedThrowingContinuation { cont in
            ioQueue.async {
                do {
                    let reqID = self.allocReqID()
                    let payload = GalleryProtocol.encodeMetaPayload(objID: objID)
                    let frame = try self.sendAndWaitResponse(
                        cmd: .meta, reqID: reqID, payload: payload, expected: .meta, timeoutSec: 5.0
                    )
                    guard let exif = GalleryProtocol.decodeExifInfo(frame.payload) else {
                        throw GalleryClientError.protocolError("Invalid RSP_META")
                    }
                    cont.resume(returning: exif)
                } catch {
                    self.handleFatalIfNeeded(error)
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Fetch up to 24 thumbnails in a single zero-copy BUDP burst!
    func fetchThumbBatch(objIDs: [UInt32]) async throws -> (items: [(objID: UInt32, jpegData: Data)], speedMBps: Double) {
        let token = TransferCancelToken()
        let startEpoch = currentConnectionEpoch()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                ioQueue.async {
                    var reqID: UInt16 = 0
                    var sentToServer = false
                    self.setActiveTransferToken(token)
                    defer { self.clearActiveTransferToken(token) }
                    do {
                        try self.checkNotCancelled(token: token, sinceConn: startEpoch)
                        let payload = GalleryProtocol.encodeThumbBatchPayload(objIDs: objIDs)
                        var frame: GalleryProtocol.Frame? = nil
                        for attempt in 0..<4 {
                            try self.checkNotCancelled(token: token, sinceConn: startEpoch)
                            reqID = self.allocReqID()
                            sentToServer = true
                            do {
                                frame = try self.sendAndWaitResponse(
                                    cmd: .thumbBatch,
                                    reqID: reqID,
                                    payload: payload,
                                    expected: .thumbBatch,
                                    timeoutSec: 8.0,
                                    cancelToken: token,
                                    cancelConnEpoch: startEpoch
                                )
                                break
                            } catch GalleryClientError.serverStatus(let st) {
                                sentToServer = false
                                if st == GalleryProtocol.Status.busy.rawValue && attempt < 3 {
                                    try self.sleepCancelable(milliseconds: 25, token: token, sinceConn: startEpoch)
                                } else {
                                    throw GalleryClientError.serverStatus(st)
                                }
                            }
                        }
                        guard let frame, let rsp = GalleryProtocol.decodeThumbBatchResponse(frame.payload) else {
                            throw GalleryClientError.protocolError("Invalid RSP_THUMB_BATCH")
                        }
                        guard rsp.status == GalleryProtocol.Status.ok.rawValue else {
                            sentToServer = false
                            throw GalleryClientError.serverStatus(rsp.status)
                        }
                        if rsp.totalBytes == 0 {
                            sentToServer = false
                            cont.resume(returning: ([], 0))
                            return
                        }

                        let (blob, speed) = try self.receiveSingleTransfer(
                            reqID: reqID,
                            xferID: rsp.xferID,
                            totalBytes: Int(rsp.totalBytes),
                            transport: rsp.transport,
                            token: token,
                            startConnEpoch: startEpoch,
                            onProgress: nil
                        )
                        sentToServer = false
                        let unpacked = GalleryProtocol.unpackThumbBatchBlob(blob)
                        cont.resume(returning: (unpacked, speed))
                    } catch {
                        if sentToServer {
                            try? self.sendCancelFrameSync(reqID: reqID)
                        }
                        self.handleFatalIfNeeded(error)
                        cont.resume(throwing: self.isCancelled(token: token, sinceConn: startEpoch) ? GalleryClientError.cancelled : error)
                    }
                }
            }
        } onCancel: {
            self.cancelTransfer(token: token)
        }
    }

    /// Stream an asset (Preview / small JPEG) into memory over pipelined double-buffered BUDP
    /// (or TCP fallback), invoking `onStreamUpdate(fullPrefixData, receivedBytes, totalBytes, speedMBps)`.
    func streamAsset(
        objID: UInt32,
        kind: GalleryProtocol.AssetKind,
        emitPrefixData: Bool,
        preemptOnBusy: Bool = true,
        onStreamUpdate: @escaping @Sendable (_ prefixData: Data?, _ receivedBytes: Int, _ totalBytes: Int, _ speedMBps: Double) -> Void
    ) async throws -> (data: Data, speedMBps: Double, deliveredKind: GalleryProtocol.AssetKind, expectedSize: Int) {
        let token = TransferCancelToken()
        let startEpoch = currentConnectionEpoch()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                ioQueue.async {
                    self.setActiveTransferToken(token)
                    defer { self.clearActiveTransferToken(token) }
                    do {
                        var full = Data()
                        let result = try self.streamAssetInternal(
                            objID: objID,
                            kind: kind,
                            token: token,
                            startConnEpoch: startEpoch,
                            preemptOnBusy: preemptOnBusy,
                            prepareSink: { totalSize in
                                guard totalSize >= 0 && totalSize <= 64 * 1024 * 1024 else {
                                    throw GalleryClientError.protocolError("In-memory asset too large (\(totalSize) B)")
                                }
                                full.reserveCapacity(totalSize)
                            },
                            writeChunk: { chunk, offset, totalSize, mbps, emitProgress in
                                full.append(chunk)
                                guard emitProgress else { return }
                                let snapshot: Data? = (emitPrefixData && offset < totalSize) ? full : nil
                                onStreamUpdate(snapshot, offset, totalSize, mbps)
                            },
                            onProgressOnly: { received, totalSize, mbps in
                                onStreamUpdate(nil, received, totalSize, mbps)
                            }
                        )
                        cont.resume(returning: (full, result.speedMBps, result.deliveredKind, result.expectedSize))
                    } catch {
                        self.handleFatalIfNeeded(error)
                        cont.resume(throwing: self.isCancelled(token: token, sinceConn: startEpoch) ? GalleryClientError.cancelled : error)
                    }
                }
            }
        } onCancel: {
            self.cancelTransfer(token: token)
        }
    }

    /// Stream a full-resolution JPEG, RAW (.RW2), or 4K Video (.MP4/.MOV) directly to disk
    /// with constant ~1 MB RAM footprint (zero Jetsam OOM risk on multi-GB downloads).
    func streamAssetToFile(
        objID: UInt32,
        kind: GalleryProtocol.AssetKind,
        destinationURL: URL,
        preemptOnBusy: Bool = true,
        onProgress: @escaping @Sendable (_ receivedBytes: Int, _ totalBytes: Int, _ speedMBps: Double) -> Void
    ) async throws -> Double {
        let token = TransferCancelToken()
        let startEpoch = currentConnectionEpoch()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                ioQueue.async {
                    self.setActiveTransferToken(token)
                    defer { self.clearActiveTransferToken(token) }
                    var handle: FileHandle? = nil
                    do {
                        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
                        let fh = try FileHandle(forWritingTo: destinationURL)
                        handle = fh
                        let result = try self.streamAssetInternal(
                            objID: objID,
                            kind: kind,
                            token: token,
                            startConnEpoch: startEpoch,
                            preemptOnBusy: preemptOnBusy,
                            prepareSink: { _ in },
                            writeChunk: { chunk, offset, totalSize, mbps, emitProgress in
                                try fh.write(contentsOf: chunk)
                                if emitProgress {
                                    onProgress(offset, totalSize, mbps)
                                }
                            },
                            onProgressOnly: { received, totalSize, mbps in
                                onProgress(received, totalSize, mbps)
                            }
                        )
                        try fh.close()
                        handle = nil
                        cont.resume(returning: result.speedMBps)
                    } catch {
                        try? handle?.close()
                        try? FileManager.default.removeItem(at: destinationURL)
                        self.handleFatalIfNeeded(error)
                        cont.resume(throwing: self.isCancelled(token: token, sinceConn: startEpoch) ? GalleryClientError.cancelled : error)
                    }
                }
            }
        } onCancel: {
            self.cancelTransfer(token: token)
        }
    }

    func setHighSpeedPerf(_ enabled: Bool) async throws -> Bool {
        try await withCheckedThrowingContinuation { cont in
            ioQueue.async {
                do {
                    let reqID = self.allocReqID()
                    let frame = try self.sendAndWaitResponse(
                        cmd: .setPerf,
                        reqID: reqID,
                        payload: GalleryProtocol.encodeSetPerfPayload(highSpeed: enabled),
                        expected: .perf,
                        timeoutSec: 4.0
                    )
                    let active = frame.payload.count >= 2 && frame.payload[frame.payload.startIndex + 1] != 0
                    cont.resume(returning: active)
                } catch {
                    self.handleFatalIfNeeded(error)
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Sends a 44-byte verified delete request (`GAL_CMD_DELETE`) matching exact
    /// `(objID, slotIndex, mediaType, jpgSize, rawSize, dirName, stem)` on camera.
    /// Rejects protected (`S5_DIR_ATTR_RDONLY`) files safely.
    func deleteCameraItem(
        _ item: CameraPhotoItem,
        mask: GalleryProtocol.DeleteMask = .all
    ) async throws -> GalleryProtocol.DeleteResponse {
        try await withCheckedThrowingContinuation { cont in
            ioQueue.async {
                do {
                    let reqID = self.allocReqID()
                    let payload = GalleryProtocol.encodeDeletePayload(item: item, mask: mask)
                    let frame = try self.sendAndWaitResponse(
                        cmd: .delete,
                        reqID: reqID,
                        payload: payload,
                        expected: .delete,
                        timeoutSec: 8.0
                    )
                    guard let rsp = GalleryProtocol.decodeDeleteResponse(frame.payload) else {
                        throw GalleryClientError.protocolError("Invalid RSP_DELETE")
                    }
                    guard rsp.status == GalleryProtocol.Status.ok.rawValue else {
                        if rsp.status == GalleryProtocol.Status.protected.rawValue {
                            throw GalleryClientError.protectedOnCamera
                        }
                        throw GalleryClientError.serverStatus(rsp.status)
                    }
                    cont.resume(returning: rsp)
                } catch GalleryClientError.serverStatus(let st)
                    where st == GalleryProtocol.Status.protected.rawValue {
                    cont.resume(throwing: GalleryClientError.protectedOnCamera)
                } catch {
                    self.handleFatalIfNeeded(error)
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Lightweight heartbeat probe (`GAL_CMD_PING` -> `GAL_RSP_PONG`).
    func ping(timeoutSec: Double = 2.0) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            ioQueue.async {
                do {
                    let reqID = self.allocReqID()
                    _ = try self.sendAndWaitResponse(
                        cmd: .ping,
                        reqID: reqID,
                        payload: Data(),
                        expected: .pong,
                        timeoutSec: timeoutSec
                    )
                    cont.resume()
                } catch {
                    self.handleFatalIfNeeded(error)
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Lightweight live-sync status poll (`GAL_CMD_POLL_STATUS`, 16-byte response).
    func pollStatus() async throws -> GalleryProtocol.StatusResponse {
        try await withCheckedThrowingContinuation { cont in
            ioQueue.async {
                do {
                    let reqID = self.allocReqID()
                    let frame = try self.sendAndWaitResponse(
                        cmd: .pollStatus,
                        reqID: reqID,
                        payload: Data(),
                        expected: .status,
                        timeoutSec: 3.0
                    )
                    guard let rsp = GalleryProtocol.decodeStatusResponse(frame.payload) else {
                        throw GalleryClientError.protocolError("Invalid RSP_STATUS")
                    }
                    cont.resume(returning: rsp)
                } catch {
                    self.handleFatalIfNeeded(error)
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Request soft screen + LiveView/CMOS standby (or wake) while keeping Wi-Fi active.
    func setCameraStandby(_ enabled: Bool) async throws -> GalleryProtocol.StandbyResponse {
        try await withCheckedThrowingContinuation { cont in
            ioQueue.async {
                do {
                    let reqID = self.allocReqID()
                    let frame = try self.sendAndWaitResponse(
                        cmd: .setStandby,
                        reqID: reqID,
                        payload: GalleryProtocol.encodeSetStandbyPayload(enabled: enabled),
                        expected: .standby,
                        timeoutSec: 4.0
                    )
                    guard let rsp = GalleryProtocol.decodeStandbyResponse(frame.payload) else {
                        throw GalleryClientError.protocolError("Invalid RSP_STANDBY")
                    }
                    cont.resume(returning: rsp)
                } catch {
                    self.handleFatalIfNeeded(error)
                    cont.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Sync Helpers (ioQueue only)

    private func streamAssetInternal(
        objID: UInt32,
        kind: GalleryProtocol.AssetKind,
        token: TransferCancelToken,
        startConnEpoch: UInt64,
        preemptOnBusy: Bool,
        prepareSink: (Int) throws -> Void,
        writeChunk: (_ chunk: Data, _ totalReceived: Int, _ totalSize: Int, _ speedMBps: Double, _ emitProgress: Bool) throws -> Void,
        onProgressOnly: @escaping (_ totalReceived: Int, _ totalSize: Int, _ speedMBps: Double) -> Void
    ) throws -> (speedMBps: Double, deliveredKind: GalleryProtocol.AssetKind, expectedSize: Int) {
        try checkNotCancelled(token: token, sinceConn: startConnEpoch)
        let payload = GalleryProtocol.encodeGetAssetPayload(objID: objID, kind: kind)
        var frame: GalleryProtocol.Frame? = nil
        var reqID: UInt16 = 0
        var sentToServer = false
        var completed = false

        // Always unwind any armed or mid-wait transfer on camera if we leave before completion.
        defer {
            setActiveXfer(0)
            if sentToServer && !completed {
                try? sendCancelFrameSync(reqID: reqID)
            }
        }

        let preemptDeadline = CFAbsoluteTimeGetCurrent() + 3.5
        var backoffMs: Int = 20
        while true {
            try checkNotCancelled(token: token, sinceConn: startConnEpoch)
            reqID = allocReqID()
            sentToServer = true
            do {
                frame = try sendAndWaitResponse(
                    cmd: .getAsset,
                    reqID: reqID,
                    payload: payload,
                    expected: .assetMeta,
                    timeoutSec: 8.0,
                    cancelToken: token,
                    cancelConnEpoch: startConnEpoch
                )
                break
            } catch GalleryClientError.serverStatus(let st) {
                sentToServer = false
                if st == GalleryProtocol.Status.busy.rawValue,
                   preemptOnBusy,
                   CFAbsoluteTimeGetCurrent() < preemptDeadline {
                    try? sendCancelFrameSync(reqID: reqID)
                    let snap = snapshotConnection()
                    let staleXid = currentActiveOrLastXferID()
                    if let b = snap.budp, let camPort = snap.hello?.cameraBUDPPort, camPort != 0, !snap.host.isEmpty {
                        b.sendCancelSACKs(xferID: staleXid, cameraHost: snap.host, cameraBUDPPort: camPort)
                    }
                    try sleepCancelable(milliseconds: backoffMs, token: token, sinceConn: startConnEpoch)
                    backoffMs = min(50, backoffMs + 10)
                } else {
                    throw GalleryClientError.serverStatus(st)
                }
            }
        }
        guard let frame, let meta = GalleryProtocol.decodeAssetMetaResponse(frame.payload) else {
            throw GalleryClientError.protocolError("Invalid RSP_ASSET_META")
        }
        guard meta.status == GalleryProtocol.Status.ok.rawValue else {
            sentToServer = false
            throw GalleryClientError.serverStatus(meta.status)
        }

        try checkNotCancelled(token: token, sinceConn: startConnEpoch)
        let totalSize = Int(meta.totalSize)
        try prepareSink(totalSize)
        let tStart = CFAbsoluteTimeGetCurrent()

        let snap = snapshotConnection()
        snap.budp?.drainStale()
        snap.budp?.resetCancel()
        setActiveXfer(meta.baseXferID)
        try checkNotCancelled(token: token, sinceConn: startConnEpoch)

        try sendFrameSync(
            type: GalleryProtocol.Cmd.streamGo.rawValue,
            reqID: reqID,
            payload: GalleryProtocol.encodeStreamGoPayload(baseXferID: meta.baseXferID)
        )

        var totalWritten = 0
        if meta.transport == .budp, let b = snap.budp, let camPort = snap.hello?.cameraBUDPPort, camPort != 0 {
            for chunkIdx in 0..<Int(meta.totalChunks) {
                if totalWritten >= totalSize { break }
                try checkNotCancelled(token: token, sinceConn: startConnEpoch)
                let chunkXid = meta.baseXferID &+ UInt32(chunkIdx)
                setActiveXfer(chunkXid)

                let targetChunkLen: Int
                if chunkIdx == 0 {
                    targetChunkLen = min(Int(meta.firstChunkSize), totalSize - totalWritten)
                } else {
                    targetChunkLen = min(Int(meta.nextChunkSize), totalSize - totalWritten)
                }
                guard targetChunkLen > 0 else {
                    throw GalleryClientError.protocolError("Invalid chunk size (\(targetChunkLen))")
                }

                let baseOffset = totalWritten
                let (chunkData, _) = try b.receiveBlock(
                    xferID: chunkXid,
                    expectedLen: targetChunkLen,
                    cameraHost: snap.host,
                    cameraBUDPPort: camPort,
                    timeoutSec: 8.0,
                    progressStepBytes: 256 * 1024,
                    onContiguous: { _, contigLen in
                        let nowBytes = baseOffset + contigLen
                        let dt = max(0.001, CFAbsoluteTimeGetCurrent() - tStart)
                        let mbps = (Double(nowBytes) / 1_048_576.0) / dt
                        onProgressOnly(nowBytes, totalSize, mbps)
                    }
                )

                totalWritten += chunkData.count
                let dt = max(0.001, CFAbsoluteTimeGetCurrent() - tStart)
                let mbps = (Double(totalWritten) / 1_048_576.0) / dt
                try writeChunk(chunkData, totalWritten, totalSize, mbps, true)
            }
        } else {
            // TCP fallback streaming (EVT_TCP_CHUNK + EVT_CHUNK_DONE)
            var lastEmit = 0
            var sawChunkDone = false
            while totalWritten < totalSize {
                try checkNotCancelled(token: token, sinceConn: startConnEpoch)
                let f = try readNextFrameSync(timeoutSec: 8.0, cancelToken: token, cancelConnEpoch: startConnEpoch)
                guard f.reqID == reqID else { continue }
                if f.type == GalleryProtocol.Rsp.tcpChunk.rawValue, f.payload.count > 8 {
                    let slice = f.payload.subdata(in: (f.payload.startIndex + 8)..<f.payload.endIndex)
                    guard totalWritten + slice.count <= totalSize else {
                        throw GalleryClientError.protocolError("TCP chunk overflow (\(totalWritten + slice.count)/\(totalSize))")
                    }
                    totalWritten += slice.count
                    let dt = max(0.001, CFAbsoluteTimeGetCurrent() - tStart)
                    let mbps = (Double(totalWritten) / 1_048_576.0) / dt
                    let shouldEmit = (totalWritten - lastEmit >= 48 * 1024 || totalWritten >= totalSize)
                    if shouldEmit { lastEmit = totalWritten }
                    try writeChunk(slice, totalWritten, totalSize, mbps, shouldEmit)
                } else if f.type == GalleryProtocol.Rsp.chunkDone.rawValue {
                    sawChunkDone = true
                    if f.payload.count >= 8 {
                        let st = UInt8(GalleryProtocol.readU32LE(f.payload, at: 4) & 0xFF)
                        if st != GalleryProtocol.Status.ok.rawValue {
                            throw GalleryClientError.serverStatus(st)
                        }
                    }
                    break
                } else if f.type == GalleryProtocol.Rsp.error.rawValue {
                    let st = f.payload.first ?? GalleryProtocol.Status.ioError.rawValue
                    throw GalleryClientError.serverStatus(st)
                }
            }
            if !sawChunkDone && totalWritten >= totalSize {
                _ = try? readNextFrameSync(timeoutSec: 0.25, cancelToken: token, cancelConnEpoch: startConnEpoch)
            }
        }

        completed = true
        guard totalSize == 0 || totalWritten == totalSize else {
            throw GalleryClientError.protocolError("Incomplete transfer (\(totalWritten)/\(totalSize) B)")
        }
        let totalElapsed = max(0.001, CFAbsoluteTimeGetCurrent() - tStart)
        return ((Double(totalWritten) / 1_048_576.0) / totalElapsed, meta.assetKind, totalSize)
    }

    private func connectSync(
        host: String,
        port: UInt16,
        preferHighSpeed: Bool,
        enterStandby: Bool
    ) throws -> GalleryProtocol.HelloResponse {
        disconnectSync(notifyUnexpected: false)
        guard var addr = BUDPReceiver.makeAddr(host: host, port: port) else {
            throw GalleryClientError.connectFailed("Invalid IPv4: \(host)")
        }

        let s = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard s >= 0 else { throw GalleryClientError.socketIO(errno) }
        stateLock.lock()
        _tcpFD = s
        stateLock.unlock()
        defer {
            if self.helloInfo == nil {
                self.disconnectSync(notifyUnexpected: false)
            }
        }

        var one: Int32 = 1
        var keepIdle: Int32 = 5
        var keepIntvl: Int32 = 3
        var keepCnt: Int32 = 3
        _ = setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(s, SOL_SOCKET, SO_KEEPALIVE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(s, IPPROTO_TCP, TCP_KEEPALIVE, &keepIdle, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(s, IPPROTO_TCP, TCP_KEEPINTVL, &keepIntvl, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(s, IPPROTO_TCP, TCP_KEEPCNT, &keepCnt, socklen_t(MemoryLayout<Int32>.size))

        let origFlags = fcntl(s, F_GETFL, 0)
        _ = fcntl(s, F_SETFL, origFlags | O_NONBLOCK)

        let crc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if crc < 0 && errno != EINPROGRESS {
            throw GalleryClientError.connectFailed("errno \(errno)")
        }
        if crc < 0 {
            let connDeadline = CFAbsoluteTimeGetCurrent() + 3.0
            while true {
                let remSec = connDeadline - CFAbsoluteTimeGetCurrent()
                guard remSec > 0 else {
                    throw GalleryClientError.connectFailed("Timed out")
                }
                var pfd = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
                let pr = Darwin.poll(&pfd, 1, Int32(max(1.0, remSec * 1000.0)))
                if pr > 0 { break }
                if pr < 0 && errno == EINTR { continue }
                throw GalleryClientError.connectFailed(pr == 0 ? "Timed out" : "errno \(errno)")
            }
            var soErr: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            _ = getsockopt(s, SOL_SOCKET, SO_ERROR, &soErr, &soLen)
            guard soErr == 0 else {
                throw GalleryClientError.connectFailed("errno \(soErr)")
            }
        }

        var localAddr = sockaddr_in()
        var localLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let localIP: UInt32
        if withUnsafeMutablePointer(to: &localAddr, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(s, $0, &localLen)
            }
        }) == 0 {
            localIP = localAddr.sin_addr.s_addr
        } else {
            localIP = 0
        }

        let receiver = try BUDPReceiver()
        stateLock.lock()
        _tcpFD = s
        _budp = receiver
        _host = host
        _localIPv4 = localIP
        _tcpPort = port
        suppressUnexpectedDisconnect = false
        stateLock.unlock()
        rxBuffer.removeAll(keepingCapacity: true)

        var cliFlags: GalleryProtocol.ClientFlags = [.useBUDP]
        if preferHighSpeed { cliFlags.insert(.reqHighSpeed) }
        if enterStandby { cliFlags.insert(.enterStandby) }
        let reqID = allocReqID()
        let frame = try sendAndWaitResponse(
            cmd: .hello,
            reqID: reqID,
            payload: GalleryProtocol.encodeHelloPayload(clientBUDPPort: receiver.localPort, flags: cliFlags),
            expected: .hello,
            timeoutSec: 8.0
        )
        guard let info = GalleryProtocol.decodeHelloResponse(frame.payload) else {
            throw GalleryClientError.protocolError("Invalid RSP_HELLO")
        }
        stateLock.lock()
        _helloInfo = info
        stateLock.unlock()
        if info.supportsBUDP {
            receiver.sendPunch(cameraHost: host, cameraBUDPPort: info.cameraBUDPPort)
        }
        return info
    }

    private func disconnectSync(notifyUnexpected: Bool) {
        stateLock.lock()
        let fdToClose = _tcpFD
        let budpToClose = _budp
        let wasConnected = (_tcpFD >= 0 && _helloInfo != nil)
        let shouldNotify = notifyUnexpected && wasConnected && !suppressUnexpectedDisconnect
        let callback = _onUnexpectedDisconnect
        connectionEpoch &+= 1
        activeTransferToken?.cancel()
        suppressUnexpectedDisconnect = false
        _tcpFD = -1
        _budp = nil
        _helloInfo = nil
        _localIPv4 = 0
        activeXferID = 0
        lastActiveXferID = 0
        if fdToClose >= 0 {
            Darwin.close(fdToClose)
        }
        stateLock.unlock()

        budpToClose?.close()
        rxBuffer.removeAll(keepingCapacity: false)

        if shouldNotify {
            callback?()
        }
    }

    private func handleFatalIfNeeded(_ error: Error) {
        switch error {
        case GalleryClientError.notConnected,
             GalleryClientError.socketIO,
             GalleryClientError.protocolError:
            disconnectSync(notifyUnexpected: true)
        default:
            break
        }
    }

    private func receiveSingleTransfer(
        reqID: UInt16,
        xferID: UInt32,
        totalBytes: Int,
        transport: GalleryProtocol.TransportMode,
        token: TransferCancelToken,
        startConnEpoch: UInt64,
        onProgress: ((Int, Int) -> Void)?
    ) throws -> (Data, Double) {
        try checkNotCancelled(token: token, sinceConn: startConnEpoch)
        let snap = snapshotConnection()
        snap.budp?.drainStale()
        snap.budp?.resetCancel()
        setActiveXfer(xferID)
        defer { setActiveXfer(0) }
        try checkNotCancelled(token: token, sinceConn: startConnEpoch)

        try sendFrameSync(
            type: GalleryProtocol.Cmd.streamGo.rawValue,
            reqID: reqID,
            payload: GalleryProtocol.encodeStreamGoPayload(baseXferID: xferID)
        )

        if transport == .budp, let b = snap.budp, let camPort = snap.hello?.cameraBUDPPort, camPort != 0 {
            let (data, stats) = try b.receiveBlock(
                xferID: xferID,
                expectedLen: totalBytes,
                cameraHost: snap.host,
                cameraBUDPPort: camPort,
                timeoutSec: 8.0,
                progressStepBytes: 64 * 1024,
                onContiguous: { _, c in onProgress?(c, totalBytes) }
            )
            return (data, stats.speedMBps)
        }

        // TCP fallback
        let t0 = CFAbsoluteTimeGetCurrent()
        var out = Data()
        guard totalBytes >= 0 && totalBytes <= 64 * 1024 * 1024 else {
            throw GalleryClientError.protocolError("Invalid TCP transfer size (\(totalBytes) B)")
        }
        out.reserveCapacity(totalBytes)
        var sawChunkDone = false
        while out.count < totalBytes {
            try checkNotCancelled(token: token, sinceConn: startConnEpoch)
            let f = try readNextFrameSync(timeoutSec: 8.0, cancelToken: token, cancelConnEpoch: startConnEpoch)
            guard f.reqID == reqID else { continue }
            if f.type == GalleryProtocol.Rsp.tcpChunk.rawValue, f.payload.count > 8 {
                let slice = f.payload.subdata(in: (f.payload.startIndex + 8)..<f.payload.endIndex)
                guard out.count + slice.count <= totalBytes else {
                    throw GalleryClientError.protocolError("TCP chunk overflow (\(out.count + slice.count)/\(totalBytes))")
                }
                out.append(slice)
                onProgress?(out.count, totalBytes)
            } else if f.type == GalleryProtocol.Rsp.chunkDone.rawValue {
                sawChunkDone = true
                break
            } else if f.type == GalleryProtocol.Rsp.error.rawValue {
                throw GalleryClientError.serverStatus(f.payload.first ?? 4)
            }
        }
        if !sawChunkDone {
            _ = try? readNextFrameSync(timeoutSec: 0.2, cancelToken: token, cancelConnEpoch: startConnEpoch)
        }
        let dt = max(0.001, CFAbsoluteTimeGetCurrent() - t0)
        return (out, (Double(out.count) / 1_048_576.0) / dt)
    }

    private func sendAndWaitResponse(
        cmd: GalleryProtocol.Cmd,
        reqID: UInt16,
        payload: Data,
        expected: GalleryProtocol.Rsp,
        timeoutSec: Double,
        cancelToken: TransferCancelToken? = nil,
        cancelConnEpoch: UInt64? = nil
    ) throws -> GalleryProtocol.Frame {
        try sendFrameSync(type: cmd.rawValue, reqID: reqID, payload: payload)
        let deadline = CFAbsoluteTimeGetCurrent() + timeoutSec
        while true {
            if let token = cancelToken, let epoch = cancelConnEpoch {
                try checkNotCancelled(token: token, sinceConn: epoch)
            }
            let rem = deadline - CFAbsoluteTimeGetCurrent()
            guard rem > 0 else { throw GalleryClientError.timeout }
            let frame = try readNextFrameSync(timeoutSec: rem, cancelToken: cancelToken, cancelConnEpoch: cancelConnEpoch)
            if frame.type == GalleryProtocol.Rsp.error.rawValue && frame.reqID == reqID {
                throw GalleryClientError.serverStatus(frame.payload.first ?? GalleryProtocol.Status.ioError.rawValue)
            }
            if frame.type == expected.rawValue && frame.reqID == reqID {
                return frame
            }
            // Ignore stale asynchronous events from previously cancelled transfers
        }
    }

    private func sendCancelFrameSync(reqID: UInt16) throws {
        try sendFrameSync(type: GalleryProtocol.Cmd.cancel.rawValue, reqID: reqID, payload: Data())
    }

    private func sendFrameSync(type: UInt8, reqID: UInt16, payload: Data) throws {
        let fd = currentTCPFD()
        guard fd >= 0 else { throw GalleryClientError.notConnected }
        let frame = GalleryProtocol.encodeFrame(type: type, reqID: reqID, payload: payload)
        try frame.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var sent = 0
            let deadline = CFAbsoluteTimeGetCurrent() + 5.0
            while sent < frame.count {
                let n = Darwin.send(fd, base + sent, frame.count - sent, 0)
                if n > 0 {
                    sent += n
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                    let remSec = deadline - CFAbsoluteTimeGetCurrent()
                    guard remSec > 0 else { throw GalleryClientError.timeout }
                    let remMs = Int32(max(1.0, remSec * 1000.0))
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let pr = Darwin.poll(&pfd, 1, min(remMs, 200))
                    if pr < 0 && errno != EINTR { throw GalleryClientError.socketIO(errno) }
                    if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                        throw GalleryClientError.notConnected
                    }
                } else {
                    throw GalleryClientError.socketIO(n == 0 ? EPIPE : errno)
                }
            }
        }
    }

    private func readNextFrameSync(timeoutSec: Double, cancelToken: TransferCancelToken? = nil, cancelConnEpoch: UInt64? = nil) throws -> GalleryProtocol.Frame {
        let fd = currentTCPFD()
        guard fd >= 0 else { throw GalleryClientError.notConnected }
        let deadline = CFAbsoluteTimeGetCurrent() + timeoutSec
        var tmp = [UInt8](repeating: 0, count: 8192)
        let pollSliceMs: Double = (cancelToken != nil || cancelConnEpoch != nil) ? 20.0 : 200.0

        while true {
            if let token = cancelToken, let epoch = cancelConnEpoch {
                try checkNotCancelled(token: token, sinceConn: epoch)
            }
            if rxBuffer.count >= GalleryProtocol.frameHeaderSize {
                guard let hdr = GalleryProtocol.decodeHeader(rxBuffer) else {
                    throw GalleryClientError.protocolError("Bad frame magic")
                }
                guard Int(hdr.payloadLen) <= Self.maxControlPayloadBytes else {
                    throw GalleryClientError.protocolError("Frame payload too large (\(hdr.payloadLen))")
                }
                let total = GalleryProtocol.frameHeaderSize + Int(hdr.payloadLen)
                if rxBuffer.count >= total {
                    let payload = rxBuffer.subdata(in: GalleryProtocol.frameHeaderSize..<total)
                    rxBuffer.removeSubrange(0..<total)
                    return GalleryProtocol.Frame(type: hdr.type, flags: hdr.flags, reqID: hdr.reqID, payload: payload)
                }
            }

            let remSec = deadline - CFAbsoluteTimeGetCurrent()
            guard remSec > 0 else { throw GalleryClientError.timeout }

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, Int32(max(1.0, min(remSec * 1000.0, pollSliceMs))))
            if pr > 0 {
                if (pfd.revents & Int16(POLLNVAL | POLLERR)) != 0 {
                    throw GalleryClientError.notConnected
                }
                let nr = Darwin.recv(fd, &tmp, tmp.count, 0)
                if nr > 0 {
                    rxBuffer.append(contentsOf: tmp[0..<nr])
                } else if nr == 0 {
                    throw GalleryClientError.notConnected
                } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                    throw GalleryClientError.socketIO(errno)
                }
            } else if pr < 0 && errno != EINTR {
                throw GalleryClientError.socketIO(errno)
            }
        }
    }

    private func allocReqID() -> UInt16 {
        let r = nextReqID
        nextReqID = (nextReqID == UInt16.max) ? 1 : (nextReqID + 1)
        return r
    }

    private func currentTCPFD() -> Int32 {
        stateLock.lock()
        let v = _tcpFD
        stateLock.unlock()
        return v
    }

    private func snapshotConnection() -> (host: String, budp: BUDPReceiver?, hello: GalleryProtocol.HelloResponse?) {
        stateLock.lock()
        let s = (_host, _budp, _helloInfo)
        stateLock.unlock()
        return s
    }

    private func setActiveXfer(_ xid: UInt32) {
        stateLock.lock()
        activeXferID = xid
        if xid != 0 {
            lastActiveXferID = xid
        }
        stateLock.unlock()
    }

    private func currentActiveOrLastXferID() -> UInt32 {
        stateLock.lock()
        let v = activeXferID != 0 ? activeXferID : lastActiveXferID
        stateLock.unlock()
        return v
    }

    private func sleepCancelable(milliseconds: Int, token: TransferCancelToken, sinceConn epoch: UInt64) throws {
        var remaining = milliseconds
        while remaining > 0 {
            try checkNotCancelled(token: token, sinceConn: epoch)
            let step = min(15, remaining)
            usleep(useconds_t(step * 1000))
            remaining -= step
        }
        try checkNotCancelled(token: token, sinceConn: epoch)
    }

    private func setActiveTransferToken(_ token: TransferCancelToken) {
        stateLock.lock()
        activeTransferToken = token
        stateLock.unlock()
    }

    private func clearActiveTransferToken(_ token: TransferCancelToken) {
        stateLock.lock()
        if activeTransferToken === token {
            activeTransferToken = nil
        }
        stateLock.unlock()
    }

    private func currentConnectionEpoch() -> UInt64 {
        stateLock.lock()
        let v = connectionEpoch
        stateLock.unlock()
        return v
    }

    private func isCancelled(token: TransferCancelToken, sinceConn epoch: UInt64) -> Bool {
        if token.isCancelled { return true }
        stateLock.lock()
        let connChanged = (connectionEpoch != epoch)
        stateLock.unlock()
        return connChanged
    }

    private func checkNotCancelled(token: TransferCancelToken, sinceConn epoch: UInt64) throws {
        if isCancelled(token: token, sinceConn: epoch) {
            throw GalleryClientError.cancelled
        }
    }
}
