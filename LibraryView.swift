import SwiftUI
import AppKit
import Photos

// MARK: - 權限

final class LibraryAccess: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    static let shared = LibraryAccess()
    @Published private(set) var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published private(set) var version = 0      // 圖庫有變動時加一，畫面據此重新讀取
    private var observing = false

    var isGranted: Bool { status == .authorized || status == .limited }

    private override init() {
        super.init()
        observe()
    }

    func request() {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            DispatchQueue.main.async {
                self.status = status
                self.observe()
            }
        }
    }

    private func observe() {
        guard isGranted, !observing else { return }
        observing = true
        PHPhotoLibrary.shared().register(self)
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        DispatchQueue.main.async { self.version += 1 }
    }
}

// MARK: - 資料模型

struct LibraryItem: Identifiable {
    enum Status {
        case waiting
        case running(String, Double)
        case written(LibraryResult)
        case deleted(LibraryRecord)
        case skipped(String)
        case failed(String)
    }
    let id: String          // 舊檔在圖庫裡的識別碼
    let asset: PHAsset
    var name: String
    var status: Status = .waiting
    var isEdited = false
    var turns = 0           // 順時針轉幾個 90 度（0～3）
    var deleteOld = false   // 使用者是否勾選「刪除舊檔」
    var problem: String?    // 刪除前複查被擋下的原因

    var isPending: Bool {
        switch status {
        case .waiting, .failed: return true
        default: return false
        }
    }
    var isLive: Bool { asset.mediaSubtypes.contains(.photoLive) }
    var canRotate: Bool {
        if isLive || asset.mediaType == .video { return false }
        switch status {
        case .waiting, .skipped, .failed: return true
        default: return false
        }
    }
    var record: LibraryRecord? {
        switch status {
        case .written(let result): return result.record
        case .deleted(let record): return record
        default: return nil
        }
    }
    var canDeleteOld: Bool {
        if case .written(let result) = status { return result.record.verified }
        return false
    }
}

final class LibraryModel: ObservableObject {
    let isVideo: Bool
    @Published var items: [LibraryItem] = []
    @Published var isBrowsing = true
    @Published var picked: Set<String> = []
    @Published var browse = BrowseFilter()
    @Published var isRunning = false
    @Published var isBusy = false           // 正在重新驗證或刪除
    @Published var progress = 0.0           // 這一批的整體進度
    @Published var remaining: String?

    @Published var testOnly: Bool { didSet { save(testOnly, "testOnly") } }
    @Published var suffix: String { didSet { save(suffix, "suffix") } }
    @Published var skipIfLarger: Bool { didSet { save(skipIfLarger, "skipIfLarger") } }
    // 圖片
    @Published var format: ImageFormat { didSet { save(format.rawValue, "format") } }
    @Published var sizeMode: ImageSizeMode { didSet { save(sizeMode.rawValue, "sizeMode") } }
    @Published var sizeInput: String { didSet { save(sizeInput, "sizeInput") } }
    @Published var quality: Double { didSet { save(quality, "quality") } }
    @Published var edited: EditedMode {
        didSet {
            save(edited.rawValue, "edited")
            guard edited != .skip, !isLocked else { return }
            let reason = isVideo ? LibraryRules.editedVideoReason : LibraryRules.editedReason
            for item in items { if case .skipped(reason) = item.status { change(item.id) { $0.status = .waiting } } }
        }
    }
    @Published var compressLiveMovie: Bool { didSet { save(compressLiveMovie, "liveMovie") } }
    // 影片
    @Published var size: SizeOption { didSet { save(size.rawValue, "size") } }
    @Published var codec: CodecOption { didSet { save(codec.rawValue, "codec") } }
    @Published var speed: SpeedOption { didSet { save(speed.rawValue, "speed") } }
    @Published var crf: Double { didSet { save(crf, "crf") } }
    @Published var rateMode: RateOption { didSet { save(rateMode.rawValue, "rateMode") } }
    @Published var targetText: String { didSet { save(targetText, "targetMB") } }

    private let prefix: String
    private var runner: Runner?
    private var restored = false
    private let loader = DispatchQueue(label: "library-info", qos: .utility)

    init(isVideo: Bool) {
        self.isVideo = isVideo
        let prefix = isVideo ? "library.video." : "library.image."
        self.prefix = prefix
        let d = UserDefaults.standard
        testOnly = d.object(forKey: prefix + "testOnly") as? Bool ?? true
        let savedFormat = ImageFormat(rawValue: d.string(forKey: prefix + "format") ?? "") ?? .same
        format = ImageFormat.choices.contains(savedFormat) ? savedFormat : .same
        sizeMode = ImageSizeMode(rawValue: d.string(forKey: prefix + "sizeMode") ?? "") ?? .original
        sizeInput = d.string(forKey: prefix + "sizeInput") ?? "2048"
        quality = d.object(forKey: prefix + "quality") as? Double ?? 75
        skipIfLarger = d.object(forKey: prefix + "skipIfLarger") as? Bool ?? true
        edited = EditedMode(rawValue: d.string(forKey: prefix + "edited") ?? "") ?? .skip
        compressLiveMovie = d.object(forKey: prefix + "liveMovie") as? Bool ?? true
        size = SizeOption(rawValue: d.object(forKey: prefix + "size") as? Int ?? 0) ?? .original
        codec = CodecOption(rawValue: d.string(forKey: prefix + "codec") ?? "") ?? .same
        speed = SpeedOption(rawValue: d.string(forKey: prefix + "speed") ?? "") ?? .small
        crf = d.object(forKey: prefix + "crf") as? Double ?? 28
        rateMode = RateOption(rawValue: d.string(forKey: prefix + "rateMode") ?? "") ?? .quality
        targetText = d.string(forKey: prefix + "targetMB") ?? "25"
        suffix = d.string(forKey: prefix + "suffix") ?? ""
    }

