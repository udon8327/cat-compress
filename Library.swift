import Foundation
import AVFoundation
import CoreLocation
import CryptoKit
import Photos
import UniformTypeIdentifiers

// MARK: - 資料

enum LibraryJob {
    case image(ImageSettings, compressLiveMovie: Bool)
    case video(ConvertSettings)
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
    let warnings: [String]
    var verified = false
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

    /// 不能處理時回傳原因。只放行已知的資源組合，其他一律略過。
    static func skipReason(_ asset: PHAsset, _ resources: [PHAssetResource]) -> String? {
        if asset.sourceType != .typeUserLibrary { return "來自共享相簿或同步裝置，不是圖庫裡的原檔" }
        if asset.representsBurst || asset.burstIdentifier != nil { return "連拍照片，先略過" }
        let types = Set(resources.map { $0.type })
        if resources.contains(where: { UTType($0.uniformTypeIdentifier)?.conforms(to: .rawImage) ?? false }) {
            return "RAW 照片，先略過"
        }
        let edits: Set<PHAssetResourceType> = [.adjustmentData, .fullSizePhoto, .fullSizeVideo, .adjustmentBasePhoto,
                                              .fullSizePairedVideo, .adjustmentBasePairedVideo, .adjustmentBaseVideo]
        if !types.isDisjoint(with: edits) { return "編輯過（含人像、慢動作等系統效果），先略過" }

        let bits = asset.mediaSubtypes.rawValue
        if bits & spatial != 0 { return "空間照片或影片，壓縮會失去立體效果" }
        if bits & cinematic != 0 { return "電影效果影片，壓縮會失去景深資料" }
        if asset.mediaSubtypes.contains(.videoHighFrameRate) { return "慢動作影片，壓縮會失去慢動作效果" }

        let allowed: [Set<PHAssetResourceType>]
        switch asset.mediaType {
        case .image: allowed = asset.mediaSubtypes.contains(.photoLive) ? [[.photo, .pairedVideo]] : [[.photo]]
        case .video: allowed = [[.video]]
        default: return "不支援的類型"
        }
        guard allowed.contains(types), resources.count == types.count else { return "檔案組成特殊或讀不到，先略過" }
        guard asset.canPerform(.delete), asset.canPerform(.properties) else { return "圖庫不允許修改這個項目" }
        if albums(asset).contains(where: { !$0.canPerform(.addContent) }) { return "所在的相簿不允許加入新檔" }
        return nil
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
    }
    enum Compressed {
        case ready(Package)
        case skipped(String)
    }

