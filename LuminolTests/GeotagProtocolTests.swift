import XCTest
@testable import Luminol

final class GeotagProtocolTests: XCTestCase {
    func testEncodeGPSFixMatchesDCS5Native16B() throws {
        // 2025-12-17 09:46:40 UTC -> unix 1765964800 -> gps_epoch = 1450000000
        let ts = Date(timeIntervalSince1970: Double(GeotagProtocol.gpsEpochUnixOffset + 1_450_000_000))
        let pkt = try XCTUnwrap(
            GeotagProtocol.encodeGPSFix(
                latitude: 35.6812362,
                longitude: 139.7671248,
                altitudeMeters: 42.4,
                timestamp: ts
            )
        )
        XCTAssertEqual(pkt.count, 16)
        XCTAssertEqual(readU32LE(pkt, 0), 1_450_000_000)
        XCTAssertEqual(Int32(bitPattern: readU32LE(pkt, 4)), 356_812_362)
        XCTAssertEqual(Int32(bitPattern: readU32LE(pkt, 8)), 1_397_671_248)
        XCTAssertEqual(Int16(bitPattern: readU16LE(pkt, 12)), 42)
        XCTAssertEqual(pkt[14], 0x41) // 'A'
        XCTAssertEqual(pkt[15], 0x00)
    }

    func testEncodeGPSRejectsNullIslandAndOutOfRange() {
        let now = Date()
        XCTAssertNil(GeotagProtocol.encodeGPSFix(latitude: 0, longitude: 0, altitudeMeters: 0, timestamp: now))
        XCTAssertNil(GeotagProtocol.encodeGPSFix(latitude: 91, longitude: 10, altitudeMeters: 0, timestamp: now))
        XCTAssertNil(GeotagProtocol.encodeGPSFix(latitude: 10, longitude: -181, altitudeMeters: 0, timestamp: now))
        XCTAssertNil(GeotagProtocol.encodeGPSFix(latitude: .nan, longitude: 10, altitudeMeters: 0, timestamp: now))
        XCTAssertNil(GeotagProtocol.encodeGPSFix(latitude: 10, longitude: .infinity, altitudeMeters: 0, timestamp: now))
        XCTAssertNil(GeotagProtocol.encodeGPSFix(latitude: 10, longitude: 10, altitudeMeters: 0, timestamp: Date(timeIntervalSince1970: .nan)))
    }

    func testEncodeGPSNegativeCoordsAndClamping() throws {
        // Southern & Western hemisphere + negative altitude
        let pkt = try XCTUnwrap(
            GeotagProtocol.encodeGPSFix(
                latitude: -33.8688197,
                longitude: -151.2092955,
                altitudeMeters: -120.6,
                timestamp: Date.distantPast
            )
        )
        XCTAssertEqual(readU32LE(pkt, 0), 0) // pre-1980 clamped to 0
        XCTAssertEqual(Int32(bitPattern: readU32LE(pkt, 4)), -338_688_197)
        XCTAssertEqual(Int32(bitPattern: readU32LE(pkt, 8)), -1_512_092_955)
        XCTAssertEqual(Int16(bitPattern: readU16LE(pkt, 12)), -121)

        // Altitude clamping & NaN fallback + distantFuture epoch clamping
        let pktHi = try XCTUnwrap(
            GeotagProtocol.encodeGPSFix(latitude: 10, longitude: 20, altitudeMeters: 99_999, timestamp: Date.distantFuture)
        )
        XCTAssertEqual(readU32LE(pktHi, 0), GeotagProtocol.gpsEpochMax)
        XCTAssertEqual(Int16(bitPattern: readU16LE(pktHi, 12)), 30_000)

        let pktNanAlt = try XCTUnwrap(
            GeotagProtocol.encodeGPSFix(latitude: 10, longitude: 20, altitudeMeters: .nan, timestamp: Date())
        )
        XCTAssertEqual(Int16(bitPattern: readU16LE(pktNanAlt, 12)), 0)
    }

    func testEncodeGPSClear() {
        let pkt = GeotagProtocol.encodeGPSClear()
        XCTAssertEqual(pkt.count, 16)
        for i in 0..<16 {
            XCTAssertEqual(pkt[i], i == 14 ? 0x56 : 0x00)
        }
    }