    private func save(_ value: Any, _ key: String) { UserDefaults.standard.set(value, forKey: prefix + key) }

    var unit: String { isVideo ? "支" : "張" }
    var isLocked: Bool { isRunning || isBusy }
    var sizeValue: Double? {
        if sizeMode == .original { return 100 }
        guard let value = Double(sizeInput.trimmingCharacters(in: .whitespaces)), value >= 1, value <= 100_000 else { return nil }
        return sizeMode == .percent && value > 100 ? nil : value
    }
    /// 以 1 MB = 1,000,000 位元組計算，跟檔案模式一致
    var targetBytes: Int64? {
        guard rateMode == .size, let mb = Double(targetText.trimmingCharacters(in: .whitespaces)),
              mb >= 0.1, mb <= 100_000 else { return nil }
        return Int64(mb * 1_000_000)
    }
    var targetIsValid: Bool { rateMode == .quality || targetBytes != nil }
    var toolsMissing: [String] { isVideo || compressLiveMovie ? Tools.missing : [] }
    var pendingCount: Int { items.filter { $0.isPending }.count }
    var canStart: Bool {
        !isLocked && pendingCount > 0 && (isVideo ? toolsMissing.isEmpty && targetIsValid : sizeValue != nil)
    }
    var toDelete: [LibraryItem] { items.filter { $0.canDeleteOld && $0.deleteOld } }

    // MARK: 清單

    func add(_ assets: [PHAsset]) {
        let known = Set(items.map { $0.id })
        let mode = self.edited
        for asset in assets where !known.contains(asset.localIdentifier) {
            let id = asset.localIdentifier
            items.append(LibraryItem(id: id, asset: asset, name: "讀取中…"))
            loader.async {
                let resources = PHAssetResource.assetResources(for: asset)
                let name = resources.first { $0.type == .photo || $0.type == .video }?.originalFilename ?? "未命名"
                let reason = LibraryRules.skipReason(asset, resources, edited: mode)
                let edited = LibraryRules.isEdited(Set(resources.map { $0.type }))
                DispatchQueue.main.async {
                    self.change(id) { item in
                        item.name = name
                        item.isEdited = edited
                        if let reason = reason, case .waiting = item.status { item.status = .skipped(reason) }
                    }
                }
            }
        }
    }

    /// 找回上次已寫回、但還沒決定要不要刪舊檔的項目
    func restore() {
        guard !restored else { return }
        restored = true
        loader.async {
            for record in LibraryLedger.shared.all where record.isVideo == self.isVideo {
                guard let old = LibraryPipeline.fetch(record.oldID), let new = LibraryPipeline.fetch(record.newID) else {
                    // 可能只是圖庫暫時讀不到，紀錄留著，下次再試
                    continue
                }
                let checks = record.verified ? LibraryPipeline.compare(old, new, record) : []
                DispatchQueue.main.async {
                    guard !self.items.contains(where: { $0.id == record.oldID }) else { return }
                    self.items.append(LibraryItem(id: record.oldID, asset: old, name: record.name,
                                                  status: .written(LibraryResult(record: record, checks: checks))))
                    self.isBrowsing = false
                }
            }
        }
    }

