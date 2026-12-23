import Foundation
import Darwin

enum GalleryClientError: LocalizedError {
    case notConnected
    case connectFailed(String)
    case socketIO(Int32)
    case protocolError(String)
    case serverStatus(UInt8)
    case cancelled
    case timeout

    var errorDescription: String? {
        switch self {
        case .notConnected:            return "Not connected to camera"
        case .connectFailed(let msg):  return "Connect failed: \(msg)"
        case .socketIO(let e):         return "Network I/O error (\(e))"
        case .protocolError(let msg):  return "Protocol error: \(msg)"
        case .serverStatus(let st):    return "Camera returned status \(st)"
        case .cancelled:               return "Transfer cancelled"
        case .timeout:                 return "Request timed out"
        }
    }
}

/// Thread-safe TCP Control + High-Speed BUDP Data client for DC-S5 `galios.s5p`.
final class GalleryClient {
    private let ioQueue = DispatchQueue(label: "com.lumimod.luminol.gallery.io", qos: .userInitiated)
    private var tcpFD: Int32 = -1
    private var budp: BUDPReceiver?

    private(set) var host: String = ""
    private(set) var tcpPort: UInt16 = GalleryProtocol.defaultTCPPort
    private(set) var helloInfo: GalleryProtocol.HelloResponse?

    private var nextReqID: UInt16 = 1
    private var rxBuffer = Data()

    // Track active BUDP transfer for sub-millisecond cancel-SACK
    private let activeLock = NSLock()
    private var activeXferID: UInt32 = 0
    private var activeCancelRequested = false

    var isConnected: Bool { tcpFD >= 0 && helloInfo != nil }

    // MARK: - Connect / Disconnect

    func connect(host: String, port: UInt16 = GalleryProtocol.defaultTCPPort, preferHighSpeed: Bool = true) async throws -> GalleryProtocol.HelloResponse {
        try await withCheckedThrowingContinuation { cont in
            ioQueue.async {
                do {
                    let info = try self.connectSync(host: host, port: port, preferHighSpeed: preferHighSpeed)
                    cont.resume(returning: info)
                } catch {
                    self.disconnectSync()
                    cont.resume(throwing: error)
                }
            }
        }
    }

