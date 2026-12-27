import Foundation
import CoreLocation

/// Binary wire protocol shared 1:1 with DC-S5 `plugins/galios.c` (`s5_gal_proto.h`).
/// All multi-byte integers are Little-Endian.
enum GalleryProtocol {
    static let version: UInt16 = 1
    static let defaultTCPPort: UInt16 = 5588
    static let discoveryUDPPort: UInt16 = 5589
    static let defaultAPHost = "192.168.54.1"

    static let frameMagic: UInt32 = 0x314C_474C // "LGL1" LE
    static let discMagic: UInt32  = 0x444C_474C // "LGLD" LE
    static let frameHeaderSize = 12
    static let listEntryWireSize = 48
    static let exifWireSize = 196
    static let discReplySize = 48
    static let thumbBatchMax = 24

    // S5NetSvc v3 BUDP wire constants (100% parity with sdk/include/s5_net_abi.h)
    enum BUDP {
        static let headerSize = 12
        static let payloadSize = 1460
        static let sackMagic: UInt32 = 0x4B43_4153 // "SACK" LE
        static let sackSize = 44
        static let windowPackets = 256
    }

    // Request types (iOS -> Camera)
    enum Cmd: UInt8 {
        case hello      = 0x01
        case list       = 0x02
        case thumbBatch = 0x03
        case meta       = 0x04
        case getAsset   = 0x05
        case streamGo   = 0x06
        case cancel     = 0x07
        case setPerf    = 0x08
        case ping       = 0x09
        case delete     = 0x0A
        case pollStatus = 0x0B
        case setStandby = 0x0C
    }

    // Response / Event types (Camera -> iOS)
    enum Rsp: UInt8 {
        case hello      = 0x81
        case list       = 0x82
        case thumbBatch = 0x83
        case meta       = 0x84
        case assetMeta  = 0x85
        case chunkDone  = 0x86
        case tcpChunk   = 0x87
        case perf       = 0x88
        case pong       = 0x89
        case delete     = 0x8A
        case status     = 0x8B
        case standby    = 0x8C
        case error      = 0xFF
    }

    enum Status: UInt8 {
        case ok        = 0
        case invalid   = 1
        case notFound  = 2
        case busy      = 3
        case ioError   = 4
        case oom       = 5
        case cancelled = 6
        case unsup     = 7
        case protected = 8
    }

    struct DeleteMask: OptionSet {
        let rawValue: UInt8
        static let jpg = DeleteMask(rawValue: 1 << 0)
        static let raw = DeleteMask(rawValue: 1 << 1)
        static let all: DeleteMask = [.jpg, .raw]
    }

    static let deleteReqWireSize = 44
    static let deleteRspWireSize = 8
    static let statusRspWireSize = 16

    struct StatusFlags: OptionSet {
        let rawValue: UInt32
        static let shotSettling = StatusFlags(rawValue: 1 << 0)
        static let scanActive   = StatusFlags(rawValue: 1 << 1)
        static let busy         = StatusFlags(rawValue: 1 << 2)
        static let standby      = StatusFlags(rawValue: 1 << 3)
    }

    struct StatusResponse: Equatable {
        let changeSeq: UInt32
        let sd1Count: UInt32
        let sd2Count: UInt32
        let flags: UInt32

        var isShotSettling: Bool { (flags & StatusFlags.shotSettling.rawValue) != 0 }
        var isScanActive: Bool   { (flags & StatusFlags.scanActive.rawValue) != 0 }
        var isBusy: Bool         { (flags & StatusFlags.busy.rawValue) != 0 }
        var isStandby: Bool      { (flags & StatusFlags.standby.rawValue) != 0 }
    }

    enum AssetKind: UInt8 {
        case thumb   = 0
        case preview = 1
        case fullJPG = 2
        case fullRAW = 3
    }

    enum TransportMode: UInt8 {
        case tcp  = 0
        case budp = 1
    }

    struct ClientFlags: OptionSet {
        let rawValue: UInt32
        static let useBUDP      = ClientFlags(rawValue: 1 << 0)
        static let reqHighSpeed = ClientFlags(rawValue: 1 << 1)
        static let enterStandby = ClientFlags(rawValue: 1 << 2)
    }