    private func change(_ id: String, _ edit: (inout LibraryItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        edit(&items[index])
    }

    func setDelete(_ id: String, _ value: Bool) { change(id) { $0.deleteOld = value && $0.canDeleteOld } }

    func rotate(_ id: String, by turns: Int) {
        guard !isLocked else { return }
        change(id) { item in
            guard item.canRotate else { return }
            item.turns = (item.turns + turns + 4) % 4
            item.status = .waiting
        }
    }

    func rotateAll(by turns: Int) { for item in items { rotate(item.id, by: turns) } }

    var hasSkipped: Bool { items.contains { if case .skipped = $0.status { return true } else { return false } } }

    /// 換設定後可以再試；不能處理的項目，處理前會再檢查一次並維持略過
    func retrySkipped() {
        guard !isLocked else { return }
        for item in items { if case .skipped = item.status { change(item.id) { $0.status = .waiting } } }
    }

    /// 只從清單移除，圖庫裡的新舊檔都不會動
    func remove(_ id: String) {
        guard !isLocked else { return }
        LibraryLedger.shared.remove(id)
        items.removeAll { $0.id == id }
        if items.isEmpty { isBrowsing = true }
    }

    func clear() {
        guard !isLocked else { return }
        for item in items { LibraryLedger.shared.remove(item.id) }
        items = []
        isBrowsing = true
    }

    // MARK: 壓縮

    private func job(_ value: Double) -> LibraryJob {
        let temp = FileManager.default.temporaryDirectory   // 實際輸出位置由流程逐項指定
        if isVideo {
            return .video(ConvertSettings(speed: speed, targetBytes: targetBytes, skipIfLarger: skipIfLarger, size: size, codec: codec,
                                          crf: Int(crf), outputDir: temp, suffix: cleanFileSuffix(suffix)), edited: edited == .skip ? .skip : .flatten)
        }
        return .image(ImageSettings(format: format, sizeMode: sizeMode, sizeValue: value, quality: quality / 100,
                                    skipIfLarger: skipIfLarger, outputDir: temp, suffix: cleanFileSuffix(suffix)),
                      compressLiveMovie: compressLiveMovie && Tools.missing.isEmpty, edited: edited)
    }

    func start() {
        guard canStart, let value = sizeValue ?? (isVideo ? 100 : nil) else { return }
        let job = self.job(value)
        let pending = items.filter { $0.isPending }
        let queue = pending.map { $0.id }
        let turns = pending.map { $0.turns }
        let weights = pending.map { isVideo ? max($0.asset.duration, 1) : 1 }    // 影片以長度估算進度
        let total = max(weights.reduce(0, +), 1)
        let runner = Runner()
        self.runner = runner
        isRunning = true
        progress = 0
        remaining = nil
        for id in queue { change(id) { $0.status = .waiting } }
        Notifier.requestPermission()

        DispatchQueue.global(qos: .userInitiated).async {
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "照片圖庫壓縮")
            let started = Date()
            var handled = 0.0, encoded = 0.0, idle = 0.0     // 略過的項目不列入速度估算
            for (index, id) in queue.enumerated() {
                let weight = weights[index], itemStarted = Date()
                if runner.isCancelled { break }
                var status: LibraryItem.Status = .waiting
                autoreleasepool {
                    do {
                        let outcome = try LibraryPipeline.process(id, job: job, turns: turns[index], runner: runner) { stage, fraction in
                            let part = stage == "讀取原檔" ? 0 : stage == "壓縮" ? weight * fraction : weight
                            let done = encoded + part, elapsed = Date().timeIntervalSince(started) - idle
                            let left = total - handled - part, overall = (handled + part) / total
                            DispatchQueue.main.async {
                                self.change(id) { $0.status = .running(stage, fraction) }
                                self.progress = overall
                                if done > 0, elapsed > 3 { self.remaining = durationText(max(left, 0) / done * elapsed) }
                            }
                        }
                        switch outcome {
                        case .written(let result): status = .written(result)
                        case .skipped(let reason): status = .skipped(reason)
                        }
                    } catch {
                        status = runner.isCancelled ? .waiting : .failed(error.localizedDescription)
                    }
                }
                handled += weight
                if case .written = status { encoded += weight } else { idle += Date().timeIntervalSince(itemStarted) }
                let final = status, overall = handled / total
                DispatchQueue.main.async {
                    self.progress = overall
                    self.change(id) { item in
                        item.status = final
                        // 有任何資訊損失的項目不預先勾選，讓使用者自己決定
                        item.deleteOld = item.canDeleteOld && (item.record?.warnings.isEmpty ?? false)
                    }
                }
            }
            ProcessInfo.processInfo.endActivity(activity)
            DispatchQueue.main.async {
                self.isRunning = false
                self.runner = nil
                self.remaining = nil
                if !runner.isCancelled {
                    NSSound(named: "Glass")?.play()
                    let done = self.items.filter { queue.contains($0.id) && $0.canDeleteOld }.count
                    Notifier.send(title: "照片圖庫壓縮完成", body: "\(done) \(self.unit)已寫回並通過驗證，舊檔都還在")
                }
            }
        }
    }

    func cancel() { runner?.cancel() }

    func verifyAgain(_ id: String) {
        guard !isLocked, case .written(let result)? = items.first(where: { $0.id == id })?.status else { return }
        isBusy = true
        DispatchQueue.global(qos: .userInitiated).async {
            let checked = LibraryPipeline.verify(result.record, fileChecks: [])
            DispatchQueue.main.async {
                self.change(id) { $0.status = .written(checked) }
                self.isBusy = false
            }
        }
    }

    // MARK: 刪除舊檔

    func confirmDeletion() {
        let targets = toDelete
        guard !testOnly, !isLocked, !targets.isEmpty else { return }
        let records = targets.compactMap { $0.record }
        let saved = records.reduce(Int64(0)) { $0 + $1.oldBytes - $1.newBytes }
        let warned = records.filter { !$0.warnings.isEmpty }.count

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "刪除 \(records.count) \(unit)舊檔？"
        var lines = ["新檔會留在圖庫，共\(saved >= 0 ? "省下" : "增加") \(sizeText(abs(saved)))。",
                     "在「照片」裡加的標題、關鍵字、人物姓名不會轉到新檔，App 也無法檢查。",
                     "開啟 iCloud 照片時，其他裝置也會一起刪除。舊檔會先移到「最近刪除」，清除前仍佔用空間。"]
        let edited = records.filter { $0.editSignature != nil && !$0.keepsEdits }.count
        let kept = records.filter { $0.keepsEdits }.count
        if kept > 0 { lines.insert("其中 \(kept) 張保留了編輯紀錄（實驗功能）：請確定已在「照片」試過新檔可以「回復」。", at: 0) }
        if edited > 0 { lines.insert("其中 \(edited) \(unit)編輯過：新檔是目前的樣子，刪除舊檔後無法再回復成原始檔。", at: 0) }
        if warned > 0 { lines.insert("其中 \(warned) \(unit)有資訊損失，請先看過清單上的橘色說明。", at: 0) }
        alert.informativeText = lines.joined(separator: "\n\n")
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "刪除舊檔")
        guard alert.runModal() == .alertSecondButtonReturn else { return }

