import SwiftUI
import MapKit
import CoreLocation
import UIKit

/// Detailed photo EXIF parameters + interactive Apple Maps GPS location inspector (iOS 18+).
struct PhotoInspectorSheet: View {
    let item: CameraPhotoItem
    let asset: LibraryAsset?
    let metadata: PhotoExifMetadata?
    let lang: AppLanguage

    @Environment(\.dismiss) private var dismiss
    @State private var placeName: String? = nil
    @State private var copiedCoords = false
    @State private var satelliteMap = false
    @State private var geocoder = CLGeocoder()

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    private var geocodeTaskID: String {
        guard let c = metadata?.coordinate else { return "none" }
        return String(format: "%.6f,%.6f", c.latitude, c.longitude)
    }

    var body: some View {
        NavigationStack {
            List {
                exposureStripSection
                if let style = metadata?.luminolStyle {
                    luminolStyleSection(style)
                }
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
                reverseGeocode(GeoCoordinateTransform.wgs84ToGCJ02(c))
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
                    value: metadata?.focalText ?? "--"
                )
                metricTile(
                    title: lang.t("Aperture", "光圈"),
                    value: metadata?.apertureText ?? "--"
                )
                metricTile(
                    title: lang.t("Shutter", "快门"),
                    value: metadata?.shutterText ?? "--"
                )
                metricTile(
                    title: "ISO",
                    value: metadata?.iso.map { "\($0)" } ?? "--"
                )
            }
            .listRowInsets(EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10))
        }
    }

    private func metricTile(title: String, value: String) -> some View {
        VStack(spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, minHeight: 54)
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .background(Color(UIColor.tertiarySystemFill))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Luminol Color & Style (from EXIF Software 0x0131)

    private func luminolStyleSection(_ style: LuminolPhotoStyle) -> some View {
        Section(lang.t("Luminol Color & Style", "Luminol 色彩风格")) {
            if let film = style.filmSimulation {
                if !film.film.isEmpty {
                    LabeledContent(lang.t("Film Simulation", "胶片模拟")) {
                        Text(film.film)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
                if let recipe = film.recipe, !recipe.isEmpty {
                    LabeledContent(lang.t("Film Recipe", "胶片配方")) {
                        Text(recipe)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
                if let printPaper = film.printPaper, !printPaper.isEmpty {
                    LabeledContent(lang.t("Print / Scan", "相纸 / 扫描")) {
                        Text(printPaper == "Scan" ? lang.t("Direct Film Scan", "底片直扫") : printPaper)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
                if let details = film.details, !details.isEmpty {
                    LabeledContent(lang.t("Parameters", "胶片参数")) {
                        Text(details)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }
            if let lut = style.lut {
                LabeledContent(lang.t("Real-Time LUT", "实时 LUT")) {
                    Text(lut.strengthPercent.map { "\(lut.name) (\($0)%)" } ?? lut.name)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }
            if let hdr = style.hdrGainMap {
                LabeledContent("HDR Gain Map") {
                    Text(hdr)
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            if style.hasTimeStamp {
                LabeledContent(lang.t("Date Stamp", "日期水印")) {
                    Text(lang.t("Enabled", "已开启"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - GPS Location & Native SwiftUI Map

    private var locationMapSection: some View {
        Section(lang.t("Location", "拍摄位置")) {
            if let coord = metadata?.coordinate {
                let displayCoord = GeoCoordinateTransform.wgs84ToGCJ02(coord)
                let region = MKCoordinateRegion(
                    center: displayCoord,
                    span: MKCoordinateSpan(latitudeDelta: 0.008, longitudeDelta: 0.008)
                )
                VStack(alignment: .leading, spacing: 10) {
                    ZStack(alignment: .topTrailing) {
                        Map(initialPosition: .region(region)) {
                            Marker(item.primaryFileName, coordinate: displayCoord)
                        }
                        .mapStyle(satelliteMap ? .hybrid : .standard)
                        .frame(height: 210)
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                        Button {
                            satelliteMap.toggle()
                        } label: {
                            Image(systemName: satelliteMap ? "map" : "globe.asia.australia.fill")
                                .font(.caption.weight(.semibold))
                                .frame(width: 32, height: 32)
                                .background(.ultraThinMaterial)
                                .clipShape(Circle())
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
            if let ev = metadata?.evBiasText {
                LabeledContent(lang.t("Exposure Bias", "曝光补偿")) {
                    Text(ev)
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            if let prog = metadata?.programLabel(in: lang) {
                LabeledContent(lang.t("Exposure Mode", "曝光模式")) {
                    Text(prog)
                        .font(.subheadline)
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

    private func reverseGeocode(_ queryCoord: CLLocationCoordinate2D) {
        geocoder.cancelGeocode()
        let loc = CLLocation(latitude: queryCoord.latitude, longitude: queryCoord.longitude)
        geocoder.reverseGeocodeLocation(loc) { placemarks, _ in
            guard let pm = placemarks?.first else { return }
            let parts = [pm.locality, pm.subLocality, pm.name].compactMap { $0 }
            var unique: [String] = []
            for p in parts where !unique.contains(p) { unique.append(p) }
            guard !unique.isEmpty else { return }
            let text = unique.joined(separator: " · ")
            DispatchQueue.main.async {
                self.placeName = text
            }
        }
    }

    private func openInAppleMaps(coord: CLLocationCoordinate2D, name: String) {
        let mapItem = MKMapItem(placemark: MKPlacemark(coordinate: coord))
        mapItem.name = name
        mapItem.openInMaps(launchOptions: [
            MKLaunchOptionsMapCenterKey: NSValue(mkCoordinate: coord),
            MKLaunchOptionsMapSpanKey: NSValue(mkCoordinateSpan: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01))
        ])
    }
}
