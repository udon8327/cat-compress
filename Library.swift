import Foundation
import AVFoundation
import CoreLocation
import CryptoKit
import Photos
import UniformTypeIdentifiers

// MARK: - 資料

/// 編輯過的項目（濾鏡、自動校正、裁切、剪輯、人像）要怎麼處理；影片只提供 skip 和 flatten
enum EditedMode: String, CaseIterable, Identifiable {
    case skip, flatten, keep
    var id: String { rawValue }
    var label: String {
        switch self {
        case .skip: return "略過"
        case .flatten: return "以目前的樣子壓縮"
        case .keep: return "保留編輯紀錄（實驗）"
        }
    }
}

enum LibraryJob {
    case image(ImageSettings, compressLiveMovie: Bool, edited: EditedMode)
    case video(ConvertSettings, edited: EditedMode)

    var skipIfLarger: Bool {
        switch self {
        case .image(let settings, _, _): return settings.skipIfLarger
        case .video(let settings, _): return settings.skipIfLarger
        }
    }
    var edited: EditedMode {
        switch self {
        case .image(_, _, let value), .video(_, let value): return value
        }
    }
    var suffix: String {
        switch self {
        case .image(let settings, _, _): return settings.suffix
        case .video(let settings, _): return settings.suffix
        }
    }
}

/// 一次寫回的紀錄；會存到磁碟，當掉或重開後仍找得到新舊兩份
struct LibraryRecord: Codable {
    let oldID: String
    var newID: String
    let isVideo: Bool
    let name: String
    let oldBytes: Int64
    let newBytes: Int64
    let oldInfo: String
    let newInfo: String
    let width: Int
    let height: Int
    let hashes: [Int: String]   // 資源類型 → 寫入檔案的 SHA-256
    var warnings: [String]
    var editSignature: String?  // 編輯過的舊檔才有；用來發現舊檔後來又被改過
    var verified = false

    /// 新檔裡有沒有一起寫入調整紀錄
    var keepsEdits: Bool { hashes[PHAssetResourceType.adjustmentData.rawValue] != nil }
}

struct LibraryResult {
    var record: LibraryRecord
    var checks: [Check]
}

enum LibraryOutcome {
    case written(LibraryResult)
    case skipped(String)
}

final class LibraryLedger {
    static let shared = LibraryLedger()
    private let lock = NSLock()
    private let file: URL
    private var records: [String: LibraryRecord] = [:]

    private init() {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CatCompress")
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        file = base.appendingPathComponent("library.json")
        guard let data = try? Data(contentsOf: file) else { return }
        if let saved = try? JSONDecoder().decode([String: LibraryRecord].self, from: data) {
            records = saved
        } else {
            try? fm.moveItem(at: file, to: base.appendingPathComponent("library-broken-\(UUID().uuidString).json"))
        }
    }

    var all: [LibraryRecord] {
        lock.lock(); defer { lock.unlock() }
        return Array(records.values)
    }
    func put(_ record: LibraryRecord) { edit { $0[record.oldID] = record } }
    func remove(_ oldID: String) { edit { $0[oldID] = nil } }

    private func edit(_ change: (inout [String: LibraryRecord]) -> Void) {
        lock.lock(); defer { lock.unlock() }
        change(&records)
        if let data = try? JSONEncoder().encode(records) { try? data.write(to: file, options: .atomic) }
    }
}

// MARK: - 略過規則

enum LibraryRules {
    // 較新的類型在舊版開發工具裡沒有名稱，直接用位元判斷
    private static let spatial: UInt = 1 << 10
    private static let cinematic: UInt = 1 << 21
    /// 播放方式的暫時標記，不影響內容
    static let ignoredSubtypes: UInt = 1 << 16

    static let editedReason = "編輯過的照片（含濾鏡、自動校正、人像等效果）。要壓縮請到右側「編輯過的照片」選擇處理方式"
    static let editedVideoReason = "編輯過的影片（含剪輯、濾鏡等）。要壓縮請到右側「編輯過的影片」選擇處理方式"
    private static let editTypes: Set<PHAssetResourceType> = [.adjustmentData, .fullSizePhoto, .fullSizeVideo, .adjustmentBasePhoto,
                                                             .fullSizePairedVideo, .adjustmentBasePairedVideo, .adjustmentBaseVideo]

    static func isEdited(_ types: Set<PHAssetResourceType>) -> Bool { !types.isDisjoint(with: editTypes) }

    /// 編輯過的照片要有完整的成品檔才能處理
    static func editedPhotoProblem(_ types: Set<PHAssetResourceType>, isLive: Bool, mode: EditedMode = .flatten) -> String? {
        if types.contains(.fullSizeVideo) || types.contains(.adjustmentBaseVideo) { return "循環播放或來回播放效果，壓縮會失去效果" }
        guard types.isSubset(of: editTypes.union([.photo, .pairedVideo])) else { return "檔案組成特殊，先略過" }
        guard types.contains(.fullSizePhoto) else { return "編輯過，但讀不到編輯後的成品照片" }
        if isLive && !types.contains(.fullSizePairedVideo) { return "編輯過的原況照片，但讀不到編輯後的短片" }
        if mode == .keep {
            guard types.contains(.photo), types.contains(.adjustmentData) else { return "沒有完整的編輯紀錄，請改用「以目前的樣子壓縮」" }
            guard PHAssetCreationRequest.supportsAssetResourceTypes(types.map { NSNumber(value: $0.rawValue) }) else {
                return "系統不支援寫入這種編輯紀錄，請改用「以目前的樣子壓縮」"
            }
        }
        return nil
    }