    struct Capabilities: OptionSet {
        let rawValue: UInt32
        static let budp       = Capabilities(rawValue: 1 << 0)
        static let highSpeed  = Capabilities(rawValue: 1 << 1)
        static let sd1        = Capabilities(rawValue: 1 << 2)
        static let sd2        = Capabilities(rawValue: 1 << 3)
        static let rw2Preview = Capabilities(rawValue: 1 << 4)
        static let exifGPS    = Capabilities(rawValue: 1 << 5)
        static let delete     = Capabilities(rawValue: 1 << 6)
        static let liveSync   = Capabilities(rawValue: 1 << 7)
        static let standby    = Capabilities(rawValue: 1 << 8)
    }

    struct ExifFlags: OptionSet {
        let rawValue: UInt32
        static let valid      = ExifFlags(rawValue: 1 << 0)
        static let hasGPS     = ExifFlags(rawValue: 1 << 1)
        static let hasAlt     = ExifFlags(rawValue: 1 << 2)
        static let hasLens    = ExifFlags(rawValue: 1 << 3)
        static let hasPreview = ExifFlags(rawValue: 1 << 4)
        static let hasGPSTime = ExifFlags(rawValue: 1 << 5)
    }

    struct Frame: Equatable {
        let type: UInt8
        let flags: UInt8
        let reqID: UInt16
        let payload: Data
    }

    struct HelloResponse: Equatable {
        let protoVersion: UInt16
        let cameraBUDPPort: UInt16
        let capabilities: UInt32
        let maxChunkSize: UInt32
        let sd1Count: UInt32
        let sd2Count: UInt32
        let model: String

        var supportsBUDP: Bool {
            (capabilities & Capabilities.budp.rawValue) != 0 && cameraBUDPPort != 0
        }
        var isHighSpeed: Bool {
            (capabilities & Capabilities.highSpeed.rawValue) != 0
        }
        var supportsDelete: Bool {
            (capabilities & Capabilities.delete.rawValue) != 0
        }
        var supportsLiveSync: Bool {
            (capabilities & Capabilities.liveSync.rawValue) != 0
        }
        var supportsStandby: Bool {
            (capabilities & Capabilities.standby.rawValue) != 0
        }
    }

    struct StandbyResponse: Equatable {
        let status: UInt8
        let inStandby: Bool
        let pwrErrCode: UInt8
    }

    struct DeleteResponse: Equatable {
        let status: UInt8
        let deletedMask: DeleteMask
        let remainingMediaType: UInt8
        let objID: UInt32
    }

    struct ThumbBatchResponse: Equatable {
        let status: UInt8
        let transport: TransportMode
        let packedCount: UInt16
        let totalBytes: UInt32
        let xferID: UInt32
    }

    struct AssetMetaResponse: Equatable {
        let status: UInt8
        let transport: TransportMode
        let assetKind: AssetKind
        let totalSize: UInt32
        let firstChunkSize: UInt32
        let nextChunkSize: UInt32
        let baseXferID: UInt32
        let totalChunks: UInt32
        let objID: UInt32
    }

    struct DiscoveryReply: Equatable {
        let protoVersion: UInt16
        let tcpPort: UInt16
        let budpPort: UInt16
        let flags: UInt16
        let sd1Count: UInt32
        let sd2Count: UInt32
        let cameraName: String

        var budpReady: Bool { (flags & 1) != 0 && budpPort != 0 }
        var highSpeed: Bool { (flags & 2) != 0 }
    }

    // MARK: - Frame Encode / Decode

    static func encodeFrame(type: UInt8, flags: UInt8 = 0, reqID: UInt16, payload: Data = Data()) -> Data {
        var out = Data(capacity: frameHeaderSize + payload.count)
        appendLE(frameMagic, to: &out)
        out.append(type)
        out.append(flags)
        appendLE(reqID, to: &out)
        appendLE(UInt32(payload.count), to: &out)
        out.append(payload)
        return out
    }