        isBusy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var outcome: (deleted: Set<String>, blocked: [String: String]) = ([], [:])
            var message: String?
            do { outcome = try LibraryPipeline.deleteOriginals(records) } catch { message = error.localizedDescription }
            DispatchQueue.main.async {
                for record in records {
                    self.change(record.oldID) { item in
                        if outcome.deleted.contains(record.oldID) {
                            item.status = .deleted(record)
                            item.deleteOld = false
                        } else if let problem = outcome.blocked[record.oldID] {
                            item.problem = problem
                            item.deleteOld = false
                        }
                    }
                }
                self.isBusy = false
                if let message = message {
                    let alert = NSAlert()
                    alert.messageText = "沒有刪除任何舊檔"
                    alert.informativeText = message
                    alert.runModal()
                }
            }
        }
    }
}

// MARK: - 縮圖

final class AssetImage: ObservableObject {
    @Published var image: NSImage?
    private var request: PHImageRequestID?

    func load(_ asset: PHAsset, _ side: CGFloat) {
        guard image == nil, request == nil else { return }
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        request = PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: side * 2, height: side * 2),
                                                        contentMode: .aspectFill, options: options) { [weak self] image, _ in
            guard let image = image else { return }
            DispatchQueue.main.async { self?.image = image }
        }
    }

    func cancel() {
        if let request = request { PHImageManager.default().cancelImageRequest(request) }
        request = nil
    }
    deinit { cancel() }
}

struct AssetThumbnail: View {
    let asset: PHAsset
    let side: CGFloat
    @StateObject private var loader = AssetImage()

    var body: some View {
        ZStack {
            Color.secondary.opacity(0.12)
            if let image = loader.image { Image(nsImage: image).resizable().scaledToFill() }
        }
        .frame(width: side, height: side)
        .clipped()
        .cornerRadius(4)
        .onAppear { loader.load(asset, side) }
        .onDisappear { loader.cancel() }
    }
}

// MARK: - 畫面

struct LibraryTab: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject private var access = LibraryAccess.shared

    var body: some View {
        if access.isGranted {
            HStack(spacing: 0) {
                Group {
                    if model.isBrowsing { LibraryBrowser(model: model, version: access.version) } else { LibraryList(model: model) }
                }
                .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                LibrarySettingsPanel(model: model).frame(width: 270)
            }
            .onAppear { model.restore() }
        } else {
            permission
        }
    }

    private var permission: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled").font(.system(size: 46)).foregroundColor(.secondary)
            Text("需要照片圖庫的讀寫權限").font(.title3)
            Text("壓縮後會先寫回新檔，舊檔只有在你確認後才會刪除").font(.caption).foregroundColor(.secondary)
            if access.status == .notDetermined {
                Button("允許存取…") { access.request() }
            } else {
                Text("請到「系統設定 → 隱私權與安全性 → 照片」開啟權限，再重新打開 App")
                    .font(.caption).foregroundColor(.orange)
                Button("打開系統設定") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 跟「照片」App 相同的分類，依圖庫標記過濾，可以搭配相簿使用
enum AssetFilter: String, CaseIterable, Identifiable {
    case all, screenshot, notScreenshot, live, portrait, panorama
    var id: String { rawValue }
    var label: String {
        switch self {
        case .all: return "全部"
        case .screenshot: return "截圖"
        case .notScreenshot: return "不含截圖"
        case .live: return "原況照片"
        case .portrait: return "人像"
        case .panorama: return "全景"
        }
    }
    var predicate: NSPredicate? {
        func has(_ subtype: PHAssetMediaSubtype) -> NSPredicate { NSPredicate(format: "(mediaSubtypes & %d) != 0", subtype.rawValue) }
        switch self {
        case .all: return nil
        case .screenshot: return has(.photoScreenshot)
        case .notScreenshot: return NSPredicate(format: "(mediaSubtypes & %d) == 0", PHAssetMediaSubtype.photoScreenshot.rawValue)
        case .live: return has(.photoLive)
        case .portrait: return has(.photoDepthEffect)
        case .panorama: return has(.photoPanorama)
        }
    }

}

enum DatePeriod: String, CaseIterable, Identifiable {
    case any, today, week, month, thisYear, lastYear, custom
    var id: String { rawValue }
    var label: String {
        switch self {
        case .any: return "不限"
        case .today: return "今天"
        case .week: return "最近 7 天"
        case .month: return "最近 30 天"
        case .thisYear: return "今年"
        case .lastYear: return "去年"
        case .custom: return "自訂…"
        }
    }

    /// 起點包含、終點不包含；自訂的起訖兩天都算在內，順序選反了也可以
    func range(from: Date, to: Date, now: Date = Date(), calendar: Calendar = .current) -> Range<Date>? {
        func day(_ date: Date, _ offset: Int) -> Date {
            let start = calendar.startOfDay(for: date)
            return calendar.date(byAdding: .day, value: offset, to: start) ?? start
        }
        func year(_ offset: Int) -> Range<Date>? {
            guard let date = calendar.date(byAdding: .year, value: offset, to: now),
                  let interval = calendar.dateInterval(of: .year, for: date) else { return nil }
            return interval.start..<interval.end
        }
        switch self {
        case .any: return nil
        case .today: return day(now, 0)..<day(now, 1)
        case .week: return day(now, -6)..<day(now, 1)
        case .month: return day(now, -29)..<day(now, 1)
        case .thisYear: return year(0)
        case .lastYear: return year(-1)
        case .custom: return day(min(from, to), 0)..<day(max(from, to), 1)
        }
    }
}

/// 瀏覽圖庫時的所有篩選條件，彼此同時成立
struct BrowseFilter: Equatable {
    var albumID = ""
    var type = AssetFilter.all
    var period = DatePeriod.any
    var from = Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
    var to = Date()
    var onlyFavorites = false
    var showsHidden = false

    var isActive: Bool { !albumID.isEmpty || type != .all || period != .any || onlyFavorites }

    func options(isVideo: Bool) -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeHiddenAssets = showsHidden
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let kind: PHAssetMediaType = isVideo ? .video : .image
        var rules = [NSPredicate(format: "mediaType == %d", kind.rawValue)]
        if let rule = type.predicate { rules.append(rule) }
        if onlyFavorites { rules.append(NSPredicate(format: "favorite == YES")) }
        if let range = period.range(from: from, to: to) {
            rules.append(NSPredicate(format: "creationDate >= %@ AND creationDate < %@", range.lowerBound as NSDate, range.upperBound as NSDate))
        }
        options.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: rules)
        return options
    }
}