    /// 編輯過的影片要有系統產生好的成品檔才能處理
    static func editedVideoProblem(_ types: Set<PHAssetResourceType>) -> String? {
        guard types.isSubset(of: editTypes.union([.video])) else { return "檔案組成特殊，先略過" }
        return types.contains(.fullSizeVideo) ? nil : "編輯過，但讀不到編輯後的成品影片"
    }

    /// 不能處理時回傳原因。只放行已知的資源組合，其他一律略過。
    static func skipReason(_ asset: PHAsset, _ resources: [PHAssetResource], edited mode: EditedMode = .skip) -> String? {
        if asset.sourceType != .typeUserLibrary { return "來自共享相簿或同步裝置，不是圖庫裡的原檔" }
        if asset.representsBurst || asset.burstIdentifier != nil { return "連拍照片，先略過" }
        let types = Set(resources.map { $0.type })
        if resources.contains(where: { UTType($0.uniformTypeIdentifier)?.conforms(to: .rawImage) ?? false }) {
            return "RAW 照片，先略過"
        }
        let edited = isEdited(types), isLive = asset.mediaSubtypes.contains(.photoLive)
        // 慢動作本身就帶有調整紀錄，要先判斷，才不會建議使用者去開沒有用的選項
        if asset.mediaSubtypes.contains(.videoHighFrameRate) { return "慢動作影片，壓縮會失去慢動作效果" }
        if edited && asset.mediaType == .video {
            if mode == .skip { return editedVideoReason }
            if let problem = editedVideoProblem(types) { return problem }
        } else if edited {
            if mode == .skip { return editedReason }
            if asset.playbackStyle != .image && asset.playbackStyle != .livePhoto { return "動態效果的照片，壓縮會失去效果" }
            if let problem = editedPhotoProblem(types, isLive: isLive, mode: mode) { return problem }
        }

        let bits = asset.mediaSubtypes.rawValue
        if bits & spatial != 0 { return "空間照片或影片，壓縮會失去立體效果" }
        if bits & cinematic != 0 { return "電影效果影片，壓縮會失去景深資料" }

        let allowed: [Set<PHAssetResourceType>]
        switch asset.mediaType {
        case .image: allowed = edited ? [types] : isLive ? [[.photo, .pairedVideo]] : [[.photo]]
        case .video: allowed = edited ? [types] : [[.video]]
        default: return "不支援的類型"
        }
        guard allowed.contains(types), resources.count == types.count else { return "檔案組成特殊或讀不到，先略過" }
        guard asset.canPerform(.delete), asset.canPerform(.properties) else { return "圖庫不允許修改這個項目" }
        if albums(asset).contains(where: { !$0.canPerform(.addContent) }) { return "所在的相簿不允許加入新檔" }
        return nil
    }

    static let screenshotWarning = "新檔不再歸類為「截圖」，其他內容不受影響"

    static func lostScreenshot(_ old: UInt, _ new: UInt) -> Bool { old & ~new & PHAssetMediaSubtype.photoScreenshot.rawValue != 0 }

    /// 新檔少了哪些分類；截圖只影響分類、不影響內容，另外用提醒處理
    static func lostTypes(_ old: UInt, _ new: UInt) -> [String] {
        let names: [(PHAssetMediaSubtype, String)] = [(.photoLive, "原況"), (.photoPanorama, "全景"), (.photoHDR, "HDR 分類"),
                                                      (.photoDepthEffect, "人像"), (.videoHighFrameRate, "慢動作"), (.videoTimelapse, "縮時攝影")]
        var lost = old & ~new & ~PHAssetMediaSubtype.photoScreenshot.rawValue
        var result: [String] = []
        for (type, name) in names where lost & type.rawValue != 0 {
            result.append(name)
            lost &= ~type.rawValue
        }
        if lost != 0 { result.append("其他分類（代碼 \(lost)）") }
        return result
    }

    static func albums(_ asset: PHAsset) -> [PHAssetCollection] {
        let found = PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil)
        return (0..<found.count).map { found.object(at: $0) }
    }
}

// MARK: - 壓縮與寫回

enum LibraryPipeline {
    static let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("CatCompressLibrary")

    static func fetch(_ id: String) -> PHAsset? {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        return PHAsset.fetchAssets(withLocalIdentifiers: [id], options: options).firstObject
    }

    struct Package {
        var files: [(type: PHAssetResourceType, url: URL)]
        var fileExtension: String
        var oldInfo: String, newInfo: String
        var size: PixelSize
        var checks: [Check]
        var warnings: [String]
        var isConversion = false    // 換了格式、編碼或轉向，不只是壓縮
    }
    enum Compressed {
        case ready(Package)
        case skipped(String)
    }