    static func decodeHeader(_ data: Data) -> (type: UInt8, flags: UInt8, reqID: UInt16, payloadLen: UInt32)? {
        guard data.count >= frameHeaderSize else { return nil }
        let magic = readU32LE(data, at: 0)
        guard magic == frameMagic else { return nil }
        return (
            type: data[data.startIndex + 4],
            flags: data[data.startIndex + 5],
            reqID: readU16LE(data, at: 6),
            payloadLen: readU32LE(data, at: 8)
        )
    }

    // MARK: - Discovery Packets

    static func encodeDiscoveryProbe() -> Data {
        var d = Data(capacity: 8)
        appendLE(discMagic, to: &d)
        appendLE(version, to: &d)
        appendLE(UInt16(0), to: &d)
        return d
    }

    static func decodeDiscoveryReply(_ data: Data) -> DiscoveryReply? {
        guard data.count >= discReplySize else { return nil }
        guard readU32LE(data, at: 0) == discMagic else { return nil }
        return DiscoveryReply(
            protoVersion: readU16LE(data, at: 4),
            tcpPort: readU16LE(data, at: 6),
            budpPort: readU16LE(data, at: 8),
            flags: readU16LE(data, at: 10),
            sd1Count: readU32LE(data, at: 12),
            sd2Count: readU32LE(data, at: 16),
            cameraName: readCString(data, at: 20, maxLen: 28)
        )
    }

    // MARK: - Control Requests

    static func encodeHelloPayload(clientBUDPPort: UInt16, flags: ClientFlags) -> Data {
        var d = Data(capacity: 8)
        appendLE(version, to: &d)
        appendLE(clientBUDPPort, to: &d)
        appendLE(flags.rawValue, to: &d)
        return d
    }

    static func encodeListPayload(slot: UInt8, forceRescan: Bool, limit: UInt16, startIndex: UInt32) -> Data {
        var d = Data(capacity: 8)
        d.append(slot)
        d.append(forceRescan ? 1 : 0)
        appendLE(limit, to: &d)
        appendLE(startIndex, to: &d)
        return d
    }

    static func encodeThumbBatchPayload(objIDs: [UInt32]) -> Data {
        let clamped = Array(objIDs.prefix(thumbBatchMax))
        var d = Data(capacity: 4 + clamped.count * 4)
        appendLE(UInt16(clamped.count), to: &d)
        appendLE(UInt16(0), to: &d)
        for id in clamped { appendLE(id, to: &d) }
        return d
    }

    static func encodeMetaPayload(objID: UInt32) -> Data {
        var d = Data(capacity: 4)
        appendLE(objID, to: &d)
        return d
    }

    static func encodeGetAssetPayload(objID: UInt32, kind: AssetKind) -> Data {
        var d = Data(capacity: 8)
        appendLE(objID, to: &d)
        d.append(kind.rawValue)
        d.append(0)
        appendLE(UInt16(0), to: &d)
        return d
    }

    static func encodeStreamGoPayload(baseXferID: UInt32) -> Data {
        var d = Data(capacity: 4)
        appendLE(baseXferID, to: &d)
        return d
    }

    static func encodeSetPerfPayload(highSpeed: Bool) -> Data {
        Data([highSpeed ? 1 : 0, 0, 0, 0])
    }

    static func encodeSetStandbyPayload(enabled: Bool) -> Data {
        Data([enabled ? 1 : 0, 0, 0, 0])
    }

    static func decodeStandbyResponse(_ data: Data) -> StandbyResponse? {
        guard data.count >= 4 else { return nil }
        return StandbyResponse(
            status: data[data.startIndex + 0],
            inStandby: data[data.startIndex + 1] != 0,
            pwrErrCode: data[data.startIndex + 2]
        )
    }

