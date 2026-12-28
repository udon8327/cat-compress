import SwiftUI
import AVFoundation
import ImageIO
import Photos

/// 讀取單一項目的詳細資料；只讀這台 Mac 上已有的檔案，不會觸發 iCloud 下載
final class AssetDetail: ObservableObject {
    struct Row: Identifiable {
        let name: String
        let value: String
        var id: String { name }
    }
    @Published private(set) var name = ""
    @Published private(set) var rows: [Row] = []
    @Published private(set) var note: String?
    @Published private(set) var isLoading = false

    private var runner = Runner()
    private let queue = DispatchQueue(label: "asset-detail", qos: .userInitiated)

    func load(_ asset: PHAsset, mode: EditedMode) {
        runner.cancel()     // 快速切換時，不必等上一張讀完
        let runner = Runner()
        self.runner = runner
        name = "讀取中…"
        note = nil
        isLoading = true
        rows = AssetDetail.libraryRows(asset)

        queue.async {
            if runner.isCancelled { return }
            let resources = PHAssetResource.assetResources(for: asset)
            let name = resources.first { $0.type == .photo || $0.type == .video }?.originalFilename ?? "未命名"
            let albums = LibraryRules.albums(asset).map { $0.localizedTitle ?? "未命名" }
            let reason = LibraryRules.skipReason(asset, resources, edited: mode)
            let edited = LibraryRules.isEdited(Set(resources.map { $0.type }))
            self.publish(runner) {
                self.name = name
                if !albums.isEmpty { self.rows.append(Row(name: "相簿", value: albums.joined(separator: "、"))) }
                self.note = reason.map { "壓縮時會略過：\($0)" }
                    ?? (!edited ? nil : mode == .keep ? "編輯過：會連同編輯紀錄一起壓縮（實驗）"
                                                    : "編輯過：會以目前的樣子壓縮，刪除舊檔後無法再回復成原始檔")
            }
            var extra: [Row]
            do {
                extra = try asset.mediaType == .video ? AssetDetail.videoRows(asset, runner)
                                                      : AssetDetail.photoRows(resources, runner)
            } catch {
                extra = [Row(name: "檔案", value: "這台 Mac 上讀不到原檔，可能還在 iCloud")]
            }
            self.publish(runner) {
                self.rows += extra
                self.isLoading = false
            }
        }
    }

    func cancel() { runner.cancel() }
    deinit { runner.cancel() }

    private func publish(_ runner: Runner, _ change: @escaping () -> Void) {
        DispatchQueue.main.async { if !runner.isCancelled { change() } }
    }