    static func process(_ id: String, job: LibraryJob, runner: Runner,
                        stage: @escaping (String, Double) -> Void) throws -> LibraryOutcome {
        guard let asset = fetch(id) else { throw Failure("圖庫裡找不到這個項目") }
        let resources = PHAssetResource.assetResources(for: asset)
        if let reason = LibraryRules.skipReason(asset, resources) { return .skipped(reason) }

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
        switch job {
        case .image(let settings, let compressLiveMovie):
            guard let photo = sources[.photo] else { throw Failure("讀不到照片原檔") }
            compressed = try compressImage(photo, movie: sources[.pairedVideo], settings: settings,
                                           compressMovie: compressLiveMovie, output: output, runner: runner) { stage("壓縮", $0) }
        case .video(let settings):
            guard let movie = sources[.video] else { throw Failure("讀不到影片原檔") }
            compressed = try compressVideo(movie, settings: settings, output: output, runner: runner) { stage("壓縮", $0) }
        }
        let package: Package
        switch compressed {
        case .skipped(let reason): return .skipped(reason)
        case .ready(let value): package = value
        }

        let oldBytes = sources.values.reduce(Int64(0)) { $0 + Converter.fileSize($1) }
        let newBytes = package.files.reduce(Int64(0)) { $0 + Converter.fileSize($1.url) }
        guard newBytes > 0 else { throw Failure("壓縮後的檔案是空的，沒有寫回") }
        if newBytes >= oldBytes { return .skipped("壓縮後沒有變小，沒有寫回") }
        let lost = package.checks.filter { $0.state == .lost }.map { $0.name }
        if !lost.isEmpty { throw Failure("壓縮後沒有保留\(lost.joined(separator: "、"))，沒有寫回") }
        if runner.isCancelled { throw Failure("已取消") }

        let main = resources.first { $0.type == .photo || $0.type == .video }
        let original = main?.originalFilename ?? "item"
        var hashes: [Int: String] = [:]
        for file in package.files { hashes[file.type.rawValue] = try hash(file.url) }

        // 壓縮可能花很久，寫回前重新讀取，避免用到過期的喜好、相簿或漏掉剛做的編輯
        guard let current = fetch(id) else { throw Failure("原檔在處理途中已從圖庫移除") }
        if let reason = LibraryRules.skipReason(current, PHAssetResource.assetResources(for: current)) { return .skipped(reason) }

        var record = LibraryRecord(oldID: id, newID: "", isVideo: current.mediaType == .video, name: original,
                                   oldBytes: oldBytes, newBytes: newBytes, oldInfo: package.oldInfo, newInfo: package.newInfo,
                                   width: package.size.width, height: package.size.height, hashes: hashes,
                                   warnings: package.warnings)
        stage("寫回圖庫", 0)
        let base = (original as NSString).deletingPathExtension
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

    private static func stream(_ resource: PHAssetResource, runner: Runner, progress: @escaping (Double) -> Void,
                               sink: @escaping (Data) throws -> Void) throws {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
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

    private static func export(_ resource: PHAssetResource, to url: URL, runner: Runner,
                               progress: @escaping (Double) -> Void) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw Failure("無法建立暫存檔") }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try stream(resource, runner: runner, progress: progress) { try handle.write(contentsOf: $0) }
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

    // MARK: 壓縮

    static func compressImage(_ photo: URL, movie: URL?, settings base: ImageSettings, compressMovie: Bool,
                              output: URL, runner: Runner, progress: @escaping (Double) -> Void) throws -> Compressed {
        let info = try ImageInfo(photo)
        if settingsWouldFlatten(info, base) { return .skipped("有透明背景，轉成 JPEG 會被填白") }
        if let movie = movie {
            guard let id = info.liveID, id == LiveMovie.contentID(movie) else {
                return .skipped("原況照片的照片和短片配對碼不一致，先略過")
            }
        }
        var settings = base
        settings.outputDir = output
        settings.skipIfLarger = false
        settings.suffix = ""

        let result: ImageResult
        switch try ImageConverter.convert(photo, turns: 0, settings: settings) {
        case .skipped(let reason): return .skipped(reason)
        case .converted(let value): result = value
        }
        progress(movie == nil ? 1 : 0.2)
        // 共用流程看不到短片，會提示「沒有找到短片」，這裡由下面成對處理
        var warnings = (result.note ?? "").components(separatedBy: "；").filter { !$0.isEmpty && !$0.hasPrefix("原況照片") }

        let keepsPhoto = result.newBytes >= result.oldBytes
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
        return .ready(package)
    }

    private static func settingsWouldFlatten(_ info: ImageInfo, _ settings: ImageSettings) -> Bool {
        settings.format == .jpeg && info.hasAlpha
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
        settings.skipIfLarger = true
        settings.suffix = ""
        let result: ConvertResult
        switch try Converter.convert(movie, settings: settings, runner: runner, progress: progress) {
        case .skipped: return .skipped("壓縮後沒有變小，沒有寫回")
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
                              size: result.newSize, checks: checks, warnings: warnings))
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

    private static func write(_ package: Package, record: LibraryRecord, asset: PHAsset, baseName: String) throws -> LibraryRecord {
        var saved = record
        let albums = LibraryRules.albums(asset)
        do {
            try PHPhotoLibrary.shared().performChangesAndWait {
                let request = PHAssetCreationRequest.forAsset()
                for file in package.files {
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = baseName + "." + (file.type == .pairedVideo ? "MOV" : package.fileExtension)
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
        let before = old.mediaSubtypes.rawValue & ~LibraryRules.ignoredSubtypes
        checks.append(check("照片類型", old.mediaType == new.mediaType && before & ~new.mediaSubtypes.rawValue == 0, "原況、全景、截圖等分類"))
        let size = [new.pixelWidth, new.pixelHeight].sorted(), expected = [record.width, record.height].sorted()
        checks.append(check("圖庫尺寸", abs(size[0] - expected[0]) <= 2 && abs(size[1] - expected[1]) <= 2, "\(new.pixelWidth)×\(new.pixelHeight)"))
        let types = Set(PHAssetResource.assetResources(for: new).map { $0.type.rawValue })
        checks.append(check("檔案齊全", Set(record.hashes.keys).isSubset(of: types), "\(record.hashes.count) 個檔案"))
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
            if !checks.contains(where: { $0.state == .lost }) { break }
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
        if let reason = LibraryRules.skipReason(old, PHAssetResource.assetResources(for: old)) { return "舊檔已有變動：\(reason)" }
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