    /// Encodes a 44-byte verified delete request matching `s5_gal_proto.h`:
    /// [0..3] obj_id | [4] slot_idx | [5] delete_mask | [6] media_type | [7] rsv
    /// [8..11] jpg_size | [12..15] raw_size | [16..23] dir[8] | [24..39] stem[16] | [40..43] rsv2
    static func encodeDeletePayload(item: CameraPhotoItem, mask: DeleteMask) -> Data {
        var d = Data(repeating: 0, count: deleteReqWireSize)
        func writeU32(_ off: Int, _ v: UInt32) {
            d[off + 0] = UInt8(v & 0xFF)
            d[off + 1] = UInt8((v >> 8) & 0xFF)
            d[off + 2] = UInt8((v >> 16) & 0xFF)
            d[off + 3] = UInt8((v >> 24) & 0xFF)
        }
        func writeASCII(_ off: Int, _ str: String, maxLen: Int) {
            let bytes = Array(str.utf8.prefix(maxLen))
            for i in 0..<bytes.count { d[off + i] = bytes[i] }
        }
        writeU32(0, item.objID)
        d[4] = UInt8(item.slotIndex & 0xFF)
        d[5] = mask.rawValue
        d[6] = item.mediaType.rawValue
        d[7] = 0
        writeU32(8, item.jpgSize)
        writeU32(12, item.rawSize)
        writeASCII(16, item.dirName, maxLen: 8)
        writeASCII(24, item.stem, maxLen: 16)
        return d
    }

    static func decodeDeleteResponse(_ data: Data) -> DeleteResponse? {
        guard data.count >= deleteRspWireSize else { return nil }
        return DeleteResponse(
            status: data[data.startIndex + 0],
            deletedMask: DeleteMask(rawValue: data[data.startIndex + 1]),
            remainingMediaType: data[data.startIndex + 2],
            objID: readU32LE(data, at: 4)
        )
    }

    static func decodeStatusResponse(_ data: Data) -> StatusResponse? {
        guard data.count >= statusRspWireSize else { return nil }
        return StatusResponse(
            changeSeq: readU32LE(data, at: 0),
            sd1Count: readU32LE(data, at: 4),
            sd2Count: readU32LE(data, at: 8),
            flags: readU32LE(data, at: 12)
        )
    }

    // MARK: - Control Responses

    static func decodeHelloResponse(_ data: Data) -> HelloResponse? {
        guard data.count >= 48 else { return nil }
        return HelloResponse(
            protoVersion: readU16LE(data, at: 0),
            cameraBUDPPort: readU16LE(data, at: 2),
            capabilities: readU32LE(data, at: 4),
            maxChunkSize: readU32LE(data, at: 8),
            sd1Count: readU32LE(data, at: 12),
            sd2Count: readU32LE(data, at: 16),
            model: readCString(data, at: 20, maxLen: 28)
        )
    }

    static func decodeListResponse(_ data: Data) -> (total: UInt32, start: UInt32, items: [CameraPhotoItem])? {
        guard data.count >= 12 else { return nil }
        let total = readU32LE(data, at: 0)
        let start = readU32LE(data, at: 4)
        let count = Int(readU32LE(data, at: 8))
        guard data.count >= 12 + count * listEntryWireSize else { return nil }

        var items: [CameraPhotoItem] = []
        items.reserveCapacity(count)
        for i in 0..<count {
            let off = 12 + i * listEntryWireSize
            let objID = readU32LE(data, at: off + 0)
            let jpgSize = readU32LE(data, at: off + 4)
            let rawSize = readU32LE(data, at: off + 8)
            let year = Int(readU16LE(data, at: off + 12))
            let month = Int(data[data.startIndex + off + 14])
            let day = Int(data[data.startIndex + off + 15])
            let hour = Int(data[data.startIndex + off + 16])
            let minute = Int(data[data.startIndex + off + 17])
            let second = Int(data[data.startIndex + off + 18])
            let slotIndex = Int(data[data.startIndex + off + 19])
            let mediaType = CameraMediaType(rawValue: data[data.startIndex + off + 20]) ?? .jpeg
            let flags = data[data.startIndex + off + 21]
            let rawStem = readCString(data, at: off + 24, maxLen: 16)
            let rawDirName = readCString(data, at: off + 40, maxLen: 8)
            let stem = sanitizePathComponent(rawStem)
            let dirName = sanitizePathComponent(rawDirName)

            let safeYear = (2000...2099).contains(year) ? year : 2026
            let safeMonth = (1...12).contains(month) ? month : 1
            let safeDay = (1...31).contains(day) ? day : 1
            let safeHour = (0...23).contains(hour) ? hour : 0
            let safeMin = (0...59).contains(minute) ? minute : 0
            let safeSec = (0...59).contains(second) ? second : 0

            let wallClock = String(
                format: "%04d%02d%02d_%02d%02d%02d",
                safeYear, safeMonth, safeDay, safeHour, safeMin, safeSec
            )

            var comps = DateComponents()
            comps.year = safeYear
            comps.month = safeMonth
            comps.day = safeDay
            comps.hour = safeHour
            comps.minute = safeMin
            comps.second = safeSec
            let captureDate = Calendar.current.date(from: comps) ?? Date(timeIntervalSince1970: 0)

            items.append(CameraPhotoItem(
                objID: objID,
                slotIndex: slotIndex,
                mediaType: mediaType,
                stem: stem,
                dirName: dirName,
                jpgSize: jpgSize,
                rawSize: rawSize,
                captureDate: captureDate,
                captureWallClock: wallClock,
                isHSP: (flags & 1) != 0,
                knownHasGPS: (flags & 2) != 0,
                isProtected: (flags & 4) != 0
            ))
        }
        return (total, start, items)
    }