    func disconnect() async {
        cancelActiveTransfer()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            ioQueue.async {
                self.disconnectSync()
                cont.resume()
            }
        }
    }

    /// Immediately aborts any in-flight BUDP preview/download by firing 3x synthetic final SACKs
    /// (`base = 0xFFFFFFFF`) and queuing `CMD_CANCEL` so DC-S5 releases its BUDP slot in < 2 ms.
    func cancelActiveTransfer() {
        activeLock.lock()
        activeCancelRequested = true
        let xid = activeXferID
        activeLock.unlock()

        if let b = budp, let camPort = helloInfo?.cameraBUDPPort, camPort != 0, !host.isEmpty {
            b.cancelActive(xferID: xid, cameraHost: host, cameraBUDPPort: camPort)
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
                            cmd: .list, reqID: reqID, payload: payload, expected: .list, timeoutSec: 8.0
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
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Fetch up to 24 thumbnails in a single zero-copy BUDP burst!
    func fetchThumbBatch(objIDs: [UInt32]) async throws -> (items: [(objID: UInt32, jpegData: Data)], speedMBps: Double) {
        try await withCheckedThrowingContinuation { cont in
            ioQueue.async {
                do {
                    self.clearCancelFlag()
                    let payload = GalleryProtocol.encodeThumbBatchPayload(objIDs: objIDs)
                    var frame: GalleryProtocol.Frame? = nil
                    var reqID: UInt16 = 0
                    for attempt in 0..<4 {
                        reqID = self.allocReqID()
                        do {
                            frame = try self.sendAndWaitResponse(
                                cmd: .thumbBatch, reqID: reqID, payload: payload, expected: .thumbBatch, timeoutSec: 8.0
                            )
                            break
                        } catch GalleryClientError.serverStatus(let st)
                            where st == GalleryProtocol.Status.busy.rawValue && attempt < 3 {
                            usleep(25_000)
                        }
                    }
                    guard let frame, let rsp = GalleryProtocol.decodeThumbBatchResponse(frame.payload) else {
                        throw GalleryClientError.protocolError("Invalid RSP_THUMB_BATCH")
                    }
                    guard rsp.status == GalleryProtocol.Status.ok.rawValue else {
                        throw GalleryClientError.serverStatus(rsp.status)
                    }
                    if rsp.totalBytes == 0 {
                        cont.resume(returning: ([], 0))
                        return
                    }

                    let (blob, speed) = try self.receiveSingleTransfer(
                        reqID: reqID,
                        xferID: rsp.xferID,
                        totalBytes: Int(rsp.totalBytes),
                        transport: rsp.transport,
                        onProgress: nil
                    )
                    let unpacked = GalleryProtocol.unpackThumbBatchBlob(blob)
                    cont.resume(returning: (unpacked, speed))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Stream an asset (Preview, Full JPG, or Full RAW) over pipelined double-buffered BUDP
    /// (or TCP fallback), invoking `onStreamUpdate(fullPrefixData, receivedBytes, totalBytes, speedMBps)`
    /// live as contiguous chunks & mid-block prefixes arrive!
    func streamAsset(
        objID: UInt32,
        kind: GalleryProtocol.AssetKind,
        emitPrefixData: Bool,
        onStreamUpdate: @escaping (_ prefixData: Data?, _ receivedBytes: Int, _ totalBytes: Int, _ speedMBps: Double) -> Void
    ) async throws -> (data: Data, speedMBps: Double) {
        try await withCheckedThrowingContinuation { cont in
            ioQueue.async {
                do {
                    self.clearCancelFlag()
                    let payload = GalleryProtocol.encodeGetAssetPayload(objID: objID, kind: kind)
                    var frame: GalleryProtocol.Frame? = nil
                    var reqID: UInt16 = 0
                    for attempt in 0..<4 {
                        reqID = self.allocReqID()
                        do {
                            frame = try self.sendAndWaitResponse(
                                cmd: .getAsset, reqID: reqID, payload: payload, expected: .assetMeta, timeoutSec: 8.0
                            )
                            break
                        } catch GalleryClientError.serverStatus(let st)
                            where st == GalleryProtocol.Status.busy.rawValue && attempt < 3 {
                            // Brief grace wait while CPU3 BUDP TX_DONE completes after a fast swipe cancel
                            usleep(25_000)
                        }
                    }
                    guard let frame, let meta = GalleryProtocol.decodeAssetMetaResponse(frame.payload) else {
                        throw GalleryClientError.protocolError("Invalid RSP_ASSET_META")
                    }
                    guard meta.status == GalleryProtocol.Status.ok.rawValue else {
                        throw GalleryClientError.serverStatus(meta.status)
                    }

                    let totalSize = Int(meta.totalSize)
                    var full = Data()
                    full.reserveCapacity(totalSize)
                    let tStart = CFAbsoluteTimeGetCurrent()

                    // Arm receiver before sending STREAM_GO so packet 0 never races!
                    self.budp?.drainStale()
                    self.budp?.resetCancel()
                    self.setActiveXfer(meta.baseXferID)
                    try self.sendFrameSync(
                        type: GalleryProtocol.Cmd.streamGo.rawValue,
                        reqID: reqID,
                        payload: GalleryProtocol.encodeStreamGoPayload(baseXferID: meta.baseXferID)
                    )

                    if meta.transport == .budp, let b = self.budp, let camPort = self.helloInfo?.cameraBUDPPort, camPort != 0 {
                        var offset = 0
                        for chunkIdx in 0..<Int(meta.totalChunks) {
                            if self.isCancelRequested() {
                                try? self.sendCancelFrameSync(reqID: reqID)
                                throw GalleryClientError.cancelled
                            }
                            let chunkXid = meta.baseXferID &+ UInt32(chunkIdx)
                            self.setActiveXfer(chunkXid)

                            let targetChunkLen: Int
                            if chunkIdx == 0 {
                                targetChunkLen = min(Int(meta.firstChunkSize), totalSize - offset)
                            } else {
                                targetChunkLen = min(Int(meta.nextChunkSize), totalSize - offset)
                            }

                            let (chunkData, _) = try b.receiveBlock(
                                xferID: chunkXid,
                                expectedLen: targetChunkLen,
                                cameraHost: self.host,
                                cameraBUDPPort: camPort,
                                timeoutSec: 8.0,
                                progressStepBytes: emitPrefixData ? (64 * 1024) : (256 * 1024),
                                onContiguous: { blockSnap, contigLen in
                                    let nowBytes = offset + contigLen
                                    let dt = max(0.001, CFAbsoluteTimeGetCurrent() - tStart)
                                    let mbps = (Double(nowBytes) / 1_048_576.0) / dt
                                    if emitPrefixData && contigLen < targetChunkLen {
                                        var livePrefix = Data(capacity: nowBytes)
                                        livePrefix.append(full)
                                        livePrefix.append(blockSnap.prefix(contigLen))
                                        onStreamUpdate(livePrefix, nowBytes, totalSize, mbps)
                                    } else if !emitPrefixData {
                                        onStreamUpdate(nil, nowBytes, totalSize, mbps)
                                    }
                                }
                            )

                            full.append(chunkData)
                            offset += chunkData.count
                            let dt = max(0.001, CFAbsoluteTimeGetCurrent() - tStart)
                            let mbps = (Double(offset) / 1_048_576.0) / dt
                            onStreamUpdate(emitPrefixData ? full : nil, offset, totalSize, mbps)
                        }
                    } else {
                        // TCP fallback streaming (EVT_TCP_CHUNK + EVT_CHUNK_DONE)
                        var received = 0
                        var lastEmit = 0
                        while received < totalSize {
                            if self.isCancelRequested() {
                                try? self.sendCancelFrameSync(reqID: reqID)
                                throw GalleryClientError.cancelled
                            }
                            let f = try self.readNextFrameSync(timeoutSec: 8.0)
                            if f.type == GalleryProtocol.Rsp.tcpChunk.rawValue, f.payload.count > 8 {
                                let slice = f.payload.subdata(in: (f.payload.startIndex + 8)..<f.payload.endIndex)
                                full.append(slice)
                                received = full.count
                                if received - lastEmit >= 48 * 1024 || received >= totalSize {
                                    lastEmit = received
                                    let dt = max(0.001, CFAbsoluteTimeGetCurrent() - tStart)
                                    let mbps = (Double(received) / 1_048_576.0) / dt
                                    onStreamUpdate(emitPrefixData ? full : nil, received, totalSize, mbps)
                                }
                            } else if f.type == GalleryProtocol.Rsp.chunkDone.rawValue {
                                break
                            } else if f.type == GalleryProtocol.Rsp.error.rawValue {
                                let st = f.payload.first ?? GalleryProtocol.Status.ioError.rawValue
                                throw GalleryClientError.serverStatus(st)
                            }
                        }
                        // Drain trailing CHUNK_DONE if queued
                        if received >= totalSize {
                            _ = try? self.readNextFrameSync(timeoutSec: 0.25)
                        }
                    }

                    self.setActiveXfer(0)
                    let totalElapsed = max(0.001, CFAbsoluteTimeGetCurrent() - tStart)
                    let avgSpeed = (Double(full.count) / 1_048_576.0) / totalElapsed
                    cont.resume(returning: (full, avgSpeed))
                } catch {
                    self.setActiveXfer(0)
                    if self.isCancelRequested() {
                        try? self.sendCancelFrameSync(reqID: 0)
                        cont.resume(throwing: GalleryClientError.cancelled)
                    } else {
                        cont.resume(throwing: error)
                    }
                }
            }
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
                    cont.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Sync Helpers (ioQueue only)

    private func connectSync(host: String, port: UInt16, preferHighSpeed: Bool) throws -> GalleryProtocol.HelloResponse {
        disconnectSync()
        guard var addr = BUDPReceiver.makeAddr(host: host, port: port) else {
            throw GalleryClientError.connectFailed("Invalid IPv4: \(host)")
        }

        let s = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard s >= 0 else { throw GalleryClientError.socketIO(errno) }

        var one: Int32 = 1
        _ = setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        // Non-blocking connect with 4 s timeout
        let origFlags = fcntl(s, F_GETFL, 0)
        _ = fcntl(s, F_SETFL, origFlags | O_NONBLOCK)

        let crc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if crc < 0 && errno != EINPROGRESS {
            let e = errno
            Darwin.close(s)
            throw GalleryClientError.connectFailed("errno \(e)")
        }
        if crc < 0 {
            var pfd = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
            let pr = Darwin.poll(&pfd, 1, 4000)
            guard pr > 0 else {
                Darwin.close(s)
                throw GalleryClientError.connectFailed("Timed out")
            }
            var soErr: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            _ = getsockopt(s, SOL_SOCKET, SO_ERROR, &soErr, &soLen)
            guard soErr == 0 else {
                Darwin.close(s)
                throw GalleryClientError.connectFailed("errno \(soErr)")
            }
        }

        let receiver = try BUDPReceiver()
        self.tcpFD = s
        self.budp = receiver
        self.host = host
        self.tcpPort = port
        self.rxBuffer.removeAll(keepingCapacity: true)

        var cliFlags: GalleryProtocol.ClientFlags = [.useBUDP]
        if preferHighSpeed { cliFlags.insert(.reqHighSpeed) }
        let reqID = allocReqID()
        let frame = try sendAndWaitResponse(
            cmd: .hello,
            reqID: reqID,
            payload: GalleryProtocol.encodeHelloPayload(clientBUDPPort: receiver.localPort, flags: cliFlags),
            expected: .hello,
            timeoutSec: 5.0
        )
        guard let info = GalleryProtocol.decodeHelloResponse(frame.payload) else {
            throw GalleryClientError.protocolError("Invalid RSP_HELLO")
        }
        self.helloInfo = info
        if info.supportsBUDP {
            receiver.sendPunch(cameraHost: host, cameraBUDPPort: info.cameraBUDPPort)
        }
        return info
    }

    private func disconnectSync() {
        if tcpFD >= 0 {
            Darwin.close(tcpFD)
            tcpFD = -1
        }
        budp?.close()
        budp = nil
        helloInfo = nil
        rxBuffer.removeAll(keepingCapacity: false)
    }

    private func receiveSingleTransfer(
        reqID: UInt16,
        xferID: UInt32,
        totalBytes: Int,
        transport: GalleryProtocol.TransportMode,
        onProgress: ((Int, Int) -> Void)?
    ) throws -> (Data, Double) {
        budp?.drainStale()
        budp?.resetCancel()
        setActiveXfer(xferID)
        defer { setActiveXfer(0) }

        try sendFrameSync(
            type: GalleryProtocol.Cmd.streamGo.rawValue,
            reqID: reqID,
            payload: GalleryProtocol.encodeStreamGoPayload(baseXferID: xferID)
        )

        if transport == .budp, let b = budp, let camPort = helloInfo?.cameraBUDPPort, camPort != 0 {
            let (data, stats) = try b.receiveBlock(
                xferID: xferID,
                expectedLen: totalBytes,
                cameraHost: host,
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
        out.reserveCapacity(totalBytes)
        while out.count < totalBytes {
            let f = try readNextFrameSync(timeoutSec: 8.0)
            if f.type == GalleryProtocol.Rsp.tcpChunk.rawValue, f.payload.count > 8 {
                out.append(f.payload.subdata(in: (f.payload.startIndex + 8)..<f.payload.endIndex))
                onProgress?(out.count, totalBytes)
            } else if f.type == GalleryProtocol.Rsp.chunkDone.rawValue {
                break
            } else if f.type == GalleryProtocol.Rsp.error.rawValue {
                throw GalleryClientError.serverStatus(f.payload.first ?? 4)
            }
        }
        _ = try? readNextFrameSync(timeoutSec: 0.2)
        let dt = max(0.001, CFAbsoluteTimeGetCurrent() - t0)
        return (out, (Double(out.count) / 1_048_576.0) / dt)
    }

    private func sendAndWaitResponse(
        cmd: GalleryProtocol.Cmd,
        reqID: UInt16,
        payload: Data,
        expected: GalleryProtocol.Rsp,
        timeoutSec: Double
    ) throws -> GalleryProtocol.Frame {
        try sendFrameSync(type: cmd.rawValue, reqID: reqID, payload: payload)
        let deadline = CFAbsoluteTimeGetCurrent() + timeoutSec
        while true {
            let rem = deadline - CFAbsoluteTimeGetCurrent()
            guard rem > 0 else { throw GalleryClientError.timeout }
            let frame = try readNextFrameSync(timeoutSec: rem)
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
        guard tcpFD >= 0 else { throw GalleryClientError.notConnected }
        let frame = GalleryProtocol.encodeFrame(type: type, reqID: reqID, payload: payload)
        try frame.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var sent = 0
            let deadline = CFAbsoluteTimeGetCurrent() + 5.0
            while sent < frame.count {
                let n = Darwin.send(tcpFD, base + sent, frame.count - sent, 0)
                if n > 0 {
                    sent += n
                } else if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                    let remMs = Int32(max(1.0, (deadline - CFAbsoluteTimeGetCurrent()) * 1000.0))
                    guard remMs > 0 else { throw GalleryClientError.timeout }
                    var pfd = pollfd(fd: tcpFD, events: Int16(POLLOUT), revents: 0)
                    let pr = Darwin.poll(&pfd, 1, min(remMs, 200))
                    if pr < 0 && errno != EINTR { throw GalleryClientError.socketIO(errno) }
                } else {
                    throw GalleryClientError.socketIO(errno)
                }
            }
        }
    }

    private func readNextFrameSync(timeoutSec: Double) throws -> GalleryProtocol.Frame {
        guard tcpFD >= 0 else { throw GalleryClientError.notConnected }
        let deadline = CFAbsoluteTimeGetCurrent() + timeoutSec
        var tmp = [UInt8](repeating: 0, count: 8192)

        while true {
            if rxBuffer.count >= GalleryProtocol.frameHeaderSize {
                guard let hdr = GalleryProtocol.decodeHeader(rxBuffer) else {
                    throw GalleryClientError.protocolError("Bad frame magic")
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

            var pfd = pollfd(fd: tcpFD, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, Int32(min(remSec * 1000.0, 200.0)))
            if pr > 0 {
                let nr = Darwin.recv(tcpFD, &tmp, tmp.count, 0)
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

    private func setActiveXfer(_ xid: UInt32) {
        activeLock.lock()
        activeXferID = xid
        activeLock.unlock()
    }

    private func clearCancelFlag() {
        activeLock.lock()
        activeCancelRequested = false
        activeLock.unlock()
    }

    private func isCancelRequested() -> Bool {
        activeLock.lock()
        let v = activeCancelRequested
        activeLock.unlock()
        return v
    }
}