struct LibraryBrowser: View {
    @ObservedObject var model: LibraryModel
    let version: Int
    @State private var albums: [PHAssetCollection] = []
    @State private var assets: PHFetchResult<PHAsset>?
    @State private var lastIndex: Int?
    @State private var focused: PHAsset?
    @State private var beforeDrag: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            filters.padding(10)
            Divider()
            grid
            Divider()
            if let asset = focused {
                AssetDetailPanel(asset: asset, mode: model.edited) { focused = nil }.id(asset.localIdentifier)
                Divider()
            }
            HStack {
                Text("已選 \(model.picked.count) \(model.unit)").foregroundColor(.secondary)
                Text("按住 Shift 拖拉或點選可複選，再拖一次取消").font(.caption).foregroundColor(.secondary)
                Spacer()
                Button("取消選取") { model.picked = [] }.disabled(model.picked.isEmpty)
                if !model.items.isEmpty { Button("回到清單") { model.isBrowsing = false } }
                Button("加入清單") { addPicked() }.disabled(model.picked.isEmpty || model.isLocked)
            }
            .padding(10)
        }
        .onAppear(perform: reload)
        .onChange(of: model.browse) { _ in focused = nil; model.picked = []; reload() }
        .onChange(of: version) { _ in
            reload()
            if let asset = focused { focused = LibraryPipeline.fetch(asset.localIdentifier) }
        }
    }

    /// 不同檔案夾裡可能有同名相簿，加上項目數才分得出來
    private func albumLabel(_ album: PHAssetCollection) -> String {
        let title = album.localizedTitle ?? "未命名"
        let isRepeated = albums.filter { $0.localizedTitle == album.localizedTitle }.count > 1
        guard isRepeated, album.estimatedAssetCount != NSNotFound else { return title }
        return "\(title)（\(album.estimatedAssetCount) 個項目）"
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("相簿", selection: $model.browse.albumID) {
                    Text("所有\(model.isVideo ? "影片" : "照片")").tag("")
                    ForEach(albums, id: \.localIdentifier) { Text(albumLabel($0)).tag($0.localIdentifier) }
                }
                .frame(maxWidth: 230)
                if !model.isVideo {
                    Picker("類型", selection: $model.browse.type) {
                        ForEach(AssetFilter.allCases) { Text($0.label).tag($0) }
                    }
                    .frame(maxWidth: 160)
                }
                Toggle("只看喜好項目", isOn: $model.browse.onlyFavorites)
                Toggle("包含隱藏項目", isOn: $model.browse.showsHidden)
                Spacer(minLength: 0)
            }
            HStack {
                Picker("日期", selection: $model.browse.period) {
                    ForEach(DatePeriod.allCases) { Text($0.label).tag($0) }
                }
                .frame(maxWidth: 160)
                if model.browse.period == .custom {
                    DatePicker("從", selection: $model.browse.from, displayedComponents: .date).fixedSize()
                    DatePicker("到", selection: $model.browse.to, displayedComponents: .date).fixedSize()
                }
                Spacer(minLength: 0)
                if let count = assets?.count { Text("\(count) \(model.unit)").font(.caption).foregroundColor(.secondary) }
                if model.browse.isActive {
                    Button("清除篩選") { model.browse = BrowseFilter(showsHidden: model.browse.showsHidden) }
                }
            }
        }
    }

    @ViewBuilder private var grid: some View {
        if let assets = assets, assets.count > 0 {
            MarqueeGrid(count: assets.count, onClick: click, onDragStart: { beforeDrag = model.picked }, onDrag: { indices in
                let covered = indices.filter { $0 < assets.count }.map { assets.object(at: $0).localIdentifier }
                // 以拖拉前的狀態反轉，方框縮回去時會自動復原
                let picked = beforeDrag.symmetricDifference(covered)
                if picked != model.picked { model.picked = picked }
            }) { index, side in
                if index < assets.count {
                    cell(assets.object(at: index), index, side).id(assets.object(at: index).localIdentifier)
                }
            }
        } else {
            Text("\(model.browse.isActive ? "沒有符合篩選條件的" : "這裡沒有")\(model.isVideo ? "影片" : "照片")").foregroundColor(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func cell(_ asset: PHAsset, _ index: Int, _ side: CGFloat) -> some View {
        let selected = model.picked.contains(asset.localIdentifier)
        let date = asset.creationDate.map { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short) }
        return AssetThumbnail(asset: asset, side: side)
            .overlay(badge(asset).padding(4), alignment: .bottomLeading)
            .overlay(Image(systemName: "checkmark.circle.fill").foregroundColor(.accentColor)
                        .background(Circle().fill(Color.white)).padding(5).opacity(selected ? 1 : 0), alignment: .topTrailing)
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.accentColor, lineWidth: selected ? 3 : 0))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text((date ?? "沒有日期") + (selected ? "，已選取" : "")))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { click(index) }
    }

    @ViewBuilder private func badge(_ asset: PHAsset) -> some View {
        HStack(spacing: 4) {
            if asset.isFavorite { Image(systemName: "heart.fill") }
            if asset.mediaSubtypes.contains(.photoLive) { Image(systemName: "livephoto") }
            if asset.mediaType == .video { Text(clockText(asset.duration)) }
        }
        .font(.caption)
        .foregroundColor(.white)
        .shadow(color: .black, radius: 2)
    }

    /// 點一下只選這一張並顯示詳細資料；按住 Shift 則連續加選，點到已選的就取消那一張
    private func click(_ index: Int) {
        guard let assets = assets, index < assets.count else { return }
        let asset = assets.object(at: index), id = asset.localIdentifier
        focused = asset
        if !NSEvent.modifierFlags.contains(.shift) {
            model.picked = [id]
        } else if model.picked.contains(id) {
            model.picked.remove(id)
        } else if let last = lastIndex, last < assets.count {
            model.picked.formUnion((min(last, index)...max(last, index)).map { assets.object(at: $0).localIdentifier })
        } else {
            model.picked.insert(id)
        }
        lastIndex = index
    }

    private func reload() {
        let list = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        // 共享相簿裡的是另一份副本，不能壓縮寫回，列出來只會跟同名的一般相簿混淆
        albums = (0..<list.count).map { list.object(at: $0) }
            .filter { $0.assetCollectionSubtype != .albumCloudShared }
            .sorted { ($0.localizedTitle ?? "").localizedStandardCompare($1.localizedTitle ?? "") == .orderedAscending }
        let options = model.browse.options(isVideo: model.isVideo)
        if let album = albums.first(where: { $0.localIdentifier == model.browse.albumID }) {
            assets = PHAsset.fetchAssets(in: album, options: options)
        } else {
            assets = PHAsset.fetchAssets(with: options)
        }
        lastIndex = nil
    }

    private func addPicked() {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        let found = PHAsset.fetchAssets(withLocalIdentifiers: Array(model.picked), options: options)
        model.add((0..<found.count).map { found.object(at: $0) })
        model.picked = []
        model.isBrowsing = false
    }
}

