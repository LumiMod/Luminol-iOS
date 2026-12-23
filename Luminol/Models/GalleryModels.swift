import Foundation
import CoreLocation

enum CameraMediaType: UInt8, Codable, Hashable {
    case raw     = 1
    case jpeg    = 2
    case rawJpeg = 3
    case mp4     = 4
    case mov     = 5

    var isVideo: Bool { self == .mp4 || self == .mov }
    var hasRAW: Bool { self == .raw || self == .rawJpeg }
    var hasJPEG: Bool { self == .jpeg || self == .rawJpeg }

    var badgeText: String? {
        switch self {
        case .raw:     return "RAW"
        case .rawJpeg: return "R+J"
        case .mp4:     return "MP4"
        case .mov:     return "MOV"
        case .jpeg:    return nil
        }
    }
}

struct CameraPhotoItem: Identifiable, Hashable, Codable {
    let objID: UInt32
    let slotIndex: Int       // 0 = SD1, 1 = SD2
    let mediaType: CameraMediaType
    let stem: String         // e.g. "P1000001"
    let dirName: String      // e.g. "100_PANA"
    let jpgSize: UInt32
    let rawSize: UInt32
    let captureDate: Date
    let isHSP: Bool
    var knownHasGPS: Bool

    var id: UInt32 { objID }

    var primaryFileName: String {
        switch mediaType {
        case .mp4:     return "\(stem).MP4"
        case .mov:     return "\(stem).MOV"
        case .raw:     return "\(stem).RW2"
        case .jpeg, .rawJpeg:
            return isHSP ? "\(stem).HSP" : "\(stem).JPG"
        }
    }

    var rawFileName: String { "\(stem).RW2" }

    var slotLabel: String { slotIndex == 1 ? "SD2" : "SD1" }

    var primarySizeBytes: UInt32 {
        mediaType == .raw ? rawSize : jpgSize
    }

    /// Stable cache fingerprint across sessions (invalidates automatically if card/file changes).
    var cacheKey: String {
        let ts = Int64(captureDate.timeIntervalSince1970)
        return "s\(slotIndex)_\(dirName)_\(stem)_\(jpgSize)_\(rawSize)_\(ts)"
    }
}

enum GallerySlotFilter: Int, CaseIterable, Identifiable {
    case all = 2
    case sd1 = 0
    case sd2 = 1

    var id: Int { rawValue }

    func title(in lang: AppLanguage) -> String {
        switch self {
        case .all: return lang.t("All", "全部")
        case .sd1: return "SD1"
        case .sd2: return "SD2"
        }
    }
}

enum GalleryMediaFilter: String, CaseIterable, Identifiable {
    case all
    case photos
    case rawOnly
    case geotagged

    var id: String { rawValue }

    func title(in lang: AppLanguage) -> String {
        switch self {
        case .all:       return lang.t("All", "全部")
        case .photos:    return lang.t("Photos", "照片")
        case .rawOnly:   return "RAW"
        case .geotagged: return lang.t("GPS", "含定位")
        }
    }
}

struct PhotoExifMetadata: Codable, Equatable {
    let objID: UInt32
    var width: Int?
    var height: Int?
    var orientation: Int
    var exposureNum: UInt32?
    var exposureDen: UInt32?
    var fNumber: Double?
    var iso: Int?
    var focalLengthMM: Double?
    var focalLength35MM: Int?
    var evBias: Double?
    var meteringMode: Int?
    var whiteBalance: Int?
    var exposureProgram: Int?
    var flash: Int?
    var colorSpace: Int?
    var dateTaken: String?
    var offsetTime: String?
    var cameraModel: String?
    var lensModel: String?
    var latitude: Double?
    var longitude: Double?
    var altitudeMeters: Double?
    var hasEmbeddedPreview: Bool

