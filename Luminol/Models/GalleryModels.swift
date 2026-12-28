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
    let captureWallClock: String // Timezone-independent "YYYYMMDD_HHMMSS"
    let isHSP: Bool
    var knownHasGPS: Bool
    let isProtected: Bool

    init(
        objID: UInt32,
        slotIndex: Int,
        mediaType: CameraMediaType,
        stem: String,
        dirName: String,
        jpgSize: UInt32,
        rawSize: UInt32,
        captureDate: Date,
        captureWallClock: String? = nil,
        isHSP: Bool,
        knownHasGPS: Bool,
        isProtected: Bool = false
    ) {
        self.objID = objID
        self.slotIndex = slotIndex
        self.mediaType = mediaType
        self.stem = stem
        self.dirName = dirName
        self.jpgSize = jpgSize
        self.rawSize = rawSize
        self.captureDate = captureDate
        self.captureWallClock = captureWallClock ?? PhotoAssetHash.wallClock(from: captureDate)
        self.isHSP = isHSP
        self.knownHasGPS = knownHasGPS
        self.isProtected = isProtected
    }

    var assetHash: String {
        PhotoAssetHash.compute(
            dirName: dirName,
            stem: stem,
            mediaType: mediaType,
            jpgSize: UInt64(jpgSize),
            rawSize: UInt64(rawSize),
            captureWallClock: captureWallClock
        )
    }

    /// Unique identity inside raw camera list (handles dual-slot identical backup files cleanly).
    var id: String { "s\(slotIndex)_\(assetHash)" }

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
}

enum DownloadFormatOption: String, CaseIterable, Identifiable {
    case jpg
    case jpgAndRaw
    case rawOnly

    var id: String { rawValue }
}

enum GalleryViewMode: Int, CaseIterable, Identifiable {
    case allPhotos = 0
    case downloaded = 1
    case collections = 2

    var id: Int { rawValue }

    func title(in lang: AppLanguage) -> String {
        switch self {
        case .allPhotos:   return lang.t("All", "全部")
        case .downloaded:  return lang.t("Downloaded", "已下载")
        case .collections: return lang.t("Collections", "收藏集")
        }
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
        case .sd1: return lang.t("Card 1", "卡槽 1")
        case .sd2: return lang.t("Card 2", "卡槽 2")
        }
    }
}

struct LuminolPhotoStyle: Equatable {
    struct FilmSimulation: Equatable {
        let recipe: String?
        let film: String
        let printPaper: String?
        let details: String?

        init(recipe: String?, film: String, printPaper: String? = nil, details: String? = nil) {
            self.recipe = recipe
            self.film = film
            self.printPaper = printPaper
            self.details = details
        }
    }

    struct LUTEffect: Equatable {
        let name: String
        let strengthPercent: Int?
    }

    let filmSimulation: FilmSimulation?
    let lut: LUTEffect?
    let hdrGainMap: String?
    let hasTimeStamp: Bool

