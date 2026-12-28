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
    var deleteOld = false   // 使用者是否勾選「刪除舊檔」
    var problem: String?    // 刪除前複查被擋下的原因

    var isPending: Bool {
        switch status {
        case .waiting, .failed: return true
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
    @Published var isRunning = false
    @Published var isBusy = false           // 正在重新驗證或刪除

    @Published var testOnly: Bool { didSet { save(testOnly, "testOnly") } }
    // 圖片
    @Published var format: ImageFormat { didSet { save(format.rawValue, "format") } }
    @Published var sizeMode: ImageSizeMode { didSet { save(sizeMode.rawValue, "sizeMode") } }
    @Published var sizeInput: String { didSet { save(sizeInput, "sizeInput") } }
    @Published var quality: Double { didSet { save(quality, "quality") } }
    @Published var compressLiveMovie: Bool { didSet { save(compressLiveMovie, "liveMovie") } }
    // 影片
    @Published var size: SizeOption { didSet { save(size.rawValue, "size") } }
    @Published var codec: CodecOption { didSet { save(codec.rawValue, "codec") } }
    @Published var speed: SpeedOption { didSet { save(speed.rawValue, "speed") } }
    @Published var crf: Double { didSet { save(crf, "crf") } }

    static let formats: [ImageFormat] = [.same, .heic, .jpeg]   // 只提供能保留景深與 HDR 的格式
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
        format = LibraryModel.formats.contains(savedFormat) ? savedFormat : .same
        sizeMode = ImageSizeMode(rawValue: d.string(forKey: prefix + "sizeMode") ?? "") ?? .original
        sizeInput = d.string(forKey: prefix + "sizeInput") ?? "2048"
        quality = d.object(forKey: prefix + "quality") as? Double ?? 75
        compressLiveMovie = d.object(forKey: prefix + "liveMovie") as? Bool ?? true
        size = SizeOption(rawValue: d.object(forKey: prefix + "size") as? Int ?? 0) ?? .original
        codec = CodecOption(rawValue: d.string(forKey: prefix + "codec") ?? "") ?? .same
        speed = SpeedOption(rawValue: d.string(forKey: prefix + "speed") ?? "") ?? .small
        crf = d.object(forKey: prefix + "crf") as? Double ?? 28
    }

    private func save(_ value: Any, _ key: String) { UserDefaults.standard.set(value, forKey: prefix + key) }

    var unit: String { isVideo ? "支" : "張" }
    var isLocked: Bool { isRunning || isBusy }
    var sizeValue: Double? {
        if sizeMode == .original { return 100 }
        guard let value = Double(sizeInput.trimmingCharacters(in: .whitespaces)), value >= 1, value <= 100_000 else { return nil }
        return sizeMode == .percent && value > 100 ? nil : value
    }
    var toolsMissing: [String] { isVideo || compressLiveMovie ? Tools.missing : [] }
    var pendingCount: Int { items.filter { $0.isPending }.count }
    var canStart: Bool {
        !isLocked && pendingCount > 0 && (isVideo ? toolsMissing.isEmpty : sizeValue != nil)
    }
    var toDelete: [LibraryItem] { items.filter { $0.canDeleteOld && $0.deleteOld } }

    // MARK: 清單

    func add(_ assets: [PHAsset]) {
        let known = Set(items.map { $0.id })
        for asset in assets where !known.contains(asset.localIdentifier) {
            let id = asset.localIdentifier
            items.append(LibraryItem(id: id, asset: asset, name: "讀取中…"))
            loader.async {
                let resources = PHAssetResource.assetResources(for: asset)
                let name = resources.first { $0.type == .photo || $0.type == .video }?.originalFilename ?? "未命名"
                let reason = LibraryRules.skipReason(asset, resources)
                DispatchQueue.main.async {
                    self.change(id) { item in
                        item.name = name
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
            return .video(ConvertSettings(speed: speed, targetBytes: nil, skipIfLarger: true, size: size, codec: codec,
                                          crf: Int(crf), outputDir: temp, suffix: ""))
        }
        return .image(ImageSettings(format: format, sizeMode: sizeMode, sizeValue: value, quality: quality / 100,
                                    skipIfLarger: true, outputDir: temp, suffix: ""),
                      compressLiveMovie: compressLiveMovie && Tools.missing.isEmpty)
    }

    func start() {
        guard canStart, let value = sizeValue ?? (isVideo ? 100 : nil) else { return }
        let job = self.job(value)
        let queue = items.filter { $0.isPending }.map { $0.id }
        let runner = Runner()
        self.runner = runner
        isRunning = true
        for id in queue { change(id) { $0.status = .waiting } }
        Notifier.requestPermission()

        DispatchQueue.global(qos: .userInitiated).async {
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "照片圖庫壓縮")
            for id in queue {
                if runner.isCancelled { break }
                var status: LibraryItem.Status = .waiting
                autoreleasepool {
                    do {
                        let outcome = try LibraryPipeline.process(id, job: job, runner: runner) { stage, fraction in
                            DispatchQueue.main.async { self.change(id) { $0.status = .running(stage, fraction) } }
                        }
                        switch outcome {
                        case .written(let result): status = .written(result)
                        case .skipped(let reason): status = .skipped(reason)
                        }
                    } catch {
                        status = runner.isCancelled ? .waiting : .failed(error.localizedDescription)
                    }
                }
                let final = status
                DispatchQueue.main.async {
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
        var lines = ["壓縮後的新檔會留在圖庫，共省下 \(sizeText(saved))。",
                     "在「照片」裡加的標題、關鍵字、人物姓名不會轉到新檔，App 也無法檢查。",
                     "開啟 iCloud 照片時，其他裝置也會一起刪除。舊檔會先移到「最近刪除」，清除前仍佔用空間。"]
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

struct LibraryBrowser: View {
    @ObservedObject var model: LibraryModel
    let version: Int
    @State private var albums: [PHAssetCollection] = []
    @State private var albumID = ""
    @State private var showsHidden = false
    @State private var assets: PHFetchResult<PHAsset>?
    @State private var lastIndex: Int?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("相簿", selection: $albumID) {
                    Text("所有\(model.isVideo ? "影片" : "照片")").tag("")
                    ForEach(albums, id: \.localIdentifier) { Text($0.localizedTitle ?? "未命名").tag($0.localIdentifier) }
                }
                .frame(maxWidth: 260)
                Toggle("包含隱藏項目", isOn: $showsHidden)
                Spacer()
            }
            .padding(10)
            Divider()
            grid
            Divider()
            HStack {
                Text("已選 \(model.picked.count) \(model.unit)").foregroundColor(.secondary)
                Text("按住 Shift 可連續選取").font(.caption).foregroundColor(.secondary)
                Spacer()
                Button("取消選取") { model.picked = [] }.disabled(model.picked.isEmpty)
                if !model.items.isEmpty { Button("回到清單") { model.isBrowsing = false } }
                Button("加入清單") { addPicked() }.disabled(model.picked.isEmpty || model.isLocked)
            }
            .padding(10)
        }
        .onAppear(perform: reload)
        .onChange(of: albumID) { _ in model.picked = []; reload() }
        .onChange(of: showsHidden) { _ in model.picked = []; reload() }
        .onChange(of: version) { _ in reload() }
    }

    @ViewBuilder private var grid: some View {
        if let assets = assets, assets.count > 0 {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 6)], spacing: 6) {
                    ForEach(0..<assets.count, id: \.self) { index in
                        if index < assets.count { cell(assets.object(at: index), index).id(assets.object(at: index).localIdentifier) }
                    }
                }
                .padding(10)
            }
        } else {
            Text("這裡沒有\(model.isVideo ? "影片" : "照片")").foregroundColor(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func cell(_ asset: PHAsset, _ index: Int) -> some View {
        let selected = model.picked.contains(asset.localIdentifier)
        return Button { toggle(asset, index) } label: {
            AssetThumbnail(asset: asset, side: 104)
                .overlay(badge(asset).padding(4), alignment: .bottomLeading)
                .overlay(Image(systemName: "checkmark.circle.fill").foregroundColor(.accentColor)
                            .background(Circle().fill(Color.white)).padding(5).opacity(selected ? 1 : 0), alignment: .topTrailing)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.accentColor, lineWidth: selected ? 3 : 0))
        }
        .buttonStyle(PlainButtonStyle())
        .accessibilityLabel(Text((asset.creationDate.map { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short) } ?? "沒有日期")
                                    + (selected ? "，已選取" : "")))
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

    private func toggle(_ asset: PHAsset, _ index: Int) {
        let id = asset.localIdentifier
        if NSEvent.modifierFlags.contains(.shift), let last = lastIndex, let assets = assets, last < assets.count {
            for i in min(last, index)...max(last, index) { model.picked.insert(assets.object(at: i).localIdentifier) }
        } else if model.picked.contains(id) {
            model.picked.remove(id)
        } else {
            model.picked.insert(id)
        }
        lastIndex = index
    }

    private func reload() {
        let list = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        albums = (0..<list.count).map { list.object(at: $0) }
            .sorted { ($0.localizedTitle ?? "").localizedStandardCompare($1.localizedTitle ?? "") == .orderedAscending }
        let options = PHFetchOptions()
        options.includeHiddenAssets = showsHidden
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let type: PHAssetMediaType = model.isVideo ? .video : .image
        if let album = albums.first(where: { $0.localIdentifier == albumID }) {
            options.predicate = NSPredicate(format: "mediaType == %d", type.rawValue)
            assets = PHAsset.fetchAssets(in: album, options: options)
        } else {
            assets = PHAsset.fetchAssets(with: type, options: options)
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
        return parts.joined(separator: "　")
    }

    var body: some View {
        VStack(spacing: 0) {
            List(model.items) { item in LibraryRow(model: model, item: item) }
            Divider()
            HStack {
                Text(footerText).foregroundColor(.secondary)
                Spacer()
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
            AssetThumbnail(asset: item.asset, side: 72)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    icon
                    Text(item.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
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
                    if model.isVideo { videoSettings } else { imageSettings }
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
            Picker("", selection: $model.format) { ForEach(LibraryModel.formats) { Text($0.label).tag($0) } }.labelsHidden()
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
        section("畫質") {
            Slider(value: $model.quality, in: 30...100, step: 5)
            hint("\(Int(model.quality))，越高畫質越好、檔案越大")
        }
        Toggle("原況照片的短片也壓縮", isOn: $model.compressLiveMovie)
    }

    @ViewBuilder private var videoSettings: some View {
        section("尺寸") {
            Picker("", selection: $model.size) { ForEach(SizeOption.allCases) { Text($0.label).tag($0) } }.labelsHidden()
            hint("以短邊計算，較小的影片不會被放大")
        }
        section("編碼") {
            Picker("", selection: $model.codec) { ForEach(CodecOption.allCases) { Text($0.label).tag($0) } }.labelsHidden()
        }
        section("速度") {
            Picker("", selection: $model.speed) { ForEach(SpeedOption.allCases) { Text($0.label).tag($0) } }
                .labelsHidden().pickerStyle(SegmentedPickerStyle())
        }
        section("壓縮率") {
            Slider(value: $model.crf, in: 18...36, step: 1)
            hint("CRF \(Int(model.crf))，越低畫質越好、檔案越大")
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