    init(
        objID: UInt32,
        width: Int? = nil,
        height: Int? = nil,
        orientation: Int = 1,
        exposureNum: UInt32? = nil,
        exposureDen: UInt32? = nil,
        fNumber: Double? = nil,
        iso: Int? = nil,
        focalLengthMM: Double? = nil,
        focalLength35MM: Int? = nil,
        evBias: Double? = nil,
        meteringMode: Int? = nil,
        whiteBalance: Int? = nil,
        exposureProgram: Int? = nil,
        flash: Int? = nil,
        colorSpace: Int? = nil,
        dateTaken: String? = nil,
        offsetTime: String? = nil,
        cameraModel: String? = nil,
        lensModel: String? = nil,
        coordinate: CLLocationCoordinate2D? = nil,
        altitudeMeters: Double? = nil,
        hasEmbeddedPreview: Bool = false
    ) {
        self.objID = objID
        self.width = width
        self.height = height
        self.orientation = orientation
        self.exposureNum = exposureNum
        self.exposureDen = exposureDen
        self.fNumber = fNumber
        self.iso = iso
        self.focalLengthMM = focalLengthMM
        self.focalLength35MM = focalLength35MM
        self.evBias = evBias
        self.meteringMode = meteringMode
        self.whiteBalance = whiteBalance
        self.exposureProgram = exposureProgram
        self.flash = flash
        self.colorSpace = colorSpace
        self.dateTaken = dateTaken
        self.offsetTime = offsetTime
        self.cameraModel = cameraModel
        self.lensModel = lensModel
        self.latitude = coordinate?.latitude
        self.longitude = coordinate?.longitude
        self.altitudeMeters = altitudeMeters
        self.hasEmbeddedPreview = hasEmbeddedPreview
    }

