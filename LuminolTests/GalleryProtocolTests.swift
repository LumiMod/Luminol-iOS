import XCTest
import CoreLocation
@testable import Luminol

final class GalleryProtocolTests: XCTestCase {
    func testFrameHeaderEncodeDecode() {
        let payload = Data([0x11, 0x22, 0x33, 0x44])
        let frame = GalleryProtocol.encodeFrame(type: GalleryProtocol.Cmd.hello.rawValue, flags: 0x05, reqID: 0x1234, payload: payload)
        XCTAssertEqual(frame.count, 16)
        // Magic "LGL1" LE = 4C 47 4C 31
        XCTAssertEqual(Array(frame.prefix(4)), [0x4C, 0x47, 0x4C, 0x31])
        let hdr = GalleryProtocol.decodeHeader(frame)
        XCTAssertNotNil(hdr)
        XCTAssertEqual(hdr?.type, GalleryProtocol.Cmd.hello.rawValue)
        XCTAssertEqual(hdr?.flags, 0x05)
        XCTAssertEqual(hdr?.reqID, 0x1234)
        XCTAssertEqual(hdr?.payloadLen, 4)
    }

    func testDiscoveryReplyDecode() {
        var raw = Data(repeating: 0, count: 48)
        // Magic "LGLD" LE
        raw[0] = 0x4C; raw[1] = 0x47; raw[2] = 0x4C; raw[3] = 0x44
        raw[4] = 1; raw[5] = 0 // proto_ver = 1
        raw[6] = 0xD4; raw[7] = 0x15 // tcp_port = 5588
        raw[8] = 0x39; raw[9] = 0x30 // budp_port = 12345
        raw[10] = 0x03; raw[11] = 0x00 // budpReady + highSpeed
        raw[12] = 42 // sd1Count = 42
        raw[16] = 7  // sd2Count = 7
        let name = Array("LUMIX DC-S5".utf8)
        for (i, b) in name.enumerated() { raw[20 + i] = b }

        let rep = GalleryProtocol.decodeDiscoveryReply(raw)
        XCTAssertNotNil(rep)
        XCTAssertEqual(rep?.tcpPort, 5588)
        XCTAssertEqual(rep?.budpPort, 12345)
        XCTAssertEqual(rep?.budpReady, true)
        XCTAssertEqual(rep?.highSpeed, true)
        XCTAssertEqual(rep?.sd1Count, 42)
        XCTAssertEqual(rep?.sd2Count, 7)
        XCTAssertEqual(rep?.cameraName, "LUMIX DC-S5")
    }

    func testExifWireParityWithCameraPlugin() {
        var raw = Data(repeating: 0, count: GalleryProtocol.exifWireSize)
        func putU16(_ off: Int, _ v: UInt16) {
            raw[off] = UInt8(v & 0xFF); raw[off + 1] = UInt8(v >> 8)
        }
        func putU32(_ off: Int, _ v: UInt32) {
            raw[off] = UInt8(v & 0xFF)
            raw[off + 1] = UInt8((v >> 8) & 0xFF)
            raw[off + 2] = UInt8((v >> 16) & 0xFF)
            raw[off + 3] = UInt8((v >> 24) & 0xFF)
        }
        func putStr(_ off: Int, _ s: String) {
            for (i, b) in Array(s.utf8).enumerated() { raw[off + i] = b }
        }

        putU32(0, 100005) // SD2 obj_id
        putU32(4, GalleryProtocol.ExifFlags([.valid, .hasGPS, .hasAlt, .hasLens, .hasPreview]).rawValue)
        putU16(8, 6000)
        putU16(10, 4000)
        putU16(12, 6)
        putU16(14, 50)
        putU32(16, 1); putU32(20, 1000) // 1/1000s
        putU32(24, 18); putU32(28, 10)  // f/1.8
        putU32(32, 400)                 // ISO 400
        putU32(36, 500); putU32(40, 10) // 50mm
        putU32(44, UInt32(bitPattern: Int32(-33))); putU32(48, 100) // -0.33 EV
        putU32(64, UInt32(bitPattern: Int32(356_762_000)))          // 35.6762 N
        putU32(68, UInt32(bitPattern: Int32(-1_396_503_000)))       // 139.6503 W
        putU32(72, UInt32(bitPattern: Int32(-4250)))                // -42.5 m
        putStr(92, "2026:12:23 14:30:05")
        putStr(112, "+08:00")
        putStr(120, "DC-S5")
        putStr(144, "LUMIX S 50/F1.8")

        let meta = GalleryProtocol.decodeExifInfo(raw)
        XCTAssertNotNil(meta)
        XCTAssertEqual(meta?.objID, 100005)
        XCTAssertEqual(meta?.width, 6000)
        XCTAssertEqual(meta?.height, 4000)
        XCTAssertEqual(meta?.shutterText, "1/1000s")
        XCTAssertEqual(meta?.apertureText, "f/1.8")
        XCTAssertEqual(meta?.iso, 400)
        XCTAssertEqual(meta?.focalText, "50mm")
        XCTAssertEqual(meta?.evBiasText, "-0.3 EV")
        XCTAssertEqual(meta?.cameraModel, "DC-S5")
        XCTAssertEqual(meta?.lensModel, "LUMIX S 50/F1.8")
        XCTAssertEqual(meta?.coordinate?.latitude ?? 0, 35.6762, accuracy: 1e-6)
        XCTAssertEqual(meta?.coordinate?.longitude ?? 0, -139.6503, accuracy: 1e-6)
        XCTAssertEqual(meta?.altitudeMeters ?? 0, -42.5, accuracy: 0.01)
        XCTAssertEqual(meta?.hasEmbeddedPreview, true)
    }