    static func decodeThumbBatchResponse(_ data: Data) -> ThumbBatchResponse? {
        guard data.count >= 12 else { return nil }
        return ThumbBatchResponse(
            status: data[data.startIndex + 0],
            transport: TransportMode(rawValue: data[data.startIndex + 1]) ?? .tcp,
            packedCount: readU16LE(data, at: 2),
            totalBytes: readU32LE(data, at: 4),
            xferID: readU32LE(data, at: 8)
        )
    }

    static func unpackThumbBatchBlob(_ blob: Data) -> [(objID: UInt32, jpegData: Data)] {
        var results: [(UInt32, Data)] = []
        var off = 0
        while off + 8 <= blob.count {
            let oid = readU32LE(blob, at: off)
            let len = Int(readU32LE(blob, at: off + 4))
            off += 8
            guard len >= 0, off + len <= blob.count else { break }
            if len >= 64 {
                let slice = blob.subdata(in: (blob.startIndex + off)..<(blob.startIndex + off + len))
                results.append((oid, slice))
            }
            off += len
        }
        return results
    }

    static func decodeAssetMetaResponse(_ data: Data) -> AssetMetaResponse? {
        guard data.count >= 28 else { return nil }
        return AssetMetaResponse(
            status: data[data.startIndex + 0],
            transport: TransportMode(rawValue: data[data.startIndex + 1]) ?? .tcp,
            assetKind: AssetKind(rawValue: data[data.startIndex + 2]) ?? .preview,
            totalSize: readU32LE(data, at: 4),
            firstChunkSize: readU32LE(data, at: 8),
            nextChunkSize: readU32LE(data, at: 12),
            baseXferID: readU32LE(data, at: 16),
            totalChunks: readU32LE(data, at: 20),
            objID: readU32LE(data, at: 24)
        )
    }

