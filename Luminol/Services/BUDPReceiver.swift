import Foundation
import Darwin

/// Sparse 256-bit SACK sliding window tracker matching `s5netd.c` BUDP wire format.
/// Kept as a pure value type so unit tests can exercise packet reordering, drops, and shifts.
struct BUDPSackWindow {
    let totalLen: Int
    let totalPackets: UInt32
    private(set) var base: UInt32 = 0
    private(set) var mask: [UInt32] = Array(repeating: 0, count: 8)
    private(set) var receivedPackets: UInt32 = 0
    private(set) var duplicatePackets: UInt32 = 0

    init(totalLen: Int) {
        self.totalLen = max(0, totalLen)
        let pay = GalleryProtocol.BUDP.payloadSize
        self.totalPackets = UInt32((self.totalLen + pay - 1) / pay)
    }

    var isComplete: Bool { base >= totalPackets }

    var contiguousBytes: Int {
        min(totalLen, Int(base) * GalleryProtocol.BUDP.payloadSize)
    }

    /// Expected payload length for packet `seq`.
    func expectedPayloadLen(for seq: UInt32) -> Int {
        guard seq < totalPackets else { return 0 }
        let off = Int(seq) * GalleryProtocol.BUDP.payloadSize
        return min(GalleryProtocol.BUDP.payloadSize, totalLen - off)
    }

    /// Record arrival of packet `seq`. Returns true if this packet was newly accepted.
    mutating func markReceived(seq: UInt32) -> Bool {
        guard seq < totalPackets else { return false }
        if seq < base {
            duplicatePackets += 1
            return false
        }
        let delta = Int(seq - base)
        guard delta < GalleryProtocol.BUDP.windowPackets else { return false }
        let word = delta >> 5
        let bit = UInt32(1) << UInt32(delta & 31)
        if (mask[word] & bit) != 0 {
            duplicatePackets += 1
            return false
        }
        mask[word] |= bit
        receivedPackets += 1

        while base < totalPackets && (mask[0] & 1) != 0 {
            shiftMaskRightByOne()
            base += 1
        }
        return true
    }

    private mutating func shiftMaskRightByOne() {
        for i in 0..<7 {
            mask[i] = (mask[i] >> 1) | (mask[i + 1] << 31)
        }
        mask[7] >>= 1
    }
}

struct BUDPReceiveStats {
    let bytes: Int
    let elapsedSec: Double
    var speedMBps: Double {
        guard elapsedSec > 0.0001 else { return 0 }
        return (Double(bytes) / 1_048_576.0) / elapsedSec
    }
}

enum BUDPError: LocalizedError {
    case socketCreateFailed(Int32)
    case invalidAddress(String)
    case cancelled
    case timeout(received: Int, total: Int)

    var errorDescription: String? {
        switch self {
        case .socketCreateFailed:    return "Network connection error"
        case .invalidAddress:        return "Invalid camera address"
        case .cancelled:             return "Transfer cancelled"
        case .timeout:               return "Transfer timed out, please try again"
        }
    }
}

/// High-throughput POSIX UDP receiver speaking Luminol `S5NetSvc v3` BUDP (~8.5 MiB/s lossless).
/// Uses a single bound IPv4 UDP socket with 4 MiB SO_RCVBUF and WMM AC_VI (IP_TOS = 0xA0)
/// so SACK packets always originate from the exact `(localIP, localPort)` expected by `s5netd`.
final class BUDPReceiver: @unchecked Sendable {
    private let fdLock = NSLock()
    private var fd: Int32 = -1
    private(set) var localPort: UInt16 = 0
    private var cancelFlag = false
    private let cancelLock = NSLock()