    var coordinate: CLLocationCoordinate2D? {
        guard let lat = latitude, let lon = longitude else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    var hasGPS: Bool { coordinate != nil }

    var shutterText: String? {
        guard let n = exposureNum, let d = exposureDen, d > 0, n > 0 else { return nil }
        let sec = Double(n) / Double(d)
        if sec >= 0.5 {
            if abs(sec - sec.rounded()) < 0.05 {
                return "\(Int(sec.rounded()))s"
            }
            return String(format: "%.1fs", sec)
        }
        let inv = (Double(d) / Double(n)).rounded()
        return "1/\(Int(max(1, inv)))s"
    }

    var apertureText: String? {
        guard let f = fNumber, f > 0 else { return nil }
        return f >= 10 ? String(format: "f/%.0f", f) : String(format: "f/%.1f", f)
    }

    var focalText: String? {
        guard let fl = focalLengthMM, fl > 0 else { return nil }
        if abs(fl - fl.rounded()) < 0.05 {
            return "\(Int(fl.rounded()))mm"
        }
        return String(format: "%.1fmm", fl)
    }

    var isoText: String? {
        guard let iso, iso > 0 else { return nil }
        return "ISO \(iso)"
    }

    var evBiasText: String? {
        guard let ev = evBias else { return nil }
        if abs(ev) < 0.05 { return "0.0 EV" }
        return String(format: "%+.1f EV", ev)
    }

    var dimensionsText: String? {
        guard let w = width, let h = height, w > 0, h > 0 else { return nil }
        let mp = Double(w * h) / 1_000_000.0
        return String(format: "%d × %d (%.1f MP)", w, h, mp)
    }

    var compactSummary: String {
        [focalText, apertureText, shutterText, isoText]
            .compactMap { $0 }
            .joined(separator: "  ·  ")
    }

    func meteringLabel(in lang: AppLanguage) -> String? {
        switch meteringMode {
        case 1: return lang.t("Average", "平均测光")
        case 2: return lang.t("Center-Weighted", "中央重点")
        case 3: return lang.t("Spot", "点测光")
        case 5: return lang.t("Multi-Segment", "多点测光")
        case 6: return lang.t("Partial", "局部测光")
        default: return nil
        }
    }

    func programLabel(in lang: AppLanguage) -> String? {
        switch exposureProgram {
        case 1: return lang.t("Manual (M)", "手动 (M)")
        case 2: return lang.t("Program AE (P)", "程序自动 (P)")
        case 3: return lang.t("Aperture Priority (A)", "光圈优先 (A)")
        case 4: return lang.t("Shutter Priority (S)", "快门优先 (S)")
        default: return nil
        }
    }

    func whiteBalanceLabel(in lang: AppLanguage) -> String? {
        guard let wb = whiteBalance else { return nil }
        return wb == 0 ? lang.t("Auto", "自动") : lang.t("Manual", "手动")
    }

    func flashLabel(in lang: AppLanguage) -> String? {
        guard let fl = flash else { return nil }
        return (fl & 1) != 0 ? lang.t("Fired", "已闪光") : lang.t("Off", "未闪光")
    }

    var decimalCoordinatesText: String? {
        guard let c = coordinate else { return nil }
        let latH = c.latitude >= 0 ? "N" : "S"
        let lonH = c.longitude >= 0 ? "E" : "W"
        return String(format: "%.5f°%@  %.5f°%@", abs(c.latitude), latH, abs(c.longitude), lonH)
    }

    var dmsCoordinatesText: String? {
        guard let c = coordinate else { return nil }
        return "\(Self.formatDMS(c.latitude, pos: "N", neg: "S"))  \(Self.formatDMS(c.longitude, pos: "E", neg: "W"))"
    }

    private static func formatDMS(_ val: Double, pos: String, neg: String) -> String {
        let hemi = val >= 0 ? pos : neg
        let absVal = abs(val)
        let deg = Int(absVal)
        let minF = (absVal - Double(deg)) * 60.0
        let min = Int(minF)
        let sec = (minF - Double(min)) * 60.0
        return String(format: "%d°%02d'%04.1f\"%@", deg, min, sec, hemi)
    }

    /// Merge richer iOS ImageIO metadata into camera-parsed EXIF without losing existing fields.
    func merged(with other: PhotoExifMetadata) -> PhotoExifMetadata {
        var m = self
        if m.width == nil { m.width = other.width }
        if m.height == nil { m.height = other.height }
        if m.exposureNum == nil { m.exposureNum = other.exposureNum; m.exposureDen = other.exposureDen }
        if m.fNumber == nil { m.fNumber = other.fNumber }
        if m.iso == nil { m.iso = other.iso }
        if m.focalLengthMM == nil { m.focalLengthMM = other.focalLengthMM }
        if m.focalLength35MM == nil { m.focalLength35MM = other.focalLength35MM }
        if m.evBias == nil { m.evBias = other.evBias }
        if m.meteringMode == nil { m.meteringMode = other.meteringMode }
        if m.exposureProgram == nil { m.exposureProgram = other.exposureProgram }
        if m.dateTaken == nil { m.dateTaken = other.dateTaken }
        if m.offsetTime == nil { m.offsetTime = other.offsetTime }
        if m.cameraModel == nil { m.cameraModel = other.cameraModel }
        if m.lensModel == nil { m.lensModel = other.lensModel }
        if m.latitude == nil || m.longitude == nil {
            m.latitude = other.latitude
            m.longitude = other.longitude
        }
        if m.altitudeMeters == nil { m.altitudeMeters = other.altitudeMeters }
        return m
    }
}

struct DiscoveredGalleryCamera: Identifiable, Equatable {
    var id: String { "\(host):\(tcpPort)" }
    let host: String
    let tcpPort: UInt16
    let budpPort: UInt16
    let name: String
    let sd1Count: Int
    let sd2Count: Int
    let budpReady: Bool
    let highSpeed: Bool
}

enum GalleryConnectionState: Equatable {
    case disconnected
    case discovering
    case connecting(String)
    case connected(host: String, model: String, budp: Bool, highSpeed: Bool)
    case failed(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

struct GalleryDownloadTaskState: Equatable {
    let fileName: String
    let receivedBytes: Int
    let totalBytes: Int
    let speedMBps: Double
    let batchIndex: Int
    let batchTotal: Int

    var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, Double(receivedBytes) / Double(totalBytes))
    }
}

func formatByteCount(_ bytes: UInt32) -> String {
    let b = Double(bytes)
    if b >= 1_048_576 {
        return String(format: "%.1f MB", b / 1_048_576.0)
    } else if b >= 1024 {
        return String(format: "%.0f KB", b / 1024.0)
    }
    return "\(bytes) B"
}
