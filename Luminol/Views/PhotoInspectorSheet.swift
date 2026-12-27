import SwiftUI
import MapKit
import CoreLocation
import UIKit

/// Detailed photo EXIF parameters + interactive Apple Maps GPS location inspector.
struct PhotoInspectorSheet: View {
    let item: CameraPhotoItem
    let asset: LibraryAsset?
    let metadata: PhotoExifMetadata?
    let lang: AppLanguage

    @Environment(\.dismiss) private var dismiss
    @State private var placeName: String? = nil
    @State private var copiedCoords = false
    @State private var satelliteMap = false
    @State private var useChinaGCJ02: Bool
    @State private var userOverrodeDatum = false
    @State private var isMainlandChinaLocation: Bool
    @State private var initializedFromCoord: Bool
    @State private var didRefineGeocode = false
    @State private var geocoder = CLGeocoder()

    init(item: CameraPhotoItem, asset: LibraryAsset? = nil, metadata: PhotoExifMetadata?, lang: AppLanguage) {
        self.item = item
        self.asset = asset
        self.metadata = metadata
        self.lang = lang
        let hasCoord = metadata?.coordinate != nil
        let inCN = metadata?.coordinate.map { GeoCoordinateTransform.isInMainlandChina($0) } ?? false
        _isMainlandChinaLocation = State(initialValue: inCN)
        _useChinaGCJ02 = State(initialValue: inCN)
        _initializedFromCoord = State(initialValue: hasCoord)
    }

    private func mapDisplayCoordinate(for rawWGS84: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        useChinaGCJ02 ? GeoCoordinateTransform.wgs84ToGCJ02(rawWGS84, force: true) : rawWGS84
    }

    private var geocodeTaskID: String {
        guard let c = metadata?.coordinate else { return "none" }
        return String(format: "%.6f,%.6f,%d", c.latitude, c.longitude, useChinaGCJ02 ? 1 : 0)
    }

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    var body: some View {
        NavigationStack {
            List {
                exposureStripSection
                locationMapSection
                cameraAndLensSection
                shootingDetailsSection
                fileDetailsSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle(item.primaryFileName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(lang.t("Done", "完成")) { dismiss() }
                }
            }
            .task(id: geocodeTaskID) {
                guard let c = metadata?.coordinate else { return }
                if !initializedFromCoord {
                    let inCN = GeoCoordinateTransform.isInMainlandChina(c)
                    isMainlandChinaLocation = inCN
                    if !userOverrodeDatum { useChinaGCJ02 = inCN }
                    initializedFromCoord = true
                }
                let display = mapDisplayCoordinate(for: c)
                // Apple CLGeocoder on iOS in Mainland China queries AutoNavi (GCJ-02),
                // whereas overseas queries use WGS-84.
                reverseGeocode(display, rawWGS84: c, allowBoundaryRetry: !userOverrodeDatum)
            }
            .onDisappear {
                geocoder.cancelGeocode()
            }
        }
    }

    // MARK: - Exposure Triangle Strip