    init(boundIfIndex: UInt32 = 0) throws {
        let s = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard s >= 0 else { throw BUDPError.socketCreateFailed(errno) }

        var rcvBuf: Int32 = 4 * 1024 * 1024
        _ = setsockopt(s, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))
        var sndBuf: Int32 = 256 * 1024
        _ = setsockopt(s, SOL_SOCKET, SO_SNDBUF, &sndBuf, socklen_t(MemoryLayout<Int32>.size))
        var tos: Int32 = 0xA0 // WMM AC_VI matching DC-S5 high-speed BUDP
        _ = setsockopt(s, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))
        var noSig: Int32 = 1
        _ = setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
        if boundIfIndex != 0 {
            var ifIdx = boundIfIndex
            _ = setsockopt(s, IPPROTO_IP, IP_BOUND_IF, &ifIdx, socklen_t(MemoryLayout<UInt32>.size))
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0 // Ephemeral port
        addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

        let brc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard brc == 0 else {
            let e = errno
            Darwin.close(s)
            throw BUDPError.socketCreateFailed(e)
        }

        var bound = sockaddr_in()
        var blen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(s, $0, &blen)
            }
        }
        let flags = fcntl(s, F_GETFL, 0)
        _ = fcntl(s, F_SETFL, flags | O_NONBLOCK)

        self.fd = s
        self.localPort = UInt16(bigEndian: bound.sin_port)
    }

    deinit {
        close()
    }

    func close() {
        fdLock.lock()
        let cur = fd
        fd = -1
        localPort = 0
        fdLock.unlock()
        if cur >= 0 {
            Darwin.close(cur)
        }
    }

    private func currentFD() -> Int32 {
        fdLock.lock()
        let v = fd
        fdLock.unlock()
        return v
    }

    func resetCancel() {
        cancelLock.lock()
        cancelFlag = false
        cancelLock.unlock()
    }

    private func isCancelled() -> Bool {
        cancelLock.lock()
        let v = cancelFlag
        cancelLock.unlock()
        return v
    }

    /// Send 3x synthetic final SACKs (`base = 0xFFFFFFFF`) strictly bounded to `[xferID, maxXferID]`
    /// (at most 3 consecutive IDs) without mutating `cancelFlag`, so CPU3 `s5netd` releases a stale
    /// BUDP TX slot without ever poisoning future transfer IDs!
    func sendCancelSACKs(xferID: UInt32, maxXferID: UInt32? = nil, cameraHost: String, cameraBUDPPort: UInt16) {
        guard currentFD() >= 0, xferID != 0, cameraBUDPPort != 0,
              let dst = Self.makeAddr(host: cameraHost, port: cameraBUDPPort) else { return }
        let span: UInt32
        if let maxXferID, maxXferID >= xferID {
            span = min(UInt32(2), maxXferID - xferID)
        } else {
            span = 0
        }
        let sacks = (0...span).map { off in
            GalleryProtocol.encodeBUDPSACK(xferID: xferID &+ off, base: 0xFFFF_FFFF, mask: Array(repeating: 0, count: 8))
        }
        for _ in 0..<3 {
            for sack in sacks {
                sendRaw(sack, to: dst)
            }
        }
    }

    /// Signal active `receiveBlock` to abort immediately and (only when `xferID != 0`) send 3x
    /// synthetic final SACKs bounded to `[xferID, maxXferID]` so DC-S5 CPU3 `s5netd` frees its
    /// BUDP TX slot in < 2 ms without poisoning subsequent transfers.
    func cancelActive(xferID: UInt32, maxXferID: UInt32? = nil, cameraHost: String, cameraBUDPPort: UInt16) {
        cancelLock.lock()
        cancelFlag = true
        cancelLock.unlock()

        if xferID != 0 {
            sendCancelSACKs(xferID: xferID, maxXferID: maxXferID, cameraHost: cameraHost, cameraBUDPPort: cameraBUDPPort)
        }
    }

    /// Warm ARP & iOS local network route with a 4-byte UDP punch packet.
    func sendPunch(cameraHost: String, cameraBUDPPort: UInt16) {
        guard currentFD() >= 0, cameraBUDPPort != 0,
              let dst = Self.makeAddr(host: cameraHost, port: cameraBUDPPort) else { return }
        var d = Data(capacity: 4)
        GalleryProtocol.appendLE(UInt32(0x4750_474C), to: &d) // "LGPG"
        sendRaw(d, to: dst)
    }

    /// Drain stale datagrams before starting a new transfer.
    func drainStale() {
        let s = currentFD()
        guard s >= 0 else { return }
        var scratch = [UInt8](repeating: 0, count: 1600)
        for _ in 0..<64 {
            let n = Darwin.recv(s, &scratch, scratch.count, 0)
            if n <= 0 { break }
        }
    }

    /// Receive a single lossless BUDP block (`1..1,048,576 B`) into `Data`, calling
    /// `onContiguous(contiguousLen)` whenever the contiguous prefix advances by `>= progressStepBytes`.
    func receiveBlock(
        xferID: UInt32,
        expectedLen: Int,
        cameraHost: String,
        cameraBUDPPort: UInt16,
        timeoutSec: Double = 8.0,
        progressStepBytes: Int = 48 * 1024,
        onContiguous: ((_ contiguousLen: Int) -> Void)? = nil
    ) throws -> (Data, BUDPReceiveStats) {
        guard currentFD() >= 0 else { throw BUDPError.socketCreateFailed(EBADF) }
        guard expectedLen >= 0 && expectedLen <= 2 * 1024 * 1024 else {
            throw GalleryClientError.protocolError("Invalid BUDP block size (\(expectedLen))")
        }
        guard let dst = Self.makeAddr(host: cameraHost, port: cameraBUDPPort) else {
            throw BUDPError.invalidAddress(cameraHost)
        }

        var out = Data(count: expectedLen)
        var win = BUDPSackWindow(totalLen: expectedLen)
        var pktBuf = [UInt8](repeating: 0, count: 1600)

        let tStart = CFAbsoluteTimeGetCurrent()
        var lastIO = tStart
        var lastSack = tStart
        var sinceSack = 0
        var lastReportedContig = 0

        let hdrSz = GalleryProtocol.BUDP.headerSize
        let paySz = GalleryProtocol.BUDP.payloadSize

        while !win.isComplete {
            if isCancelled() {
                let sack = GalleryProtocol.encodeBUDPSACK(xferID: xferID, base: 0xFFFF_FFFF, mask: Array(repeating: 0, count: 8))
                for _ in 0..<3 { sendRaw(sack, to: dst) }
                throw BUDPError.cancelled
            }

            let now = CFAbsoluteTimeGetCurrent()
            if now - lastIO > timeoutSec {
                throw BUDPError.timeout(received: win.contiguousBytes, total: expectedLen)
            }

            // Batch-drain available UDP datagrams without syscalling poll between packets
            var drained = 0
            var fatalErrno: Int32 = 0
            let curFD = currentFD()
            guard curFD >= 0 else { throw BUDPError.socketCreateFailed(EBADF) }
            out.withUnsafeMutableBytes { outRaw in
                guard let outPtr = outRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                while drained < 64 && !win.isComplete {
                    var from = sockaddr_in()
                    var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let nr: Int = pktBuf.withUnsafeMutableBytes { bufRaw in
                        guard let dstPtr = bufRaw.baseAddress else { return -1 }
                        return withUnsafeMutablePointer(to: &from) { fromPtr in
                            fromPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                                Darwin.recvfrom(curFD, dstPtr, bufRaw.count, 0, saPtr, &fromLen)
                            }
                        }
                    }
                    if nr < 0 {
                        let e = errno
                        if e != EAGAIN && e != EWOULDBLOCK && e != EINTR {
                            fatalErrno = e
                        }
                        break
                    }
                    drained += 1
                    guard from.sin_addr.s_addr == dst.sin_addr.s_addr,
                          from.sin_port == dst.sin_port else { continue }
                    if nr == 0 { break }
                    guard nr > hdrSz else { continue }

                    let rxXid = UInt32(pktBuf[0]) | (UInt32(pktBuf[1]) << 8)
                        | (UInt32(pktBuf[2]) << 16) | (UInt32(pktBuf[3]) << 24)
                    guard rxXid == xferID else { continue }

                    let seq = UInt32(pktBuf[4]) | (UInt32(pktBuf[5]) << 8)
                        | (UInt32(pktBuf[6]) << 16) | (UInt32(pktBuf[7]) << 24)
                    let dlen = Int(UInt32(pktBuf[8]) | (UInt32(pktBuf[9]) << 8)
                        | (UInt32(pktBuf[10]) << 16) | (UInt32(pktBuf[11]) << 24))
                    let expLen = win.expectedPayloadLen(for: seq)
                    guard expLen > 0, dlen == expLen, nr >= hdrSz + dlen else { continue }
                    guard seq >= win.base && (seq - win.base) < UInt32(GalleryProtocol.BUDP.windowPackets) else { continue }

                    let off = Int(seq) * paySz
                    guard off <= expectedLen - dlen else { continue }
                    guard win.markReceived(seq: seq) else { continue }
                    pktBuf.withUnsafeBytes { pRaw in
                        if let src = pRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                            memcpy(outPtr + off, src + hdrSz, dlen)
                        }
                    }
                    sinceSack += 1
                    lastIO = CFAbsoluteTimeGetCurrent()
                }
            }

            if fatalErrno != 0 {
                throw BUDPError.socketCreateFailed(fatalErrno)
            }

            let tNow = CFAbsoluteTimeGetCurrent()
            if win.isComplete {
                let finalSack = GalleryProtocol.encodeBUDPSACK(xferID: xferID, base: win.base, mask: win.mask)
                for _ in 0..<3 { sendRaw(finalSack, to: dst) }
                if let cb = onContiguous {
                    cb(expectedLen)
                }
                break
            }

            // Progress callback whenever contiguous prefix grew by >= progressStepBytes
            if let cb = onContiguous {
                let contig = win.contiguousBytes
                if contig - lastReportedContig >= progressStepBytes {
                    lastReportedContig = contig
                    cb(contig)
                }
            }

            // SACK pacing matching bulk-udp-transport.md: every 64 packets, or 6 ms active, or 10 ms heartbeat
            let dtSack = tNow - lastSack
            if sinceSack >= 64 || (sinceSack > 0 && dtSack >= 0.006) || dtSack >= 0.010 {
                let sack = GalleryProtocol.encodeBUDPSACK(xferID: xferID, base: win.base, mask: win.mask)
                sendRaw(sack, to: dst)
                sinceSack = 0
                lastSack = tNow
            }

            if drained == 0 {
                let s = currentFD()
                guard s >= 0 else { throw BUDPError.socketCreateFailed(EBADF) }
                var pfd = pollfd(fd: s, events: Int16(POLLIN), revents: 0)
                let pr = Darwin.poll(&pfd, 1, 4) // 4 ms poll wake for responsive SACK & cancel
                if pr < 0 && errno != EINTR {
                    throw BUDPError.socketCreateFailed(errno)
                }
                if (pfd.revents & Int16(POLLNVAL | POLLERR)) != 0 {
                    throw BUDPError.socketCreateFailed(EBADF)
                }
            }
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - tStart
        let stats = BUDPReceiveStats(
            bytes: expectedLen,
            elapsedSec: elapsed
        )
        return (out, stats)
    }

    private func sendRaw(_ data: Data, to addr: sockaddr_in) {
        fdLock.lock()
        let s = fd
        defer { fdLock.unlock() }
        guard s >= 0 else { return }
        var dst = addr
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            _ = withUnsafePointer(to: &dst) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(s, ptr, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    static func makeAddr(host: String, port: UInt16) -> sockaddr_in? {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        let rc = host.withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
        guard rc == 1 else { return nil }
        return addr
    }

    static func matchingLocalInterfaceIndex(forHost host: String) -> UInt32? {
        guard let dst = makeAddr(host: host, port: 0) else { return nil }
        let dstHost = UInt32(bigEndian: dst.sin_addr.s_addr)
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return nil }
        defer { freeifaddrs(ifaddrPtr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = cursor {
            let ifa = cur.pointee
            cursor = ifa.ifa_next
            let flags = Int32(ifa.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            guard let mask = ifa.ifa_netmask, mask.pointee.sa_family == sa_family_t(AF_INET) else { continue }

            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") || name.hasPrefix("ap") else { continue }

            let sinAddr = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let sinMask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let ipHost = UInt32(bigEndian: sinAddr)
            let maskHost = UInt32(bigEndian: sinMask)
            if (ipHost >> 16) == 0xA9FE { continue }
            if (dstHost & maskHost) == (ipHost & maskHost) {
                let idx = if_nametoindex(ifa.ifa_name)
                if idx != 0 { return idx }
            }
        }
        return nil
    }

    /// Enumerate active local IPv4 Wi-Fi (`en*`) and iPhone Personal Hotspot (`bridge*`/`ap*`)
    /// interfaces to obtain exact directed subnet broadcast addresses & interface indices.
    static func localLANBroadcastInterfaces() -> [(ifIndex: UInt32, broadcastIP: String, localIP: String)] {
        var result: [(UInt32, String, String)] = []
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return [] }
        defer { freeifaddrs(ifaddrPtr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = cursor {
            let ifa = cur.pointee
            cursor = ifa.ifa_next
            let flags = Int32(ifa.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            guard let mask = ifa.ifa_netmask, mask.pointee.sa_family == sa_family_t(AF_INET) else { continue }

            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") || name.hasPrefix("ap") else { continue }

            let sinAddr = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let sinMask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let ipHost = UInt32(bigEndian: sinAddr)
            let maskHost = UInt32(bigEndian: sinMask)
            // Skip link-local 169.254.x.x
            if (ipHost >> 16) == 0xA9FE { continue }

            let bcastHost = (ipHost & maskHost) | ~maskHost
            var bcastIn = in_addr(s_addr: bcastHost.bigEndian)
            var localIn = in_addr(s_addr: sinAddr)
            var bStr = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var lStr = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &bcastIn, &bStr, socklen_t(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &localIn, &lStr, socklen_t(INET_ADDRSTRLEN))

            let ifIdx = if_nametoindex(ifa.ifa_name)
            result.append((ifIdx, String(cString: bStr), String(cString: lStr)))
        }
        return result
    }

    /// Active UDP LAN discovery on port 5589:
    ///   - Sends directed subnet broadcasts bound to each Wi-Fi / Personal Hotspot interface (`IP_BOUND_IF`)
    ///     so 5G cellular never hijacks broadcast routing on iOS!
    ///   - Also listens on `:5589` (`SO_REUSEADDR | SO_REUSEPORT`) to catch unsolicited camera beacons.
    static func discoverCameras(extraHosts: [String] = [], timeoutSec: Double = 1.2) -> [DiscoveredGalleryCamera] {
        let s = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard s >= 0 else { return [] }
        defer { Darwin.close(s) }

        var one: Int32 = 1
        _ = setsockopt(s, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(s, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))

        // Bind to :5589 so we receive BOTH probe replies AND periodic unsolicited camera beacons
        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = GalleryProtocol.discoveryUDPPort.bigEndian
        bindAddr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
        _ = withUnsafePointer(to: &bindAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        let fl = fcntl(s, F_GETFL, 0)
        _ = fcntl(s, F_SETFL, fl | O_NONBLOCK)

        let ifaces = localLANBroadcastInterfaces()
        let localIPs = Set(ifaces.map { $0.localIP })
        let probe = GalleryProtocol.encodeDiscoveryProbe()

        var unicastTargets = Set<String>([GalleryProtocol.defaultAPHost])
        for h in extraHosts where !h.isEmpty { unicastTargets.insert(h) }

        func sendProbes() {
            // 1. Interface-bound directed subnet broadcast + 255.255.255.255 per Wi-Fi/Hotspot NIC
            for nic in ifaces {
                var idx = nic.ifIndex
                _ = setsockopt(s, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size))
                for bhost in Set([nic.broadcastIP, "255.255.255.255"]) {
                    guard var dst = makeAddr(host: bhost, port: GalleryProtocol.discoveryUDPPort) else { continue }
                    probe.withUnsafeBytes { raw in
                        guard let ptr = raw.baseAddress else { return }
                        _ = withUnsafePointer(to: &dst) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                Darwin.sendto(s, ptr, probe.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }
            }
            // 2. Clear interface binding & send direct unicast probes (saved IP + 192.168.54.1)
            var zeroIdx: UInt32 = 0
            _ = setsockopt(s, IPPROTO_IP, IP_BOUND_IF, &zeroIdx, socklen_t(MemoryLayout<UInt32>.size))
            for host in unicastTargets.union(["255.255.255.255"]) {
                guard var dst = makeAddr(host: host, port: GalleryProtocol.discoveryUDPPort) else { continue }
                probe.withUnsafeBytes { raw in
                    guard let ptr = raw.baseAddress else { return }
                    _ = withUnsafePointer(to: &dst) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.sendto(s, ptr, probe.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
        }

        sendProbes()
        var found: [String: DiscoveredGalleryCamera] = [:]
        let deadline = CFAbsoluteTimeGetCurrent() + timeoutSec
        var resent = false
        var buf = [UInt8](repeating: 0, count: 256)

        while CFAbsoluteTimeGetCurrent() < deadline {
            if !resent && CFAbsoluteTimeGetCurrent() > deadline - timeoutSec * 0.55 {
                sendProbes()
                resent = true
            }
            var pfd = pollfd(fd: s, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, 60)
            if pr > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                var from = sockaddr_in()
                var flen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let nr = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.recvfrom(s, &buf, buf.count, 0, $0, &flen)
                    }
                }
                if nr >= GalleryProtocol.discReplySize {
                    var ipStr = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    var inAddr = from.sin_addr
                    inet_ntop(AF_INET, &inAddr, &ipStr, socklen_t(INET_ADDRSTRLEN))
                    let host = String(cString: ipStr)
                    if localIPs.contains(host) { continue }

                    let data = Data(buf[0..<nr])
                    if let rep = GalleryProtocol.decodeDiscoveryReply(data),
                       rep.protoVersion == 1,
                       rep.tcpPort != 0 {
                        let cam = DiscoveredGalleryCamera(
                            host: host,
                            tcpPort: rep.tcpPort,
                            name: rep.cameraName.isEmpty ? "LUMIX DC-S5" : rep.cameraName
                        )
                        found[cam.id] = cam
                    }
                }
            }
        }
        return found.values.sorted { $0.host < $1.host }
    }
}