    static func decodeExifInfo(_ data: Data) -> PhotoExifMetadata? {
        guard data.count >= exifWireSize else { return nil }
        let objID = readU32LE(data, at: 0)
        let flags = ExifFlags(rawValue: readU32LE(data, at: 4))
        let width = Int(readU16LE(data, at: 8))
        let height = Int(readU16LE(data, at: 10))
        let orientation = Int(readU16LE(data, at: 12))
        let focal35 = Int(readU16LE(data, at: 14))
        let expNum = readU32LE(data, at: 16)
        let expDen = readU32LE(data, at: 20)
        let fnNum = readU32LE(data, at: 24)
        let fnDen = readU32LE(data, at: 28)
        let iso = Int(readU32LE(data, at: 32))
        let flNum = readU32LE(data, at: 36)
        let flDen = readU32LE(data, at: 40)
        let evNum = Int32(bitPattern: readU32LE(data, at: 44))
        let evDen = readU32LE(data, at: 48)
        let metering = Int(readU16LE(data, at: 52))
        let wb = Int(readU16LE(data, at: 54))
        let prog = Int(readU16LE(data, at: 56))
        let flash = Int(readU16LE(data, at: 58))
        let cs = Int(readU16LE(data, at: 60))
        let lat1e7 = Int32(bitPattern: readU32LE(data, at: 64))
        let lon1e7 = Int32(bitPattern: readU32LE(data, at: 68))
        let altCm = Int32(bitPattern: readU32LE(data, at: 72))

        let dateTaken = readCString(data, at: 92, maxLen: 20)
        let offsetTime = readCString(data, at: 112, maxLen: 8)
        let cameraModel = readCString(data, at: 120, maxLen: 24)
        let lensModel = readCString(data, at: 144, maxLen: 52)

        var coord: CLLocationCoordinate2D? = nil
        if flags.contains(.hasGPS) {
            let lat = Double(lat1e7) / 1e7
            let lon = Double(lon1e7) / 1e7
            if (-90.0...90.0).contains(lat), (-180.0...180.0).contains(lon), !(lat1e7 == 0 && lon1e7 == 0) {
                coord = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            }
        }
        let altMeters: Double? = flags.contains(.hasAlt) ? (Double(altCm) / 100.0) : nil

        return PhotoExifMetadata(
            objID: objID,
            width: width > 0 ? width : nil,
            height: height > 0 ? height : nil,
            orientation: orientation > 0 ? orientation : 1,
            exposureNum: expDen > 0 ? expNum : nil,
            exposureDen: expDen > 0 ? expDen : nil,
            fNumber: fnDen > 0 ? Double(fnNum) / Double(fnDen) : nil,
            iso: iso > 0 ? iso : nil,
            focalLengthMM: flDen > 0 ? Double(flNum) / Double(flDen) : nil,
            focalLength35MM: focal35 > 0 ? focal35 : nil,
            evBias: evDen > 0 ? Double(evNum) / Double(evDen) : nil,
            meteringMode: metering > 0 ? metering : nil,
            whiteBalance: flags.contains(.valid) ? wb : nil,
            exposureProgram: prog > 0 ? prog : nil,
            flash: flags.contains(.valid) ? flash : nil,
            colorSpace: cs > 0 ? cs : nil,
            dateTaken: dateTaken.isEmpty ? nil : dateTaken,
            offsetTime: offsetTime.isEmpty ? nil : offsetTime,
            cameraModel: cameraModel.isEmpty ? nil : cameraModel,
            lensModel: lensModel.isEmpty ? nil : lensModel,
            coordinate: coord,
            altitudeMeters: altMeters,
            hasEmbeddedPreview: flags.contains(.hasPreview)
        )
    }

    // MARK: - BUDP SACK Wire Encoding

    static func encodeBUDPSACK(xferID: UInt32, base: UInt32, mask: [UInt32]) -> Data {
        var d = Data(capacity: BUDP.sackSize)
        appendLE(BUDP.sackMagic, to: &d)
        appendLE(xferID, to: &d)
        appendLE(base, to: &d)
        for i in 0..<8 {
            appendLE(i < mask.count ? mask[i] : 0, to: &d)
        }
        return d
    }

    // MARK: - Little-Endian Helpers

    static func appendLE(_ v: UInt16, to data: inout Data) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    static func appendLE(_ v: UInt32, to data: inout Data) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    static func readU16LE(_ data: Data, at offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        return UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
    }

    static func readU32LE(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }

    static func readCString(_ data: Data, at offset: Int, maxLen: Int) -> String {
        let start = data.startIndex + offset
        let end = min(data.endIndex, start + maxLen)
        guard start < end else { return "" }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(end - start)
        for idx in start..<end {
            let b = data[idx]
            if b == 0 { break }
            bytes.append(b)
        }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strips path separators and traversal segments from camera-supplied directory/stem names.
    static func sanitizePathComponent(_ raw: String) -> String {
        let filtered = raw.map { ch -> Character in
            if ch == "/" || ch == "\\" || ch == "\0" { return "_" }
            return ch
        }
        var s = String(filtered).trimmingCharacters(in: .whitespacesAndNewlines)
        while s.contains("..") {
            s = s.replacingOccurrences(of: "..", with: "_")
        }
        return (s.isEmpty || s == ".") ? "UNKNOWN" : s
    }
}