    func testEncodeTimeSyncUTCAndDST() throws {
        // 2026-07-04 12:34:56 UTC in America/New_York (EDT: standard UTC-5 = -300 min, DST = 1)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 7, day: 4, hour: 12, minute: 34, second: 56)))
        let ny = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let pkt = try XCTUnwrap(GeotagProtocol.encodeTimeSync(date: date, timeZone: ny))

        XCTAssertEqual(pkt.count, 10)
        XCTAssertEqual(readU16LE(pkt, 0), 2026)
        XCTAssertEqual(pkt[2], 7)
        XCTAssertEqual(pkt[3], 4)
        XCTAssertEqual(pkt[4], 12)
        XCTAssertEqual(pkt[5], 34)
        XCTAssertEqual(pkt[6], 56)
        XCTAssertEqual(Int16(bitPattern: readU16LE(pkt, 7)), -300)
        XCTAssertEqual(pkt[9], 1)

        // Non-DST standard timezone (Asia/Shanghai = +480, DST = 0)
        let sh = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let pktSH = try XCTUnwrap(GeotagProtocol.encodeTimeSync(date: date, timeZone: sh))
        XCTAssertEqual(Int16(bitPattern: readU16LE(pktSH, 7)), 480)
        XCTAssertEqual(pktSH[9], 0)

        // Half-hour / 45-min offsets (India +330, Nepal +345)
        let kol = try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata"))
        let pktIN = try XCTUnwrap(GeotagProtocol.encodeTimeSync(date: date, timeZone: kol))
        XCTAssertEqual(Int16(bitPattern: readU16LE(pktIN, 7)), 330)

        let ktm = try XCTUnwrap(TimeZone(identifier: "Asia/Kathmandu"))
        let pktNP = try XCTUnwrap(GeotagProtocol.encodeTimeSync(date: date, timeZone: ktm))
        XCTAssertEqual(Int16(bitPattern: readU16LE(pktNP, 7)), 345)

        // Out-of-range years rejected
        let y1999 = try XCTUnwrap(cal.date(from: DateComponents(year: 1999, month: 12, day: 31, hour: 23, minute: 59, second: 59)))
        XCTAssertNil(GeotagProtocol.encodeTimeSync(date: y1999, timeZone: sh))
    }

    func testDecodeCameraStatusAndSlices() throws {
        let raw = Data([0x01, 0x0F, 0x01, 0x05, 0x2A, 0x00, 0x03, 0x00])
        let st = try XCTUnwrap(GeotagProtocol.decodeCameraStatus(raw))
        XCTAssertEqual(st.protoVersion, 1)
        XCTAssertTrue(st.flags.contains(.hasFix))
        XCTAssertTrue(st.flags.contains(.lowPowerActive))
        XCTAssertEqual(st.command, .needFix)
        XCTAssertEqual(st.fixAgeSeconds, 10)
        XCTAssertEqual(st.gpsRxCount, 42)
        XCTAssertEqual(st.clkSyncCount, 3)

        // Non-zero startIndex Data slice + high-byte counters + 0xFF age + unknown cmd
        let padded = Data([0xAA, 0xBB, 0x01, 0x0A, 0x99, 0xFF, 0x34, 0x12, 0x78, 0x56])
        let slice = padded[2..<10]
        XCTAssertEqual(slice.startIndex, 2)
        let st2 = try XCTUnwrap(GeotagProtocol.decodeCameraStatus(slice))
        XCTAssertEqual(st2.protoVersion, 1)
        XCTAssertFalse(st2.flags.contains(.hasFix))
        XCTAssertEqual(st2.command, .info)
        XCTAssertNil(st2.fixAgeSeconds)
        XCTAssertEqual(st2.gpsRxCount, 0x1234)
        XCTAssertEqual(st2.clkSyncCount, 0x5678)

        // Short payload rejected
        XCTAssertNil(GeotagProtocol.decodeCameraStatus(Data([0x01, 0x02, 0x03])))
    }

