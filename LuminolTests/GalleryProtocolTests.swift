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
        // Shanghai WGS-84 -> GCJ-02 shifts ~450-500m (dLat ~ -0.0019, dLon ~ +0.0045)
        let sh = CLLocationCoordinate2D(latitude: 31.1011944, longitude: 121.5153528)
        XCTAssertTrue(GeoCoordinateTransform.isInMainlandChina(sh))
        let gcj = GeoCoordinateTransform.wgs84ToGCJ02(sh)
        XCTAssertEqual(gcj.latitude, 31.09928, accuracy: 0.0005)
        XCTAssertEqual(gcj.longitude, 121.51984, accuracy: 0.0005)

        // Overseas (Tokyo) & HK/Taiwan must NOT be shifted
        let tokyo = CLLocationCoordinate2D(latitude: 35.6762, longitude: 139.6503)
        XCTAssertFalse(GeoCoordinateTransform.isInMainlandChina(tokyo))
        let tokyoOut = GeoCoordinateTransform.wgs84ToGCJ02(tokyo)
        XCTAssertEqual(tokyoOut.latitude, tokyo.latitude, accuracy: 1e-9)
        XCTAssertEqual(tokyoOut.longitude, tokyo.longitude, accuracy: 1e-9)

        let hk = CLLocationCoordinate2D(latitude: 22.3193, longitude: 114.1694)
        XCTAssertFalse(GeoCoordinateTransform.isInMainlandChina(hk))
    }
}