    static func process(_ id: String, job: LibraryJob, turns: Int = 0, runner: Runner,
                        stage: @escaping (String, Double) -> Void) throws -> LibraryOutcome {
        guard let asset = fetch(id) else { throw Failure("圖庫裡找不到這個項目") }
        let resources = PHAssetResource.assetResources(for: asset)
        if let reason = LibraryRules.skipReason(asset, resources, edited: job.edited) { return .skipped(reason) }
        let signature = try editSignature(resources)

        let fm = FileManager.default
        let folder = tempRoot.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }

        var sources: [PHAssetResourceType: URL] = [:]
        for (index, resource) in resources.enumerated() {
            // 分開資料夾，避免共用的轉檔流程把短片當成旁邊的檔案一起複製
            let part = folder.appendingPathComponent("source\(index)")
            try fm.createDirectory(at: part, withIntermediateDirectories: true)
            let url = part.appendingPathComponent("item." + safeExtension(resource))
            try export(resource, to: url, runner: runner) {
                stage("讀取原檔", (Double(index) + $0) / Double(resources.count))
            }
            sources[resource.type] = url
        }
        let output = folder.appendingPathComponent("output")
        try fm.createDirectory(at: output, withIntermediateDirectories: true)

        stage("壓縮", 0)
        let compressed: Compressed
        var visibleBytes: Int64 = 0     // 目前樣子的檔案大小，不含編輯前的原圖
        switch job {
        case .image(let settings, let compressLiveMovie, .keep) where signature != nil:
            visibleBytes = sources.values.reduce(Int64(0)) { $0 + Converter.fileSize($1) }
            compressed = try compressKeepingEdits(sources, settings: settings, turns: turns, compressMovie: compressLiveMovie,
                                                  output: output, runner: runner) { stage("壓縮", $0) }
        case .image(let settings, let compressLiveMovie, _):
            // 編輯過的照片改用成品檔，否則寫回後會變回沒有編輯的樣子
            guard let photo = sources[signature == nil ? .photo : .fullSizePhoto] else { throw Failure("讀不到照片檔案") }
            let isLive = asset.mediaSubtypes.contains(.photoLive)
            let clip = signature == nil ? sources[.pairedVideo] : isLive ? sources[.fullSizePairedVideo] : nil
            visibleBytes = Converter.fileSize(photo) + (clip.map(Converter.fileSize) ?? 0)
            compressed = try compressImage(photo, movie: clip, settings: settings, turns: turns,
                                           compressMovie: compressLiveMovie, output: output, runner: runner) { stage("壓縮", $0) }
        case .video(let settings, _):
            // 編輯過的影片改用成品檔，否則寫回後會變回剪輯前的樣子
            guard let movie = sources[signature == nil ? .video : .fullSizeVideo] else { throw Failure("讀不到影片原檔") }
            visibleBytes = Converter.fileSize(movie)
            compressed = try compressVideo(movie, settings: settings, output: output, runner: runner) { stage("壓縮", $0) }
        }
        var package: Package
        switch compressed {
        case .skipped(let reason): return .skipped(reason)
        case .ready(let value): package = value
        }
        if signature != nil && job.edited != .keep { package.warnings = editedWarnings(sources, package, runner) + package.warnings }

        let oldBytes = sources.values.reduce(Int64(0)) { $0 + Converter.fileSize($1) }
        if asset.mediaSubtypes.contains(.photoScreenshot), let photo = package.files.first?.url, !sources.values.contains(photo),
           let marked = markScreenshot(photo, runner) {
            package.files[0].url = marked
        }
        let newBytes = package.files.reduce(Int64(0)) { $0 + Converter.fileSize($1.url) }
        guard newBytes > 0 else { throw Failure("壓縮後的檔案是空的，沒有寫回") }
        if newBytes >= visibleBytes && !(package.isConversion && !job.skipIfLarger) {
            var reason = "處理後沒有變小（\(sizeText(visibleBytes)) → \(sizeText(newBytes))），沒有寫回"
            if package.isConversion {
                reason += "。要照樣轉檔，請關掉「容量沒有變小就不寫回」再重試"
            }
            return .skipped(reason)
        }
        let lost = package.checks.filter { $0.state == .lost }.map { $0.name }
        if !lost.isEmpty { throw Failure("壓縮後沒有保留\(lost.joined(separator: "、"))，沒有寫回") }
        if runner.isCancelled { throw Failure("已取消") }

        let main = resources.first { $0.type == .photo || $0.type == .video }
        let original = main?.originalFilename ?? "item"
        var hashes: [Int: String] = [:]
        for file in package.files { hashes[file.type.rawValue] = try hash(file.url) }

        // 壓縮可能花很久，寫回前重新讀取，避免用到過期的喜好、相簿或漏掉剛做的編輯
        guard let current = fetch(id) else { throw Failure("原檔在處理途中已從圖庫移除") }
        let latest = PHAssetResource.assetResources(for: current)
        if let reason = LibraryRules.skipReason(current, latest, edited: job.edited) { return .skipped(reason) }
        guard try editSignature(latest) == signature else { throw Failure("處理途中照片又被編輯，沒有寫回，請再試一次") }