    func testUUIDParityWithCameraFirmware() {
        XCTAssertEqual(GeotagProtocol.serviceUUID.uuidString, "7C4E0001-5A3B-4D9E-9F1A-6C8D2B4E0001")
        XCTAssertEqual(GeotagProtocol.gpsFixCharUUID.uuidString, "7C4E0002-5A3B-4D9E-9F1A-6C8D2B4E0001")
        XCTAssertEqual(GeotagProtocol.timeSyncCharUUID.uuidString, "7C4E0003-5A3B-4D9E-9F1A-6C8D2B4E0001")
        XCTAssertEqual(GeotagProtocol.camStatusCharUUID.uuidString, "7C4E0004-5A3B-4D9E-9F1A-6C8D2B4E0001")
    }

    func testEncodeWifiCommandMatchesCameraWireFormat() {
        let pkt = GeotagProtocol.encodeWifiCommand(
            op: .startAP5G,
            flags: [.highSpeed],
            seq: 7
        )
        XCTAssertEqual(pkt, Data([0x01, 0x01, 0x01, 0x07]))

        let stopPkt = GeotagProtocol.encodeWifiCommand(
            op: .stopWifi,
            flags: [.stopGallery],
            seq: 9
        )
        XCTAssertEqual(stopPkt, Data([0x01, 0x03, 0x02, 0x09]))
    }

    func testDecodeWifiStatusAPReadyWithCreds() throws {
        let ssid = Array("Luminol-S5-1A2B".utf8)
        let psk = Array("ABCDEFGHJK".utf8)
        var raw = Data([
            0x01,                   // proto
            0x02,                   // AP_READY
            0x0F,                   // loaded | running | highSpeed | apOwned
            0x05,                   // 5 GHz
            36,                     // channel 36
            0x00,                   // err_code = none
            0x07,                   // last_seq
            UInt8(ssid.count),      // ssid_len = 15
            192, 168, 54, 1,        // ipv4_be (192.168.54.1)
            0xD4, 0x15,             // tcp_port = 5588 (LE)
            UInt8(psk.count),       // psk_len = 10
            0x00                    // reserved
        ])
        raw.append(contentsOf: ssid)
        raw.append(contentsOf: psk)

        let st = try XCTUnwrap(GeotagProtocol.decodeWifiStatus(raw))
        XCTAssertEqual(st.protoVersion, 1)
        XCTAssertEqual(st.state, .apReady)
        XCTAssertTrue(st.flags.contains(.galiosLoaded))
        XCTAssertTrue(st.flags.contains(.galiosRunning))
        XCTAssertTrue(st.flags.contains(.highSpeed))
        XCTAssertTrue(st.flags.contains(.apOwned))
        XCTAssertEqual(st.bandGHz, 5)
        XCTAssertEqual(st.channel, 36)
        XCTAssertEqual(st.errCode, .none)
        XCTAssertEqual(st.lastSeq, 7)
        XCTAssertEqual(st.ipAddress, "192.168.54.1")
        XCTAssertEqual(st.tcpPort, 5588)
        XCTAssertEqual(st.ssid, "Luminol-S5-1A2B")
        XCTAssertEqual(st.psk, "ABCDEFGHJK")
        XCTAssertFalse(st.isTruncated)

        // Verify withRedactedPSK scrubs PSK while preserving SSID and state
        let redacted = st.withRedactedPSK
        XCTAssertEqual(redacted.ssid, "Luminol-S5-1A2B")
        XCTAssertEqual(redacted.psk, "")
        XCTAssertEqual(redacted.state, .apReady)

        // Verify non-zero startIndex Data slice decoding
        var prefixed = Data([0xFF, 0xEE, 0xDD])
        prefixed.append(raw)
        let sliced = try XCTUnwrap(GeotagProtocol.decodeWifiStatus(prefixed.dropFirst(3)))
        XCTAssertEqual(sliced, st)
    }