    private static func libraryRows(_ asset: PHAsset) -> [Row] {
        var rows: [Row] = []
        if let date = asset.creationDate {
            rows.append(Row(name: "拍攝時間", value: DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .medium)))
        }
        rows.append(Row(name: "尺寸", value: "\(asset.pixelWidth)×\(asset.pixelHeight)"))
        if asset.mediaType == .video { rows.append(Row(name: "長度", value: clockText(asset.duration))) }
        if let place = asset.location?.coordinate {
            rows.append(Row(name: "位置", value: String(format: "%.4f, %.4f", place.latitude, place.longitude)))
        }
        var marks: [String] = []
        if asset.mediaSubtypes.contains(.photoLive) { marks.append("原況照片") }
        if asset.mediaSubtypes.contains(.photoScreenshot) { marks.append("截圖") }
        if asset.mediaSubtypes.contains(.photoPanorama) { marks.append("全景") }
        if asset.isFavorite { marks.append("喜好") }
        if asset.isHidden { marks.append("已隱藏") }
        if !marks.isEmpty { rows.append(Row(name: "標記", value: marks.joined(separator: "、"))) }
        return rows
    }

    private static func photoRows(_ resources: [PHAssetResource], _ runner: Runner) throws -> [Row] {
        guard let photo = resources.first(where: { $0.type == .photo }) else { throw Failure("沒有照片") }
        let fm = FileManager.default
        let folder = LibraryPipeline.tempRoot.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let file = folder.appendingPathComponent("photo")
        try LibraryPipeline.export(photo, to: file, runner: runner, allowsNetwork: false) { _ in }
        var size = sizeText(Converter.fileSize(file))
        if let movie = resources.first(where: { $0.type == .pairedVideo }) {
            let clip = folder.appendingPathComponent("movie")
            if (try? LibraryPipeline.export(movie, to: clip, runner: runner, allowsNetwork: false) { _ in }) != nil {
                size += " ＋ 短片 " + sizeText(Converter.fileSize(clip))
            }
        }
        var rows = [Row(name: "容量", value: size)]
        guard let info = try? ImageInfo(file) else { return rows }
        rows.append(Row(name: "格式", value: info.formatName))
        if let device = info.device { rows.append(Row(name: "裝置", value: device)) }
        if let lens = info.lens { rows.append(Row(name: "鏡頭", value: lens)) }
        let exposure = exposureText(info.properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:])
        if !exposure.isEmpty { rows.append(Row(name: "曝光", value: exposure)) }
        var extras: [String] = []
        if !info.available(ImageIOSymbol.hdr).isEmpty { extras.append("HDR") }
        if !info.available(ImageIOSymbol.depth).isEmpty { extras.append("景深") }
        if !extras.isEmpty { rows.append(Row(name: "附加資料", value: extras.joined(separator: "、"))) }
        return rows
    }

    static func exposureText(_ exif: [CFString: Any]) -> String {
        var parts: [String] = []
        if let focal = exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? Double, focal > 0 { parts.append("\(Int(focal)) mm") }
        if let aperture = exif[kCGImagePropertyExifFNumber] as? Double, aperture > 0 { parts.append(String(format: "ƒ/%.1f", aperture)) }
        if let time = exif[kCGImagePropertyExifExposureTime] as? Double, time > 0 {
            parts.append(time < 0.5 ? "1/\(Int((1 / time).rounded())) 秒" : String(format: "%.1f 秒", time))
        }
        if let iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first { parts.append("ISO \(iso)") }
        return parts.joined(separator: "　")
    }

    private static func videoRows(_ asset: PHAsset, _ runner: Runner) throws -> [Row] {
        let options = PHVideoRequestOptions()
        options.version = .original
        options.isNetworkAccessAllowed = false
        let done = DispatchSemaphore(value: 0)
        var file: URL?
        let request = PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { found, _, _ in
            file = (found as? AVURLAsset)?.url
            done.signal()
        }
        if done.wait(timeout: .now() + 15) == .timedOut {
            PHImageManager.default().cancelImageRequest(request)
            throw Failure("讀取逾時")
        }
        guard let url = file else { throw Failure("沒有本機檔案") }
        var rows = [Row(name: "容量", value: sizeText(Converter.fileSize(url)))]
        if Tools.missing.isEmpty, let info = try? VideoInfo.read(url, runner) {
            rows.append(Row(name: "編碼", value: "\(info.codecName)　\(Int(info.fps.rounded())) fps"))
            if let data = try? Metadata.read(url, runner) {
                if let device = data.device { rows.append(Row(name: "裝置", value: device)) }
                if let lens = data.lens { rows.append(Row(name: "鏡頭", value: lens)) }
            }
        }
        return rows
    }
}

struct AssetDetailPanel: View {
    let asset: PHAsset
    let mode: EditedMode
    let onClose: () -> Void
    @StateObject private var detail = AssetDetail()

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            AssetThumbnail(asset: asset, side: 120)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(detail.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    if detail.isLoading { ProgressView().controlSize(.small).scaleEffect(0.7) }
                    Spacer()
                    Button(action: onClose) { Image(systemName: "xmark") }
                        .buttonStyle(BorderlessButtonStyle()).help("關閉詳細資料")
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 10, alignment: .topLeading)],
                                  alignment: .leading, spacing: 4) {
                            ForEach(detail.rows) { row in
                                HStack(alignment: .top, spacing: 6) {
                                    Text(row.name).foregroundColor(.secondary)
                                    Text(row.value).lineLimit(2).help(row.value)
                                }
                            }
                        }
                        if let note = detail.note { Text(note).foregroundColor(.orange) }
                    }
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(10)
        .frame(height: 140)
        .onAppear { detail.load(asset, mode: mode) }
        .onChange(of: mode) { detail.load(asset, mode: $0) }
        .onDisappear { detail.cancel() }
    }
}