    private var exposureStripSection: some View {
        Section(lang.t("Exposure", "曝光参数")) {
            HStack(spacing: 8) {
                metricTile(
                    title: lang.t("Focal", "焦距"),
                    value: metadata?.focalText ?? "--",
                    sub: metadata?.focalLength35MM.map { "\($0)mm eq" }
                )
                metricTile(
                    title: lang.t("Aperture", "光圈"),
                    value: metadata?.apertureText ?? "--",
                    sub: nil
                )
                metricTile(
                    title: lang.t("Shutter", "快门"),
                    value: metadata?.shutterText ?? "--",
                    sub: nil
                )
                metricTile(
                    title: "ISO",
                    value: metadata?.iso.map { "\($0)" } ?? "--",
                    sub: metadata?.evBiasText
                )
            }
            .listRowInsets(EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10))
        }
    }

    private func metricTile(title: String, value: String, sub: String?) -> some View {
        VStack(spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(sub ?? " ")
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .opacity(sub == nil ? 0 : 1)
        }
        .frame(maxWidth: .infinity, minHeight: 64)
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .background(Color(UIColor.tertiarySystemFill))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - GPS Location & Apple Map

    private var locationMapSection: some View {
        Section(lang.t("Location", "拍摄位置")) {
            if let coord = metadata?.coordinate {
                let displayCoord = mapDisplayCoordinate(for: coord)
                let inChina = isMainlandChinaLocation
                VStack(alignment: .leading, spacing: 10) {
                    ZStack(alignment: .topTrailing) {
                        InspectorMapView(
                            coordinate: displayCoord,
                            title: item.primaryFileName,
                            isSatellite: satelliteMap
                        )
                        .frame(height: 210)
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                        HStack(spacing: 6) {
                            if inChina || userOverrodeDatum {
                                Button {
                                    userOverrodeDatum = true
                                    useChinaGCJ02.toggle()
                                } label: {
                                    Text(useChinaGCJ02
                                         ? lang.t("Map Calibrated", "地图已校准")
                                         : lang.t("Raw Position", "原始位置"))
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 10)
                                        .frame(height: 32)
                                        .background(.ultraThinMaterial)
                                        .clipShape(Capsule())
                                }
                            }
                            Button {
                                satelliteMap.toggle()
                            } label: {
                                Image(systemName: satelliteMap ? "map" : "globe.asia.australia.fill")
                                    .font(.caption.weight(.semibold))
                                    .frame(width: 32, height: 32)
                                    .background(.ultraThinMaterial)
                                    .clipShape(Circle())
                            }
                        }
                        .padding(10)
                    }

                    if let placeName {
                        Label(placeName, systemImage: "mappin.and.ellipse")
                            .font(.subheadline.weight(.medium))
                    }

                    if let dec = metadata?.decimalCoordinatesText {
                        LabeledContent(lang.t("Coordinates", "经纬度")) {
                            Text(dec)
                                .font(.system(.subheadline, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                    }

                    if let dms = metadata?.dmsCoordinatesText {
                        LabeledContent(lang.t("Deg / Min / Sec", "度分秒")) {
                            Text(dms)
                                .font(.system(.subheadline, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                    }

                    if let alt = metadata?.altitudeMeters {
                        LabeledContent(lang.t("Altitude", "海拔")) {
                            Text(String(format: "%.1f m", alt))
                                .font(.system(.subheadline, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            UIPasteboard.general.string = String(format: "%.6f, %.6f", coord.latitude, coord.longitude)
                            copiedCoords = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedCoords = false }
                        } label: {
                            HStack(spacing: 5) {
                                Spacer(minLength: 0)
                                Image(systemName: copiedCoords ? "checkmark" : "doc.on.doc")
                                Text(copiedCoords ? lang.t("Copied", "已复制") : lang.t("Copy Coords", "复制坐标"))
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .frame(maxWidth: .infinity)

                        Button {
                            openInAppleMaps(coord: displayCoord, name: placeName ?? item.primaryFileName)
                        } label: {
                            HStack(spacing: 5) {
                                Spacer(minLength: 0)
                                Image(systemName: "arrow.up.right.square")
                                Text(lang.t("Apple Maps", "在地图中打开"))
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                        .frame(maxWidth: .infinity)
                    }
                    .padding(.top, 4)
                }
                .padding(.vertical, 4)
            } else {
                HStack(spacing: 12) {
                    Image(systemName: "location.slash")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(lang.t("No GPS Coordinates", "无位置信息"))
                            .font(.subheadline.weight(.medium))
                        Text(lang.t(
                            "Turn on Location Sync in the Sync tab while shooting to automatically record photo locations.",
                            "拍摄时在「同步」页开启位置同步，即可自动记录照片的拍摄地点。"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - Camera & Lens

    private var cameraAndLensSection: some View {
        Section(lang.t("Camera & Lens", "机身与镜头")) {
            LabeledContent(lang.t("Camera", "机身")) {
                Text(metadata?.cameraModel ?? "LUMIX DC-S5")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let lens = metadata?.lensModel {
                LabeledContent(lang.t("Lens", "镜头")) {
                    Text(lens)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }
            if let dims = metadata?.dimensionsText {
                LabeledContent(lang.t("Resolution", "分辨率")) {
                    Text(dims)
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            LabeledContent(lang.t("Captured", "拍摄时间")) {
                let dt = metadata?.dateTaken ?? Self.dateFmt.string(from: item.captureDate)
                let tz = metadata?.offsetTime.map { " \($0)" } ?? ""
                Text(dt + tz)
                    .font(.system(.subheadline, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
    }

    // MARK: - Shooting Details

    private var shootingDetailsSection: some View {
        Section(lang.t("Shooting Parameters", "拍摄设置")) {
            if let prog = metadata?.programLabel(in: lang) {
                LabeledContent(lang.t("Exposure Mode", "曝光模式")) {
                    Text(prog)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            if let ev = metadata?.evBiasText {
                LabeledContent(lang.t("Exposure Bias", "曝光补偿")) {
                    Text(ev)
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            if let met = metadata?.meteringLabel(in: lang) {
                LabeledContent(lang.t("Metering", "测光模式")) {
                    Text(met)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            if let wb = metadata?.whiteBalanceLabel(in: lang) {
                LabeledContent(lang.t("White Balance", "白平衡")) {
                    Text(wb)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            if let fl = metadata?.flashLabel(in: lang) {
                LabeledContent(lang.t("Flash", "闪光灯")) {
                    Text(fl)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            if let cs = metadata?.colorSpace {
                LabeledContent(lang.t("Color Space", "色彩空间")) {
                    Text(cs == 1 ? "sRGB" : lang.t("Adobe RGB", "Adobe RGB / 未校准"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - File Details

    private var fileDetailsSection: some View {
        Section(lang.t("File Info", "文件信息")) {
            LabeledContent(lang.t("Card Slot", "存储卡槽")) {
                Text("\(item.slotLabel) · \(item.dirName)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if item.jpgSize > 0 {
                LabeledContent(item.mediaType.isVideo ? lang.t("Video", "视频") : "JPEG") {
                    Text("\(item.primaryFileName) (\(formatByteCount(item.jpgSize)))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            if item.rawSize > 0 {
                LabeledContent("RAW") {
                    Text("\(item.rawFileName) (\(formatByteCount(item.rawSize)))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            if let asset {
                if asset.downloadedToPhotos {
                    LabeledContent(lang.t("Apple Photos", "系统相册")) {
                        Label(lang.t("Saved", "已保存"), systemImage: "checkmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.green)
                    }
                }
                if asset.vaultCopyState == .ready {
                    LabeledContent(lang.t("In-App Copy", "App 本地副本")) {
                        Label(lang.t("Available Offline", "离线可用"), systemImage: "arrow.down.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.cyan)
                    }
                } else if asset.vaultCopyState == .queued {
                    LabeledContent(lang.t("In-App Copy", "App 本地副本")) {
                        Text(lang.t("Queued for Camera", "待连接相机拷贝"))
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                    }
                }
                if asset.cameraStatus == .deletedOnCamera {
                    LabeledContent(lang.t("Camera Status", "相机状态")) {
                        Text(lang.t("Deleted on Camera", "相机内已删除"))
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                    }
                } else if asset.isProtected {
                    LabeledContent(lang.t("Camera Status", "相机状态")) {
                        Label(lang.t("Protected", "已加锁保护"), systemImage: "lock.fill")
                            .font(.subheadline)
                            .foregroundStyle(.yellow)
                    }
                }
            }
        }
    }

    // MARK: - Geocoding & Apple Maps

    private func reverseGeocode(
        _ queryCoord: CLLocationCoordinate2D,
        rawWGS84: CLLocationCoordinate2D,
        allowBoundaryRetry: Bool
    ) {
        geocoder.cancelGeocode()
        let loc = CLLocation(latitude: queryCoord.latitude, longitude: queryCoord.longitude)
        geocoder.reverseGeocodeLocation(loc) { placemarks, _ in
            guard let pm = placemarks?.first else { return }
            let parts = [pm.locality, pm.subLocality, pm.name].compactMap { $0 }
            var unique: [String] = []
            for p in parts where !unique.contains(p) { unique.append(p) }
            let isoCN = (pm.isoCountryCode?.uppercased() == "CN")
            DispatchQueue.main.async {
                if !unique.isEmpty {
                    self.placeName = unique.joined(separator: " · ")
                }
                // Refine China/overseas boundary using Apple's authoritative CLPlacemark country code
                if pm.isoCountryCode != nil && !self.userOverrodeDatum {
                    self.isMainlandChinaLocation = isoCN
                    if self.useChinaGCJ02 != isoCN {
                        self.useChinaGCJ02 = isoCN
                        if allowBoundaryRetry && !self.didRefineGeocode {
                            self.didRefineGeocode = true
                            // Changing `useChinaGCJ02` automatically re-runs `.task(id: geocodeTaskID)`!
                        }
                    }
                }
            }
        }
    }

    private func openInAppleMaps(coord: CLLocationCoordinate2D, name: String) {
        let placemark = MKPlacemark(coordinate: coord)
        let mapItem = MKMapItem(placemark: placemark)
        mapItem.name = name
        mapItem.openInMaps(launchOptions: [
            MKLaunchOptionsMapCenterKey: NSValue(mkCoordinate: coord),
            MKLaunchOptionsMapSpanKey: NSValue(mkCoordinateSpan: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01))
        ])
    }
}

/// UIKit `MKMapView` wrapper compatible with iOS 16.0+ supporting satellite toggle & pin annotation.
private struct InspectorMapView: UIViewRepresentable {
    let coordinate: CLLocationCoordinate2D
    let title: String
    let isSatellite: Bool

    func makeUIView(context: Context) -> MKMapView {
        let mv = MKMapView()
        mv.isRotateEnabled = false
        mv.showsCompass = true
        mv.showsScale = true
        let region = MKCoordinateRegion(
            center: coordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.008, longitudeDelta: 0.008)
        )
        mv.setRegion(region, animated: false)
        let ann = MKPointAnnotation()
        ann.coordinate = coordinate
        ann.title = title
        mv.addAnnotation(ann)
        return mv
    }

    func updateUIView(_ mv: MKMapView, context: Context) {
        mv.mapType = isSatellite ? .hybrid : .standard
        if let ann = mv.annotations.first as? MKPointAnnotation {
            let dLat = abs(ann.coordinate.latitude - coordinate.latitude)
            let dLon = abs(ann.coordinate.longitude - coordinate.longitude)
            if dLat > 1e-6 || dLon > 1e-6 {
                ann.coordinate = coordinate
                mv.setCenter(coordinate, animated: true)
            }
        }
    }
}