    func testDecodeWifiStatusTruncatedMTUAndInvalidProto() throws {
        // 20-byte truncated notification (23B default BLE MTU) -> flags isTruncated = true without crashing
        let trunc = Data([
            0x01, 0x02, 0x03, 0x05, 36, 0x00, 0x04, 15,
            192, 168, 54, 1, 0xD4, 0x15, 10, 0x00,
            0x4C, 0x75, 0x6D, 0x69
        ])
        let st = try XCTUnwrap(GeotagProtocol.decodeWifiStatus(trunc))
        XCTAssertTrue(st.isTruncated)
        XCTAssertEqual(st.ssid, "Lumi")
        XCTAssertEqual(st.psk, "")

        // Wrong protocol version or too short -> nil
        var badProto = trunc
        badProto[0] = 0x02
        XCTAssertNil(GeotagProtocol.decodeWifiStatus(badProto))
        XCTAssertNil(GeotagProtocol.decodeWifiStatus(Data([0x01, 0x00, 0x00])))
    }

    func testDecodeCameraStatusHandlesNonZeroStartIndexAndRejectsBadProto() throws {
        let padded = Data([0xAA, 0xBB, 0x01, 0x05, 0x01, 0x05, 0x2A, 0x00, 0x03, 0x00])
        let slice = padded[2..<10]
        XCTAssertEqual(slice.startIndex, 2)
        let st = try XCTUnwrap(GeotagProtocol.decodeCameraStatus(slice))
        XCTAssertEqual(st.protoVersion, 1)
        XCTAssertTrue(st.flags.contains(.hasFix))
        XCTAssertTrue(st.flags.contains(.lowPowerActive))
        XCTAssertEqual(st.command, .needFix)
        XCTAssertEqual(st.fixAgeSeconds, 10)
        XCTAssertEqual(st.gpsRxCount, 42)
        XCTAssertEqual(st.clkSyncCount, 3)

        let badProto = Data([0x02, 0x00, 0x00, 0xFF, 0x00, 0x00, 0x00, 0x00])
        XCTAssertNil(GeotagProtocol.decodeCameraStatus(badProto))
    }

    func testCameraAuthNormalizeAndCrossCheckVectors() throws {
        XCTAssertEqual(CameraAuthStore.normalizeKey("7k9p-2m"), "7K9P2M")
        XCTAssertEqual(CameraAuthStore.normalizeKey("o i l 2 3 4"), "011234")
        XCTAssertNil(CameraAuthStore.normalizeKey("7K9P2"))
        XCTAssertNil(CameraAuthStore.normalizeKey("7K9P2U"))

        let kAuth = try XCTUnwrap(CameraAuthStore.deriveKAuth(key: "7K9P2M"))
        XCTAssertEqual(
            kAuth.map { String(format: "%02x", $0) }.joined(),
            "d654cac49b2e80024ac35c2319fb645e657ba3fba46ba59309c415f05f3b0343"
        )
        let sn = Data(0x10..<0x20)
        let cn = Data(0x20..<0x30)
        let proof = CameraAuthStore.computeProof(kAuth: kAuth, xportID: CameraAuthStore.xportTCP, serverNonce: sn, clientNonce: cn)
        XCTAssertEqual(
            proof.map { String(format: "%02x", $0) }.joined(),
            "cc12ec3fd352ed1236bc12f730006946f13bf12e8effa006670226a899581e09"
        )

        let blePkt = try XCTUnwrap(GeotagProtocol.encodeBLEAuthProof(clientNonce: cn, proof: proof))
        XCTAssertEqual(blePkt.count, 50)
        XCTAssertEqual(blePkt[0], 1)
        XCTAssertEqual(blePkt[1], 1)
        XCTAssertEqual(Data(blePkt[2..<18]), cn)
        XCTAssertEqual(Data(blePkt[18..<50]), proof)

        var chal = Data([0x01, 0x00, 0x0F, 0x00])
        chal.append(sn)
        let decoded = try XCTUnwrap(GeotagProtocol.decodeAuthStatus(chal))
        XCTAssertEqual(decoded.status, .challenge)
        XCTAssertEqual(decoded.retrySeconds, 15)
        XCTAssertEqual(decoded.serverNonce, sn)
    }

    func testCameraAuthAsyncKDFMatchesSync() async throws {
        let syncK = try XCTUnwrap(CameraAuthStore.deriveKAuth(key: "7K9P2M"))
        let asyncK = await CameraAuthStore.deriveKAuthAsync(key: "7K9P2M")
        XCTAssertEqual(asyncK, syncK)
    }

    private func readU16LE(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readU32LE(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