        var record = LibraryRecord(oldID: id, newID: "", isVideo: current.mediaType == .video, name: original,
                                   oldBytes: oldBytes, newBytes: newBytes, oldInfo: package.oldInfo, newInfo: package.newInfo,
                                   width: package.size.width, height: package.size.height, hashes: hashes,
                                   warnings: package.warnings, editSignature: signature)
        stage("寫回圖庫", 0)
        let base = (original as NSString).deletingPathExtension + job.suffix
        record = try write(package, record: record, asset: current, baseName: base)

        // 已經寫入，就算這時按停止也要驗證完，才不會留下狀態不明的新檔
        stage("驗證", 0)
        return .written(verify(record, fileChecks: package.checks))
    }

    private static func safeExtension(_ resource: PHAssetResource) -> String {
        let own = (resource.originalFilename as NSString).pathExtension
        if !own.isEmpty, own.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) { return own }
        return UTType(resource.uniformTypeIdentifier)?.preferredFilenameExtension ?? "dat"
    }

    // MARK: 讀取資源

    private static func stream(_ resource: PHAssetResource, runner: Runner, allowsNetwork: Bool = true, progress: @escaping (Double) -> Void,
                               sink: @escaping (Data) throws -> Void) throws {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = allowsNetwork
        let done = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var failure: Error?
        var lastActivity = Date()
        func touch() { lock.lock(); lastActivity = Date(); lock.unlock() }
        options.progressHandler = { touch(); progress($0) }

        let manager = PHAssetResourceManager.default()
        let request = manager.requestData(for: resource, options: options, dataReceivedHandler: { data in
            touch()
            lock.lock(); let failed = failure != nil; lock.unlock()
            if failed { return }
            do { try sink(data) } catch { lock.lock(); failure = error; lock.unlock() }
        }, completionHandler: { error in
            lock.lock(); if failure == nil { failure = error }; lock.unlock()
            done.signal()
        })
        while done.wait(timeout: .now() + 0.2) == .timedOut {
            lock.lock(); let failed = failure, idle = Date().timeIntervalSince(lastActivity); lock.unlock()
            if runner.isCancelled || failed != nil || idle > 180 {
                manager.cancelDataRequest(request)
                throw runner.isCancelled ? Failure("已取消") : failed ?? Failure("從 iCloud 下載逾時，請檢查網路")
            }
        }
        lock.lock(); defer { lock.unlock() }
        if let error = failure { throw error }
    }

    static func export(_ resource: PHAssetResource, to url: URL, runner: Runner, allowsNetwork: Bool = true,
                       progress: @escaping (Double) -> Void) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw Failure("無法建立暫存檔") }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try stream(resource, runner: runner, allowsNetwork: allowsNetwork, progress: progress) { try handle.write(contentsOf: $0) }
        guard Converter.fileSize(url) > 0 else { throw Failure("讀到的原檔是空的") }
    }

    private static func text(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    static func hash(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 4 << 20), !data.isEmpty { hasher.update(data: data) }
        return text(hasher.finalize())
    }

    private static func hash(_ resource: PHAssetResource) throws -> String {
        var hasher = SHA256()
        try stream(resource, runner: Runner(), progress: { _ in }) { hasher.update(data: $0) }
        return text(hasher.finalize())
    }

    /// 沒編輯過是 nil；編輯內容一變，指紋就會變
    private static func editSignature(_ resources: [PHAssetResource]) throws -> String? {
        guard LibraryRules.isEdited(Set(resources.map { $0.type })) else { return nil }
        guard let source = resources.first(where: { $0.type == .adjustmentData })
                ?? resources.first(where: { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo })
        else { throw Failure("讀不到編輯紀錄") }
        return try hash(source)
    }

    /// 原圖和成品各自壓縮，調整紀錄原封不動一起寫回。
    /// 調整紀錄裡的位置是對著原圖算的，所以固定原尺寸、原格式、不轉向。
    static func compressKeepingEdits(_ sources: [PHAssetResourceType: URL], settings base: ImageSettings, turns: Int, compressMovie: Bool,
                                     output: URL, runner: Runner, progress: @escaping (Double) -> Void) throws -> Compressed {
        if turns % 4 != 0 { return .skipped("保留編輯紀錄時不能轉向，請轉回原方向再試") }
        guard let original = sources[.photo], let rendered = sources[.fullSizePhoto], sources[.adjustmentData] != nil
        else { throw Failure("編輯紀錄不完整") }
        var settings = base
        settings.format = .same
        settings.sizeMode = .original
        settings.sizeValue = 100

        func part(_ name: String, _ photo: URL, _ movie: URL?, _ range: ClosedRange<Double>) throws -> Compressed {
            let folder = output.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let result = try compressImage(photo, movie: movie, settings: settings, compressMovie: compressMovie, output: folder, runner: runner) {
                progress(range.lowerBound + (range.upperBound - range.lowerBound) * $0)
            }
            if case .ready(let package) = result {
                guard try ImageInfo(package.files[0].url).type == ImageInfo(photo).type else { return .skipped("無法以原格式寫入，不能保留編輯紀錄") }
            }
            return result
        }
        guard case .ready(let first) = try part("original", original, sources[.pairedVideo], 0...0.5)
        else { return .skipped("編輯前的原圖無法壓縮（動圖、空間照片或配對碼不一致）") }
        if runner.isCancelled { throw Failure("已取消") }
        guard case .ready(var package) = try part("rendered", rendered, sources[.fullSizePairedVideo], 0.5...1)
        else { return .skipped("編輯後的成品無法壓縮（格式特殊或配對碼不一致）") }

        package.files = first.files + package.files.map { ($0.type == .pairedVideo ? .fullSizePairedVideo : .fullSizePhoto, $0.url) }
        // 其餘檔案（調整紀錄、調整基準）一個位元組都不改
        let handled = Set(package.files.map { $0.type })
        for (type, url) in sources where !handled.contains(type) { package.files.append((type, url)) }
        package.checks = first.checks + package.checks.map { Check(name: "成品" + $0.name, state: $0.state, detail: $0.detail) }
        package.warnings = ["保留編輯紀錄是實驗功能：刪除舊檔前，請先在「照片」確認新檔可以「回復」",
                            "回復後得到的是壓縮過的原圖"] + Array(Set(first.warnings + package.warnings)).sorted()
        return .ready(package)
    }

    /// 補上 iPhone 截圖慣用的註記，讓「照片」有機會認得；做不到就回傳 nil，沿用原本的輸出檔
    static func markScreenshot(_ photo: URL, _ runner: Runner) -> URL? {
        func comment(_ info: ImageInfo) -> String? {
            (info.properties[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifUserComment] as? String
        }
        guard Tools.find("exiftool") != nil, let before = try? ImageInfo(photo), comment(before) == nil else { return nil }
        let copy = photo.deletingLastPathComponent().appendingPathComponent("marked-\(UUID().uuidString).\(photo.pathExtension)")
        guard (try? FileManager.default.copyItem(at: photo, to: copy)) != nil else { return nil }
        let result = try? runner.run("exiftool", ["-q", "-overwrite_original", "-EXIF:UserComment=Screenshot", copy.path])
        guard result?.status == 0, let after = try? ImageInfo(copy), comment(after) == "Screenshot",
              after.type == before.type, after.displaySize == before.displaySize,
              !ImageConverter.compare(before, after).contains(where: { $0.state == .lost }) else { return nil }
        return copy
    }

    static func editedWarnings(_ sources: [PHAssetResourceType: URL], _ package: Package, _ runner: Runner) -> [String] {
        var warnings = ["以編輯後的樣子寫回；刪除舊檔後，無法再回復成原始檔"]
        if sources[.pairedVideo] != nil && package.files.count == 1 { warnings.append("已關閉的原況短片不會保留") }
        // 系統產生成品時就可能丟掉一些資料，跟編輯前的原檔比對後列出來
        var checks: [Check] = []
        if let original = sources[.photo], let old = try? ImageInfo(original), let new = try? ImageInfo(package.files[0].url) {
            checks = ImageConverter.compare(old, new).filter { $0.name != "色彩" && $0.name != "原況" }
        } else if let original = sources[.video], let old = try? Metadata.read(original, runner),
                  let new = try? Metadata.read(package.files[0].url, runner) {
            checks = Converter.compare(old, new)
            if (try? sameHDR(original, package.files[0].url, runner)) == false {
                checks.append(Check(name: "HDR", state: .lost, detail: ""))
            }
        }
        let lost = checks.filter { $0.state == .lost }.map { $0.name }
        if !lost.isEmpty { warnings.append("跟編輯前的原檔相比，少了或改變了：\(lost.joined(separator: "、"))") }
        return warnings
    }

    // MARK: 壓縮

    static func compressImage(_ photo: URL, movie: URL?, settings base: ImageSettings, turns: Int = 0, compressMovie: Bool,
                              output: URL, runner: Runner, progress: @escaping (Double) -> Void) throws -> Compressed {
        let info = try ImageInfo(photo)
        let transparent = base.format == .jpeg && isTransparent(info)
        if transparent { return .skipped("有透明背景，轉成 JPEG 會被填白") }
        if let movie = movie {
            if !base.format.keepsAuxiliary { return .skipped("原況照片只能轉成 HEIC 或 JPEG") }
            if turns % 4 != 0 { return .skipped("原況照片的短片無法一起轉向，請轉回原方向再試") }
            guard let id = info.liveID, id == LiveMovie.contentID(movie) else {
                return .skipped("原況照片的照片和短片配對碼不一致，先略過")
            }
        }
        var settings = base
        settings.outputDir = output
        settings.skipIfLarger = false
        settings.suffix = ""

        let result: ImageResult
        switch try ImageConverter.convert(photo, turns: turns, settings: settings) {
        case .skipped(let reason): return .skipped(reason)
        case .converted(let value): result = value
        }
        progress(movie == nil ? 1 : 0.2)
        // 共用流程看不到短片，會提示「沒有找到短片」，這裡由下面成對處理
        var warnings = (result.note ?? "").components(separatedBy: "；").filter { !$0.isEmpty && !$0.hasPrefix("原況照片") && !$0.hasPrefix("JPEG 不支援透明") }

        let converted = base.format != .same && base.format.type != info.type || turns % 4 != 0
        let keepsPhoto = !converted && result.newBytes >= result.oldBytes
        let newPhoto = keepsPhoto ? photo : result.output
        let after = try ImageInfo(newPhoto)
        var package = Package(files: [(.photo, newPhoto)], fileExtension: newPhoto.pathExtension,
                              oldInfo: "\(info.displaySize.text) \(info.formatName)",
                              newInfo: "\(after.displaySize.text) \(after.formatName)",
                              size: after.displaySize, checks: ImageConverter.compare(info, after), warnings: [])
        if let movie = movie {
            var newMovie = movie
            if compressMovie {
                do {
                    newMovie = try compressLiveMovie(movie, output: output, runner: runner) { progress(0.2 + 0.8 * $0) }
                    if !LiveMovie.canPair(photo: newPhoto, movie: newMovie) { newMovie = movie }
                } catch {
                    if runner.isCancelled { throw error }
                }
                if newMovie == movie { warnings.append("原況短片維持原檔，只壓縮照片") }
            }
            guard LiveMovie.canPair(photo: newPhoto, movie: newMovie) else {
                throw Failure("壓縮後無法組成原況照片，沒有寫回")
            }
            package.checks.append(Check(name: "照片與短片配對", state: .kept, detail: info.liveID ?? ""))
            package.files.append((.pairedVideo, newMovie))
        }
        package.warnings = warnings
        package.isConversion = converted
        return .ready(package)
    }

    /// 很多截圖帶有透明通道但其實完全不透明，所以要看實際像素
    private static func isTransparent(_ info: ImageInfo) -> Bool {
        guard info.hasAlpha else { return false }
        let w = info.storedSize.width, h = info.storedSize.height
        guard let image = CGImageSourceCreateImageAtIndex(info.source, info.index, nil),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
        else { return true }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return true }
        return UnsafeBufferPointer(start: pixels, count: w * h).contains { $0 < 255 }
    }

    /// 壓縮原況短片並接回計時資訊軌；任何一項沒保留就丟出錯誤，由呼叫端改用原短片
    static func compressLiveMovie(_ movie: URL, output: URL, runner: Runner,
                                  progress: @escaping (Double) -> Void) throws -> URL {
        let folder = output.appendingPathComponent("live")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let settings = ConvertSettings(speed: .small, targetBytes: nil, skipIfLarger: true, size: .original,
                                       codec: .same, crf: 26, outputDir: folder, suffix: "")
        guard case .converted(let result) = try Converter.convert(movie, settings: settings, runner: runner, progress: progress)
        else { throw Failure("短片沒有變小") }

        let merged = folder.appendingPathComponent("merged.mov")
        try LiveMovie.merge(encoded: result.output, original: movie, to: merged)
        let before = try Metadata.read(movie, runner)
        try runner.run("exiftool", Converter.exiftoolArguments(source: movie, target: merged, date: before.captureDateText))
        if runner.isCancelled { throw Failure("已取消") }

        let old = AVURLAsset(url: movie), new = AVURLAsset(url: merged)
        let checks = Converter.compare(before, try Metadata.read(merged, runner))
        guard !checks.contains(where: { $0.state == .lost }),
              LiveMovie.contentID(movie) == LiveMovie.contentID(merged),
              old.tracks(withMediaType: .metadata).count == new.tracks(withMediaType: .metadata).count,
              sameLength(old, new), try sameHDR(movie, merged, runner),
              Converter.fileSize(merged) < Converter.fileSize(movie) else { throw Failure("短片資訊不完整") }
        return merged
    }

    static func compressVideo(_ movie: URL, settings base: ConvertSettings, output: URL, runner: Runner,
                              progress: @escaping (Double) -> Void) throws -> Compressed {
        var settings = base
        settings.outputDir = output
        settings.skipIfLarger = false   // 大小由 process 統一判斷
        settings.suffix = ""
        let result: ConvertResult
        switch try Converter.convert(movie, settings: settings, runner: runner, progress: progress) {
        case .skipped(let reason): return .skipped(reason)
        case .converted(let value): result = value
        }
        let old = AVURLAsset(url: movie), new = AVURLAsset(url: result.output)
        var checks = result.checks
        checks.append(Check(name: "長度", state: sameLength(old, new) && new.isPlayable ? .kept : .lost, detail: "影片長度與播放"))
        if result.oldCodec.hasSuffix("HDR") {
            checks.append(Check(name: "HDR", state: try sameHDR(movie, result.output, runner) ? .kept : .lost, detail: result.newCodec))
        }
        var warnings = [result.note].compactMap { $0 }
        if hasDolbyVision(old) && !hasDolbyVision(new) { warnings.append("失去 Dolby Vision 動態資訊") }
        if old.tracks(withMediaType: .audio).count > new.tracks(withMediaType: .audio).count {
            warnings.append("只保留第一條聲音（空間音訊或其他音軌未保留）")
        }
        return .ready(Package(files: [(.video, result.output)], fileExtension: result.output.pathExtension,
                              oldInfo: "\(result.oldSize.text) \(result.oldCodec)", newInfo: "\(result.newSize.text) \(result.newCodec)",
                              size: result.newSize, checks: checks, warnings: warnings,
                              isConversion: result.oldCodec != result.newCodec))
    }

    private static func sameLength(_ a: AVAsset, _ b: AVAsset) -> Bool { abs(a.duration.seconds - b.duration.seconds) < 0.5 }

    private static func sameHDR(_ a: URL, _ b: URL, _ runner: Runner) throws -> Bool {
        let old = try VideoInfo.read(a, runner)
        if !old.isHDR { return true }
        let new = try VideoInfo.read(b, runner)
        return new.transfer == old.transfer && new.primaries == old.primaries && new.is10Bit
    }

    private static func hasDolbyVision(_ asset: AVAsset) -> Bool {
        asset.tracks(withMediaType: .video).flatMap { $0.formatDescriptions }.contains { item in
            let atoms = CMFormatDescriptionGetExtension(item as! CMFormatDescription,
                extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
            return ["dvcC", "dvvC", "dvwC"].contains { atoms?[$0] != nil }
        }
    }

    // MARK: 寫回

    private static func filename(_ type: PHAssetResourceType, _ base: String, _ ext: String) -> String {
        switch type {
        case .pairedVideo: return base + ".MOV"
        case .adjustmentData: return "Adjustments." + ext
        case .fullSizePhoto: return "FullSizeRender." + ext
        case .fullSizePairedVideo: return "FullSizeRender.MOV"
        case .adjustmentBasePhoto, .adjustmentBasePairedVideo: return "AdjustmentBase." + ext
        default: return base + "." + ext
        }
    }

    private static func write(_ package: Package, record: LibraryRecord, asset: PHAsset, baseName: String) throws -> LibraryRecord {
        var saved = record
        let albums = LibraryRules.albums(asset)
        do {
            try PHPhotoLibrary.shared().performChangesAndWait {
                let request = PHAssetCreationRequest.forAsset()
                for file in package.files {
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = filename(file.type, baseName, file.url.pathExtension)
                    request.addResource(with: file.type, fileURL: file.url, options: options)
                }
                request.creationDate = asset.creationDate
                request.location = asset.location
                request.isFavorite = asset.isFavorite
                request.isHidden = asset.isHidden
                guard let placeholder = request.placeholderForCreatedAsset else { return }
                saved.newID = placeholder.localIdentifier
                // 提交前先記下來，萬一這時當掉，下次開啟仍能對出新舊兩份
                LibraryLedger.shared.put(saved)

                let options = PHFetchOptions()
                options.includeHiddenAssets = true
                for album in albums {
                    let content = PHAsset.fetchAssets(in: album, options: options)
                    let change = PHAssetCollectionChangeRequest(for: album, assets: content)
                    let index = content.index(of: asset)
                    if index != NSNotFound && album.canPerform(.rearrangeContent) {
                        change?.insertAssets([placeholder] as NSArray, at: IndexSet(integer: index))
                    } else {
                        change?.addAssets([placeholder] as NSArray)
                    }
                }
            }
        } catch {
            LibraryLedger.shared.remove(record.oldID)
            throw Failure("寫回圖庫失敗，原檔沒有變動：\(error.localizedDescription)")
        }
        guard !saved.newID.isEmpty else { throw Failure("圖庫沒有回傳新檔的識別碼，請到「照片」確認是否多了一份") }
        return saved
    }

    // MARK: 驗證

    static func compare(_ old: PHAsset, _ new: PHAsset, _ record: LibraryRecord) -> [Check] {
        func check(_ name: String, _ same: Bool, _ detail: String) -> Check {
            Check(name: name, state: same ? .kept : .lost, detail: detail)
        }
        var checks: [Check] = []
        if let date = old.creationDate {
            let same = new.creationDate.map { abs($0.timeIntervalSince(date)) < 1 } ?? false
            checks.append(check("圖庫日期", same, "\(date)"))
        }
        switch (old.location, new.location) {
        case (nil, nil): break
        case (let a?, let b?): checks.append(check("圖庫位置", a.distance(from: b) < 10, "相差 \(Int(a.distance(from: b))) 公尺"))
        case (nil, _): checks.append(check("圖庫位置", false, "原檔已移除位置，新檔卻帶有位置"))
        default: checks.append(check("圖庫位置", false, "新檔沒有位置"))
        }
        checks.append(check("喜好", old.isFavorite == new.isFavorite, old.isFavorite ? "已加入喜好" : "未加入喜好"))
        checks.append(check("隱藏", old.isHidden == new.isHidden, old.isHidden ? "已隱藏" : "未隱藏"))
        let albums = LibraryRules.albums(old), present = Set(LibraryRules.albums(new).map { $0.localIdentifier })
        if !albums.isEmpty {
            let missing = albums.filter { !present.contains($0.localIdentifier) }.map { $0.localizedTitle ?? "未命名" }
            checks.append(check("相簿", missing.isEmpty, missing.isEmpty ? "\(albums.count) 本相簿" : "缺少：\(missing.joined(separator: "、"))"))
        }
        var ignored = LibraryRules.ignoredSubtypes
        // 編輯後的成品已經把人像效果畫進照片，不再屬於可調整的景深照片
        if record.editSignature != nil && !record.keepsEdits { ignored |= PHAssetMediaSubtype([.photoDepthEffect, .photoHDR]).rawValue }
        let missing = LibraryRules.lostTypes(old.mediaSubtypes.rawValue & ~ignored, new.mediaSubtypes.rawValue)
        checks += missing.map { check($0, false, "舊檔屬於這個分類，新檔沒有") }
        if missing.isEmpty { checks.append(check("照片類型", old.mediaType == new.mediaType, "原況、全景等分類")) }
        let size = [new.pixelWidth, new.pixelHeight].sorted(), expected = [record.width, record.height].sorted()
        checks.append(check("圖庫尺寸", abs(size[0] - expected[0]) <= 2 && abs(size[1] - expected[1]) <= 2, "\(new.pixelWidth)×\(new.pixelHeight)"))
        let types = Set(PHAssetResource.assetResources(for: new).map { $0.type.rawValue })
        checks.append(check("檔案齊全", Set(record.hashes.keys).isSubset(of: types), "\(record.hashes.count) 個檔案"))
        if record.keepsEdits { checks.append(check("編輯紀錄", types.contains(PHAssetResourceType.adjustmentData.rawValue), "調整紀錄已寫入新檔")) }
        return checks
    }

    /// 核對圖庫屬性，並把新檔讀回來逐位元組比對。不會刪除任何東西。
    static func verify(_ input: LibraryRecord, fileChecks: [Check]) -> LibraryResult {
        var record = input
        var checks: [Check] = []
        // 圖庫會在背景補齊分類與尺寸，給它一點時間
        for attempt in 0..<12 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.5) }
            guard let old = fetch(record.oldID), let new = fetch(record.newID) else {
                checks = [Check(name: "新舊檔案", state: .lost, detail: "圖庫裡找不到新檔或舊檔")]
                continue
            }
            checks = compare(old, new, record)
            let unmarked = LibraryRules.lostScreenshot(old.mediaSubtypes.rawValue, new.mediaSubtypes.rawValue)
            record.warnings.removeAll { $0 == LibraryRules.screenshotWarning }
            if unmarked { record.warnings.append(LibraryRules.screenshotWarning) }
            // 截圖分類可能晚一點才出現，多等幾次，但不擋下驗證
            if !checks.contains(where: { $0.state == .lost }) && (!unmarked || attempt >= 5) { break }
        }
        if !checks.contains(where: { $0.state == .lost }), let new = fetch(record.newID) {
            let resources = PHAssetResource.assetResources(for: new)
            let same = !record.hashes.isEmpty && record.hashes.allSatisfy { type, expected in
                guard let resource = resources.first(where: { $0.type.rawValue == type }) else { return false }
                return (try? hash(resource)) == expected
            }
            checks.append(Check(name: "內容一致", state: same ? .kept : .lost, detail: "從圖庫讀回後與壓縮檔比對"))
        }
        record.verified = !checks.contains { $0.state == .lost }
        LibraryLedger.shared.put(record)
        return LibraryResult(record: record, checks: fileChecks + checks)
    }

    // MARK: 刪除舊檔

    /// 刪除前再查一次現況；有任何疑慮就回傳原因並保留舊檔
    static func deletionProblem(_ record: LibraryRecord) -> String? {
        guard record.verified, !record.newID.isEmpty, record.newID != record.oldID else { return "尚未通過驗證" }
        guard let new = fetch(record.newID) else { return "圖庫裡找不到新檔" }
        guard let old = fetch(record.oldID) else { return "圖庫裡找不到舊檔" }
        let resources = PHAssetResource.assetResources(for: old)
        if let reason = LibraryRules.skipReason(old, resources, edited: record.editSignature == nil ? .skip : record.keepsEdits ? .keep : .flatten) { return "舊檔已有變動：\(reason)" }
        do {
            guard try editSignature(resources) == record.editSignature else { return "舊檔在壓縮後又被編輯過" }
        } catch { return "無法確認舊檔有沒有再被編輯" }
        let lost = compare(old, new, record).filter { $0.state == .lost }.map { $0.name }
        return lost.isEmpty ? nil : "新舊檔的\(lost.joined(separator: "、"))不一致"
    }

    /// 全專案唯一會刪除圖庫項目的地方。回傳已刪除的舊檔，以及被擋下的原因。
    static func deleteOriginals(_ records: [LibraryRecord]) throws -> (deleted: Set<String>, blocked: [String: String]) {
        var blocked: [String: String] = [:]
        var assets: [PHAsset] = []
        for record in records {
            if let problem = deletionProblem(record) {
                blocked[record.oldID] = problem
            } else if let asset = fetch(record.oldID) {
                assets.append(asset)
            }
        }
        guard !assets.isEmpty else { return ([], blocked) }
        try PHPhotoLibrary.shared().performChangesAndWait { PHAssetChangeRequest.deleteAssets(assets as NSArray) }
        let deleted = Set(assets.map { $0.localIdentifier })
        for id in deleted { LibraryLedger.shared.remove(id) }
        return (deleted, blocked)
    }
}