    /// Parses Luminol Core `s5_photo.c` EXIF Software (0x0131) and `spktr.c` ImageDescription (0x010E):
    ///   - 0x0131: "Ver.2.9 | SPK:[Recipe] Film / LUT Name (50%) | TimeStamp / HDR-GM +3.0EV"
    ///   - 0x010E: "SpektraFilm | [Recipe] Film -> PrintPaper | CS:V-Log | ..."
    /// Returns `nil` for stock firmware ("Ver.2.9") or non-Luminol editors (e.g. Adobe Lightroom).
    static func parse(software: String?, imageDescription: String? = nil) -> LuminolPhotoStyle? {
        var filmSim: FilmSimulation? = nil
        var lutEffect: LUTEffect? = nil
        var hdrGM: String? = nil
        var hasStamp = false

        if let raw = software?.trimmingCharacters(in: .whitespacesAndNewlines),
           raw.hasPrefix("Ver."),
           let pipeIdx = raw.firstIndex(of: "|") {
            let afterPipe = raw[raw.index(after: pipeIdx)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !afterPipe.isEmpty {
                let tokens = afterPipe
                    .components(separatedBy: " / ")
                    .flatMap { $0.components(separatedBy: " | ") }
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }

                for token in tokens {
                    if token.hasPrefix("SPK:") {
                        let rest = String(token.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
                        let (recipe, film) = splitRecipeAndName(rest)
                        if !film.isEmpty || recipe != nil {
                            filmSim = FilmSimulation(recipe: recipe, film: film)
                        }
                    } else if token.hasPrefix("HDR-GM") {
                        let rest = String(token.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
                        hdrGM = rest.isEmpty ? "HDR-GM" : rest
                    } else if token.caseInsensitiveCompare("TimeStamp") == .orderedSame {
                        hasStamp = true
                    } else if lutEffect == nil {
                        var lutName = token
                        var strength: Int? = nil
                        if token.hasSuffix("%)"), let openRange = token.range(of: " (", options: .backwards) {
                            let numStart = openRange.upperBound
                            let numEnd = token.index(token.endIndex, offsetBy: -2)
                            if numStart < numEnd {
                                let digits = String(token[numStart..<numEnd])
                                if !digits.isEmpty && digits.allSatisfy({ $0.isNumber }),
                                   let pct = Int(digits), (1...100).contains(pct) {
                                    let prefix = String(token[..<openRange.lowerBound])
                                        .trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !prefix.isEmpty {
                                        lutName = prefix
                                        strength = pct
                                    }
                                }
                            }
                        }
                        lutEffect = LUTEffect(name: lutName, strengthPercent: strength)
                    }
                }
            }
        }

        if let desc = imageDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
           desc.hasPrefix("SpektraFilm | ") {
            let body = String(desc.dropFirst("SpektraFilm | ".count))
            let parts = body
                .components(separatedBy: " | ")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if let head = parts.first {
                let (descRecipe, filmAndPrint) = splitRecipeAndName(head)
                let descFilm: String
                let descPrint: String?
                if let arrowRange = filmAndPrint.range(of: " -> ") {
                    descFilm = String(filmAndPrint[..<arrowRange.lowerBound])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let paper = String(filmAndPrint[arrowRange.upperBound...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    descPrint = paper.isEmpty ? nil : paper
                } else if filmAndPrint.hasSuffix(" (Scan)") {
                    descFilm = String(filmAndPrint.dropLast(" (Scan)".count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    descPrint = "Scan"
                } else {
                    descFilm = filmAndPrint
                    descPrint = nil
                }
                let detailsText = parts.dropFirst().joined(separator: " · ")
                let details = detailsText.isEmpty ? nil : detailsText
                let mergedRecipe = descRecipe ?? filmSim?.recipe
                let mergedFilm = !descFilm.isEmpty ? descFilm : (filmSim?.film ?? "")
                if !mergedFilm.isEmpty || mergedRecipe != nil || descPrint != nil || details != nil {
                    filmSim = FilmSimulation(
                        recipe: mergedRecipe,
                        film: mergedFilm,
                        printPaper: descPrint,
                        details: details
                    )
                }
            }
        }

        guard filmSim != nil || lutEffect != nil || hdrGM != nil || hasStamp else {
            return nil
        }
        return LuminolPhotoStyle(
            filmSimulation: filmSim,
            lut: lutEffect,
            hdrGainMap: hdrGM,
            hasTimeStamp: hasStamp
        )
    }

    private static func splitRecipeAndName(_ raw: String) -> (recipe: String?, name: String) {
        if raw.hasPrefix("["), let closeIdx = raw.firstIndex(of: "]") {
            let r = raw[raw.index(after: raw.startIndex)..<closeIdx]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let name = raw[raw.index(after: closeIdx)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (r.isEmpty ? nil : r, name)
        }
        return (nil, raw)
    }
}

struct PhotoExifMetadata: Codable, Equatable {
    /// Bump in lockstep with camera `GAL_EXIF_SCHEMA_VER` whenever EXIF parsing/fields change.
    static let currentSchemaVersion: Int = 2

    let objID: UInt32
    var schemaVersion: Int?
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
    var software: String?
    var imageDescription: String?
    var latitude: Double?
    var longitude: Double?
    var altitudeMeters: Double?
    var hasEmbeddedPreview: Bool

    init(
        objID: UInt32,
        schemaVersion: Int? = nil,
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
        software: String? = nil,
        imageDescription: String? = nil,
        coordinate: CLLocationCoordinate2D? = nil,
        altitudeMeters: Double? = nil,
        hasEmbeddedPreview: Bool = false
    ) {
        self.objID = objID
        self.schemaVersion = schemaVersion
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
        self.software = software
        self.imageDescription = imageDescription
        self.latitude = coordinate?.latitude
        self.longitude = coordinate?.longitude
        self.altitudeMeters = altitudeMeters
        self.hasEmbeddedPreview = hasEmbeddedPreview
    }

    var coordinate: CLLocationCoordinate2D? {
        guard let lat = latitude, let lon = longitude else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    var effectiveSchemaVersion: Int { schemaVersion ?? 0 }

    var hasGPS: Bool { coordinate != nil }

    var luminolStyle: LuminolPhotoStyle? {
        LuminolPhotoStyle.parse(software: software, imageDescription: imageDescription)
    }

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
        let mp = (Double(w) * Double(h)) / 1_000_000.0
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
        let otherIsNewer = other.effectiveSchemaVersion > m.effectiveSchemaVersion
        let mergedVer = max(m.effectiveSchemaVersion, other.effectiveSchemaVersion)
        m.schemaVersion = mergedVer > 0 ? mergedVer : nil
        if m.width == nil { m.width = other.width }
        if m.height == nil { m.height = other.height }
        if m.exposureNum == nil { m.exposureNum = other.exposureNum; m.exposureDen = other.exposureDen }
        if m.fNumber == nil { m.fNumber = other.fNumber }
        if m.iso == nil { m.iso = other.iso }
        if m.focalLengthMM == nil { m.focalLengthMM = other.focalLengthMM }
        if m.focalLength35MM == nil { m.focalLength35MM = other.focalLength35MM }
        if m.evBias == nil { m.evBias = other.evBias }
        if m.meteringMode == nil { m.meteringMode = other.meteringMode }
        if m.whiteBalance == nil { m.whiteBalance = other.whiteBalance }
        if m.exposureProgram == nil { m.exposureProgram = other.exposureProgram }
        if m.flash == nil { m.flash = other.flash }
        if m.colorSpace == nil { m.colorSpace = other.colorSpace }
        if m.orientation <= 1 && other.orientation > 1 { m.orientation = other.orientation }
        if m.dateTaken == nil { m.dateTaken = other.dateTaken }
        if m.offsetTime == nil { m.offsetTime = other.offsetTime }
        if m.cameraModel == nil { m.cameraModel = other.cameraModel }
        if m.lensModel == nil { m.lensModel = other.lensModel }
        if m.software == nil || (otherIsNewer && other.software != nil) {
            m.software = other.software
        }
        if m.imageDescription == nil || (otherIsNewer && other.imageDescription != nil) {
            m.imageDescription = other.imageDescription
        }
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
    let name: String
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
    formatByteCount64(Int64(bytes))
}

func formatByteCount64(_ bytes: Int64) -> String {
    let b = Double(max(0, bytes))
    if b >= 1_073_741_824 {
        return String(format: "%.2f GB", b / 1_073_741_824.0)
    } else if b >= 1_048_576 {
        return String(format: "%.1f MB", b / 1_048_576.0)
    } else if b >= 1024 {
        return String(format: "%.0f KB", b / 1024.0)
    }
    return "\(max(0, bytes)) B"
}

/// WGS-84 <-> GCJ-02 coordinate helper for Apple Maps (`MKMapView`) in Mainland China.
/// Camera EXIF GPS and `CLLocationManager` are strictly WGS-84, whereas Apple Maps tiles
/// served by AutoNavi inside Mainland China use GCJ-02 (~300-600 m offset if unshifted).
enum GeoCoordinateTransform {
    private static let a: Double = 6378245.0
    private static let ee: Double = 0.00669342162296594323

    /// Accurate Mainland China border polygon (lon, lat) excluding Korea, Japan/Okinawa/Kyushu,
    /// Taiwan, Hong Kong, Macau, Vietnam, Laos, Myanmar, Thailand, India, Nepal, Mongolia & Russia.
    private static let chinaMainlandPolygon: [(lon: Double, lat: Double)] = [
        (73.6, 39.5), (75.0, 37.0), (78.5, 35.5), (79.0, 32.5), (81.5, 30.2),
        (85.0, 28.2), (88.9, 27.3), (91.8, 27.7), (97.3, 28.2), (98.7, 25.0),
        (97.8, 23.9), (99.5, 21.5), (101.8, 21.2), (104.0, 22.7), (106.7, 22.8),
        (108.0, 21.5), (109.2, 21.4), (109.7, 20.1), (108.6, 19.3), (109.5, 18.1),
        (111.1, 19.6), (110.5, 20.3), (112.0, 21.5), (113.5, 22.1), (114.5, 22.5),
        (116.8, 23.3), (118.2, 24.4), (119.7, 25.4), (120.7, 27.1), (122.2, 30.8),
        (121.9, 31.8), (120.5, 34.4), (119.3, 35.1), (122.7, 36.9), (122.1, 37.6),
        (119.0, 37.5), (117.8, 39.1), (121.1, 38.7), (122.4, 39.2), (124.2, 39.8), (124.4, 40.1),
        (126.9, 41.8), (128.1, 42.0), (130.6, 42.4), (131.3, 44.9), (133.2, 45.2),
        (134.8, 48.4), (130.5, 48.0), (127.5, 50.2), (124.0, 53.3), (121.5, 53.5),
        (119.9, 50.1), (117.5, 49.5), (115.5, 47.8), (119.5, 46.7), (115.0, 44.8),
        (111.8, 43.7), (105.0, 42.0), (96.0, 42.7), (91.0, 45.0), (87.8, 49.1),
        (85.5, 47.0), (82.0, 45.2), (80.0, 42.2), (76.0, 40.5)
    ]

    /// Returns true if the coordinate falls inside Mainland China (excluding HK, Macau, Taiwan,
    /// Korea, Japan/Okinawa/Kyushu, Southeast Asia, Mongolia, etc.).
    static func isInMainlandChina(_ c: CLLocationCoordinate2D) -> Bool {
        let lat = c.latitude, lon = c.longitude
        guard lat >= 18.0 && lat <= 53.6 && lon >= 73.5 && lon <= 135.1 else { return false }
        // Exclude Hong Kong (south of Shenzhen River) & Macau enclaves without clipping Shenzhen / Zhuhai
        if lat >= 22.15 && lat <= 22.50 && lon >= 113.83 && lon <= 114.45 { return false }
        if lat >= 22.11 && lat <= 22.215 && lon >= 113.52 && lon <= 113.60 { return false }
        // Ray-casting point-in-polygon test against Mainland China border
        var inside = false
        let poly = chinaMainlandPolygon
        var j = poly.count - 1
        for i in 0..<poly.count {
            let xi = poly[i].lon, yi = poly[i].lat
            let xj = poly[j].lon, yj = poly[j].lat
            let intersects = ((yi > lat) != (yj > lat))
                && (lon < (xj - xi) * (lat - yi) / (yj - yi) + xi)
            if intersects { inside.toggle() }
            j = i
        }
        return inside
    }

    /// Convert raw EXIF WGS-84 coordinate to GCJ-02 for Apple Maps display in Mainland China.
    /// Pass `force: true` when caller already verified Mainland China via `CLPlacemark.isoCountryCode == "CN"`
    /// or explicit user toggle so border cities are never silently skipped.
    static func wgs84ToGCJ02(_ wgs: CLLocationCoordinate2D, force: Bool = false) -> CLLocationCoordinate2D {
        guard force || isInMainlandChina(wgs) else { return wgs }
        var dLat = transformLat(wgs.longitude - 105.0, wgs.latitude - 35.0)
        var dLon = transformLon(wgs.longitude - 105.0, wgs.latitude - 35.0)
        let radLat = wgs.latitude / 180.0 * .pi
        var magic = sin(radLat)
        magic = 1.0 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        dLat = (dLat * 180.0) / ((a * (1.0 - ee)) / (magic * sqrtMagic) * .pi)
        dLon = (dLon * 180.0) / (a / sqrtMagic * cos(radLat) * .pi)
        return CLLocationCoordinate2D(latitude: wgs.latitude + dLat, longitude: wgs.longitude + dLon)
    }

    private static func transformLat(_ x: Double, _ y: Double) -> Double {
        var ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(y * .pi) + 40.0 * sin(y / 3.0 * .pi)) * 2.0 / 3.0
        ret += (160.0 * sin(y / 12.0 * .pi) + 320.0 * sin(y * .pi / 30.0)) * 2.0 / 3.0
        return ret
    }

    private static func transformLon(_ x: Double, _ y: Double) -> Double {
        var ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(x * .pi) + 40.0 * sin(x / 3.0 * .pi)) * 2.0 / 3.0
        ret += (150.0 * sin(x / 12.0 * .pi) + 300.0 * sin(x / 30.0 * .pi)) * 2.0 / 3.0
        return ret
    }
}