    func testBUDPSackWindowReorderingAndCompletion() {
        // 3 packets total (1460 + 1460 + 80 = 3000 bytes)
        var win = BUDPSackWindow(totalLen: 3000)
        XCTAssertEqual(win.totalPackets, 3)
        XCTAssertEqual(win.expectedPayloadLen(for: 0), 1460)
        XCTAssertEqual(win.expectedPayloadLen(for: 2), 80)

        // Packet 2 arrives out of order first -> base stays 0, bit 2 set
        XCTAssertTrue(win.markReceived(seq: 2))
        XCTAssertEqual(win.base, 0)
        XCTAssertEqual(win.mask[0], 1 << 2)
        XCTAssertEqual(win.contiguousBytes, 0)

        // Packet 0 arrives -> base advances to 1, bit 2 shifts down to bit 1
        XCTAssertTrue(win.markReceived(seq: 0))
        XCTAssertEqual(win.base, 1)
        XCTAssertEqual(win.mask[0], 1 << 1)
        XCTAssertEqual(win.contiguousBytes, 1460)

        // Duplicate packet 0 ignored
        XCTAssertFalse(win.markReceived(seq: 0))
        XCTAssertEqual(win.duplicatePackets, 1)

        // Packet 1 fills the hole -> base jumps straight to 3 (complete!)
        XCTAssertTrue(win.markReceived(seq: 1))
        XCTAssertEqual(win.base, 3)
        XCTAssertTrue(win.isComplete)
        XCTAssertEqual(win.contiguousBytes, 3000)

        let sack = GalleryProtocol.encodeBUDPSACK(xferID: 99, base: win.base, mask: win.mask)
        XCTAssertEqual(sack.count, 44)
        XCTAssertEqual(GalleryProtocol.readU32LE(sack, at: 0), GalleryProtocol.BUDP.sackMagic)
        XCTAssertEqual(GalleryProtocol.readU32LE(sack, at: 4), 99)
        XCTAssertEqual(GalleryProtocol.readU32LE(sack, at: 8), 3)
    }

    func testThumbBatchUnpack() {
        var blob = Data()
        let jpg1 = Data([0xFF, 0xD8] + Array(repeating: 0xAA, count: 70) + [0xFF, 0xD9])
        let jpg2 = Data([0xFF, 0xD8] + Array(repeating: 0xBB, count: 80) + [0xFF, 0xD9])
        GalleryProtocol.appendLE(UInt32(10), to: &blob)
        GalleryProtocol.appendLE(UInt32(jpg1.count), to: &blob)
        blob.append(jpg1)
        GalleryProtocol.appendLE(UInt32(20), to: &blob)
        GalleryProtocol.appendLE(UInt32(jpg2.count), to: &blob)
        blob.append(jpg2)

        let unpacked = GalleryProtocol.unpackThumbBatchBlob(blob)
        XCTAssertEqual(unpacked.count, 2)
        XCTAssertEqual(unpacked[0].objID, 10)
        XCTAssertEqual(unpacked[0].jpegData, jpg1)
        XCTAssertEqual(unpacked[1].objID, 20)
        XCTAssertEqual(unpacked[1].jpegData, jpg2)
    }