struct LibraryList: View {
    @ObservedObject var model: LibraryModel

    private var footerText: String {
        let records = model.items.compactMap { $0.record }
        var parts = ["共 \(model.items.count) \(model.unit)"]
        if !records.isEmpty {
            parts.append("寫回 \(records.count)：\(sizeText(records.reduce(0) { $0 + $1.oldBytes })) → \(sizeText(records.reduce(0) { $0 + $1.newBytes }))")
        }
        if model.isRunning { parts.append(model.remaining.map { "剩餘\($0)" } ?? "估算剩餘時間中…") }
        return parts.joined(separator: "　")
    }

    var body: some View {
        VStack(spacing: 0) {
            List(model.items) { item in LibraryRow(model: model, item: item) }
            Divider()
            if model.isRunning {
                HStack {
                    ProgressView(value: min(max(model.progress, 0), 1))
                    Text("\(Int(model.progress * 100))%").font(Font.caption.monospacedDigit()).foregroundColor(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.top, 8)
            }
            HStack {
                Text(footerText).foregroundColor(.secondary)
                Spacer()
                Button("重試略過項目") { model.retrySkipped() }.disabled(!model.hasSkipped)
                    .help("改完設定後，把略過的項目放回等待中")
                Button("從圖庫加入…") { model.isBrowsing = true }
                Button("清空") { model.clear() }.help("只清空清單，不會刪除圖庫裡的任何項目")
            }
            .disabled(model.isLocked)
            .padding(10)
        }
    }
}

struct LibraryRow: View {
    @ObservedObject var model: LibraryModel
    let item: LibraryItem

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            AssetThumbnail(asset: item.asset, side: 72).rotationEffect(.degrees(Double(item.turns) * 90))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    icon
                    Text(item.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    if !model.isLocked && item.canRotate {
                        Button { model.rotate(item.id, by: 3) } label: { Image(systemName: "rotate.left") }
                            .buttonStyle(BorderlessButtonStyle()).help("向左轉")
                        Button { model.rotate(item.id, by: 1) } label: { Image(systemName: "rotate.right") }
                            .buttonStyle(BorderlessButtonStyle()).help("向右轉")
                    }
                    if !model.isLocked {
                        Button { model.remove(item.id) } label: { Image(systemName: "xmark") }
                            .buttonStyle(BorderlessButtonStyle()).help("從清單移除（不會動到圖庫）")
                    }
                }
                detail
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder private var icon: some View {
        switch item.status {
        case .waiting: EmptyView()
        case .running: Image(systemName: "gearshape").foregroundColor(.accentColor)
        case .written(let result):
            if result.record.verified {
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
            } else {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
            }
        case .deleted: Image(systemName: "checkmark.seal.fill").foregroundColor(.green)
        case .skipped: Image(systemName: "minus.circle.fill").foregroundColor(.secondary)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundColor(.red)
        }
    }

    private var sourceLine: String {
        var parts = ["\(item.asset.pixelWidth)×\(item.asset.pixelHeight)"]
        if item.asset.mediaSubtypes.contains(.photoLive) { parts.append("原況照片") }
        if item.isEdited { parts.append("編輯過") }
        if item.asset.mediaType == .video { parts.append(clockText(item.asset.duration)) }
        return parts.joined(separator: "　")
    }

    @ViewBuilder private var detail: some View {
        switch item.status {
        case .waiting:
            Text(sourceLine).font(.caption).foregroundColor(.secondary)
        case .running(let stage, let fraction):
            HStack(alignment: .bottom) {
                CatProgressBar(fraction: fraction)
                Text(stage).font(.caption).foregroundColor(.secondary)
            }
        case .written(let result):
            table(result.record)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 3) {
                ForEach(result.checks) { CheckLabel(check: $0) }
            }
            ForEach(result.record.warnings, id: \.self) { Text($0).font(.caption).foregroundColor(.orange) }
            if let problem = item.problem { Text("沒有刪除：\(problem)").font(.caption).foregroundColor(.orange) }
            if result.record.verified {
                Toggle("確認後刪除舊檔", isOn: Binding(get: { item.deleteOld }, set: { model.setDelete(item.id, $0) }))
                    .font(.caption).disabled(model.isLocked || model.testOnly)
            } else {
                HStack {
                    Text("驗證未通過，舊檔保留；圖庫裡可能同時有新舊兩份").font(.caption).foregroundColor(.orange)
                    Button("重新驗證") { model.verifyAgain(item.id) }.disabled(model.isLocked)
                }
            }
        case .deleted(let record):
            table(record)
            Text("舊檔已移到「最近刪除」").font(.caption).foregroundColor(.secondary)
        case .skipped(let reason):
            Text("\(sourceLine)\n\(reason)").font(.caption).foregroundColor(.secondary)
        case .failed(let message):
            Text(message).font(.caption).foregroundColor(.red).lineLimit(3).help(message)
        }
    }

    private func table(_ record: LibraryRecord) -> some View {
        CompareTable(rows: [.text("規格", record.oldInfo, record.newInfo), .bytes(record.oldBytes, record.newBytes)])
    }
}