    func testWGS84ToGCJ02ChinaMapCorrection() {
        // Mainland China (Shanghai, Beijing, Chengdu) -> GCJ-02 correction applied
        let sh = CLLocationCoordinate2D(latitude: 31.1011944, longitude: 121.5153528)
        XCTAssertTrue(GeoCoordinateTransform.isInMainlandChina(sh))
        let gcj = GeoCoordinateTransform.wgs84ToGCJ02(sh)
        XCTAssertEqual(gcj.latitude, 31.09928, accuracy: 0.0005)
        XCTAssertEqual(gcj.longitude, 121.51984, accuracy: 0.0005)

        XCTAssertTrue(GeoCoordinateTransform.isInMainlandChina(CLLocationCoordinate2D(latitude: 39.9042, longitude: 116.4074))) // Beijing
        XCTAssertTrue(GeoCoordinateTransform.isInMainlandChina(CLLocationCoordinate2D(latitude: 30.5728, longitude: 104.0668))) // Chengdu
        XCTAssertTrue(GeoCoordinateTransform.isInMainlandChina(CLLocationCoordinate2D(latitude: 18.2528, longitude: 109.5119))) // Sanya
        XCTAssertTrue(GeoCoordinateTransform.isInMainlandChina(CLLocationCoordinate2D(latitude: 22.5431, longitude: 114.0579))) // Shenzhen
        XCTAssertTrue(GeoCoordinateTransform.isInMainlandChina(CLLocationCoordinate2D(latitude: 22.2710, longitude: 113.5767))) // Zhuhai
        XCTAssertTrue(GeoCoordinateTransform.isInMainlandChina(CLLocationCoordinate2D(latitude: 38.9140, longitude: 121.6147))) // Dalian

        // Overseas & nearby neighbors + HK/Macau/Taiwan MUST NOT be shifted!
        let overseas: [(String, Double, Double)] = [
            ("Tokyo",    35.6762, 139.6503),
            ("Fukuoka",  33.5902, 130.4017),
            ("Okinawa",  26.2124, 127.6809),
            ("Seoul",    37.5665, 126.9780),
            ("Hanoi",    21.0278, 105.8342),
            ("Taipei",   25.0330, 121.5654),
            ("HongKong", 22.3193, 114.1694),
            ("Macau",    22.1987, 113.5439),
            ("NewYork",  40.7128, -74.0060),
        ]
        for (name, lat, lon) in overseas {
            let c = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            XCTAssertFalse(GeoCoordinateTransform.isInMainlandChina(c), "\(name) must not be treated as Mainland China")
            let out = GeoCoordinateTransform.wgs84ToGCJ02(c)
            XCTAssertEqual(out.latitude, lat, accuracy: 1e-9, "\(name) lat shifted")
            XCTAssertEqual(out.longitude, lon, accuracy: 1e-9, "\(name) lon shifted")
        }

        // Forced GCJ-02 (when CLPlacemark isoCountryCode == "CN" or user toggles manually) must always transform
        let forced = GeoCoordinateTransform.wgs84ToGCJ02(CLLocationCoordinate2D(latitude: 22.50, longitude: 114.05), force: true)
        XCTAssertNotEqual(forced.latitude, 22.50, accuracy: 1e-4)
        XCTAssertNotEqual(forced.longitude, 114.05, accuracy: 1e-4)
    }

    func testStandbyProtocolCodecAndFlags() {
        let cliFlags: GalleryProtocol.ClientFlags = [.useBUDP, .enterStandby]
        XCTAssertEqual(cliFlags.rawValue, (1 << 0) | (1 << 2))
        let helloPayload = GalleryProtocol.encodeHelloPayload(clientBUDPPort: 50000, flags: cliFlags)
        XCTAssertEqual(helloPayload.count, 8)
        XCTAssertEqual(GalleryProtocol.readU32LE(helloPayload, at: 4), cliFlags.rawValue)

        var helloRsp = Data(repeating: 0, count: 48)
        helloRsp[4] = 0x80 // liveSync
        helloRsp[5] = 0x01 // standby (1 << 8)
        let decodedHello = GalleryProtocol.decodeHelloResponse(helloRsp)
        XCTAssertNotNil(decodedHello)
        XCTAssertTrue(decodedHello!.supportsLiveSync)
        XCTAssertTrue(decodedHello!.supportsStandby)

        var statusRsp = Data(repeating: 0, count: 16)
        statusRsp[12] = UInt8(GalleryProtocol.StatusFlags.standby.rawValue)
        let decodedStatus = GalleryProtocol.decodeStatusResponse(statusRsp)
        XCTAssertNotNil(decodedStatus)
        XCTAssertTrue(decodedStatus!.isStandby)
        XCTAssertFalse(decodedStatus!.isBusy)

        let onPayload = GalleryProtocol.encodeSetStandbyPayload(enabled: true)
        XCTAssertEqual(Array(onPayload), [1, 0, 0, 0])
        let offPayload = GalleryProtocol.encodeSetStandbyPayload(enabled: false)
        XCTAssertEqual(Array(offPayload), [0, 0, 0, 0])

        let stbRsp = GalleryProtocol.decodeStandbyResponse(Data([0, 1, 0, 0]))
        XCTAssertEqual(stbRsp, GalleryProtocol.StandbyResponse(status: 0, inStandby: true, pwrErrCode: 0))
        // Non-zero startIndex Data slice decoding
        let padded = Data([0xAA, 0xBB, 0, 1, 0, 0, 0xCC])
        let sliced = padded[2..<6]
        XCTAssertEqual(GalleryProtocol.decodeStandbyResponse(sliced), GalleryProtocol.StandbyResponse(status: 0, inStandby: true, pwrErrCode: 0))
        let errRsp = GalleryProtocol.decodeStandbyResponse(Data([3, 0, 4, 0]))
        XCTAssertEqual(errRsp, GalleryProtocol.StandbyResponse(status: 3, inStandby: false, pwrErrCode: 4))
        XCTAssertNil(GalleryProtocol.decodeStandbyResponse(Data([0, 1])))
        // Truncated meta/list payloads fail closed
        XCTAssertNil(GalleryProtocol.decodeAssetMetaResponse(Data(repeating: 0, count: 12)))
        var truncList = Data(repeating: 0, count: 12)
        truncList[8] = 2 // claims 2 entries but has 0 entry bytes
        XCTAssertNil(GalleryProtocol.decodeListResponse(truncList))
    }
}