struct LibrarySettingsPanel: View {
    @ObservedObject var model: LibraryModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    section("檔名結尾") {
                        TextField("不加", text: $model.suffix).textFieldStyle(RoundedBorderTextFieldStyle())
                        hint("加在圖庫的原始檔名後面，例如 IMG_2108\(cleanFileSuffix(model.suffix))")
                    }
                    if model.isVideo { videoSettings } else { imageSettings }
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("容量沒有變小就不寫回", isOn: $model.skipIfLarger)
                        hint(model.isVideo ? "關掉後，換編碼時變大也會寫回" : "關掉後，換格式或轉向時變大也會寫回；HEIC 轉 JPEG、PNG 通常會變大")
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("只壓縮寫回、不刪除", isOn: $model.testOnly)
                        hint("測試用。先到「照片」檢查新檔，沒問題再關掉這個選項並確認刪除")
                    }
                    hint("在「照片」裡加的標題、關鍵字、人物姓名無法轉到新檔，整理過的項目請先別選")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .disabled(model.isLocked)
            }
            if !model.toolsMissing.isEmpty {
                Text("缺少 \(model.toolsMissing.joined(separator: "、"))" + (model.isVideo ? "" : "，原況短片會維持原檔")).foregroundColor(.orange)
                Text("brew install ffmpeg exiftool").font(.system(.caption, design: .monospaced))
            }
            actions
        }
        .padding(16)
    }

    @ViewBuilder private var imageSettings: some View {
        section("格式") {
            Picker("", selection: $model.format) { ForEach(ImageFormat.choices) { Text($0.label).tag($0) } }.labelsHidden()
            if !model.format.keepsAuxiliary {
                hint("這個格式存不了景深和 HDR，含有這些資料的照片（多數 iPhone 照片）和原況照片不會寫回")
            }
        }
        section("尺寸（等比例）") {
            Picker("", selection: $model.sizeMode) { ForEach(ImageSizeMode.allCases) { Text($0.label).tag($0) } }.labelsHidden()
            if model.sizeMode != .original {
                HStack {
                    TextField("", text: $model.sizeInput).textFieldStyle(RoundedBorderTextFieldStyle()).frame(width: 80)
                    Text(model.sizeMode.unit)
                }
                if model.sizeValue == nil {
                    Text(model.sizeMode == .percent ? "請輸入 1～100" : "請輸入 1～100000").font(.caption).foregroundColor(.red)
                }
            }
        }
        section("轉向") {
            HStack {
                Button("全部左轉") { model.rotateAll(by: 3) }
                Button("全部右轉") { model.rotateAll(by: 1) }
            }
            .disabled(!model.items.contains { $0.canRotate })
            hint("單張請用清單右邊的旋轉按鈕；原況照片不支援轉向")
        }
        section("畫質") {
            QualitySlider(value: $model.quality, range: 30...100, step: 5, label: "\(Int(model.quality))")
            if model.format == .same || model.format.isLossless { hint("PNG、TIFF 是無損格式，不受畫質影響") }
        }
        Toggle("原況照片的短片也壓縮", isOn: $model.compressLiveMovie)
        section("編輯過的照片") {
            Picker("", selection: $model.edited) { ForEach(EditedMode.allCases) { Text($0.label).tag($0) } }.labelsHidden()
            switch model.edited {
            case .skip:
                hint("套過濾鏡、自動校正、裁切或人像效果的照片會略過，原檔不動")
            case .flatten:
                hint("• 會保留：現在看到的樣子")
                hint("• 會失去：刪除舊檔後，無法回復原始照片或重新調整")
                hint("• 省最多空間")
            case .keep:
                hint("• 會保留：現在的樣子、編輯前的原圖（壓縮過）和調整紀錄")
                hint("• 固定原尺寸和原格式，只套用畫質設定，也不能轉向")
                hint("• 省的空間較少，因為要存兩張圖")
                Text("實驗功能：請先用一張不重要的照片，到「照片」試試新檔能不能「回復」").font(.caption).foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            hint("舊檔不會預先勾選刪除。RAW 和連拍一律略過")
        }
    }

    @ViewBuilder private var videoSettings: some View {
        section("編碼") {
            Picker("", selection: $model.codec) { ForEach(CodecOption.allCases) { Text($0.label).tag($0) } }.labelsHidden()
        }
        section("尺寸（等比例）") {
            Picker("", selection: $model.size) { ForEach(SizeOption.allCases) { Text($0.label).tag($0) } }.labelsHidden()
            hint("以短邊計算，較小的影片不會被放大")
        }
        section("壓縮方式") {
            Picker("", selection: $model.rateMode) { ForEach(RateOption.allCases) { Text($0.label).tag($0) } }
                .labelsHidden().pickerStyle(SegmentedPickerStyle())
            if model.rateMode == .quality {
                CRFSlider(crf: $model.crf)
            } else {
                HStack {
                    Text("每支不超過")
                    TextField("25", text: $model.targetText).textFieldStyle(RoundedBorderTextFieldStyle()).frame(width: 64)
                    Text("MB")
                }
                if model.targetIsValid {
                    hint("太小會變糊，可以搭配較小的尺寸")
                } else {
                    Text("請輸入 0.1～100000 的數字").font(.caption).foregroundColor(.red)
                }
            }
        }
        section("速度") {
            Picker("", selection: $model.speed) { ForEach(SpeedOption.allCases) { Text($0.label).tag($0) } }
                .labelsHidden().pickerStyle(SegmentedPickerStyle())
            hint(model.speed == .small ? "檔案最小，但比較慢" : "用 Mac 的硬體編碼，同畫質下檔案較大")
        }
        section("編輯過的影片") {
            Picker("", selection: $model.edited) { ForEach([EditedMode.skip, .flatten]) { Text($0.label).tag($0) } }.labelsHidden()
            if model.edited == .skip {
                hint("剪輯、裁切、調色或套過濾鏡的影片會略過，原檔不動")
            } else {
                hint("• 會保留：現在看到的樣子")
                hint("• 會失去：剪掉的片段；刪除舊檔後，無法回復成原始檔")
                hint("舊檔不會預先勾選刪除。慢動作、電影效果、空間影片仍會略過")
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if model.isRunning {
            Button { model.cancel() } label: { Text("停止").frame(maxWidth: .infinity) }.controlSize(.large)
        } else {
            Button { model.start() } label: {
                Text(model.pendingCount > 0 ? "壓縮並寫回（\(model.pendingCount)）" : "壓縮並寫回").frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(!model.canStart)
        }
        if !model.testOnly {
            Button { model.confirmDeletion() } label: {
                Text(model.isBusy ? "處理中…" : "確認並刪除舊檔（\(model.toDelete.count)）").frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .disabled(model.isLocked || model.toDelete.isEmpty)
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content()
        }
    }
}
