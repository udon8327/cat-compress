import SwiftUI
import AppKit
import UniformTypeIdentifiers
import UserNotifications
import AVFoundation

struct Item: Identifiable {
    enum Status {
        case waiting
        case running(Double)
        case done(ConvertResult)
        case skipped(String)
        case failed(String)
    }
    let id = UUID()
    let url: URL
    let bytes: Int64
    var info: VideoInfo?
    var thumbnail: CGImage?
    var status: Status = .waiting

    var isFinished: Bool {
        switch status {
        case .done, .skipped: return true
        default: return false
        }
    }
    var savedBytes: Int64 {
        if case .done(let result) = status { return result.oldBytes - result.newBytes }
        return 0
    }
}

final class Model: ObservableObject {
    @Published var items: [Item] = []
    @Published var size: SizeOption { didSet { UserDefaults.standard.set(size.rawValue, forKey: "size") } }
    @Published var codec: CodecOption { didSet { UserDefaults.standard.set(codec.rawValue, forKey: "codec") } }
    @Published var crf: Double { didSet { UserDefaults.standard.set(crf, forKey: "crf") } }
    @Published var speed: SpeedOption { didSet { UserDefaults.standard.set(speed.rawValue, forKey: "speed") } }
    @Published var rateMode: RateOption { didSet { UserDefaults.standard.set(rateMode.rawValue, forKey: "rateMode") } }
    @Published var targetText: String { didSet { UserDefaults.standard.set(targetText, forKey: "targetMB") } }
    @Published var skipIfLarger: Bool { didSet { UserDefaults.standard.set(skipIfLarger, forKey: "skipIfLarger") } }
    @Published var remaining: String?
    @Published var suffix: String { didSet { UserDefaults.standard.set(suffix, forKey: "suffix") } }
    @Published var outputDir: URL? { didSet { UserDefaults.standard.set(outputDir?.path, forKey: "outputDir") } }
    @Published var isRunning = false
    @Published var missingTools: [String] = Tools.missing

    private var runner: Runner?
    private let loader = DispatchQueue(label: "video-info", qos: .utility)

    init() {
        let d = UserDefaults.standard
        size = SizeOption(rawValue: d.object(forKey: "size") as? Int ?? 1080) ?? .p1080
        codec = CodecOption(rawValue: d.string(forKey: "codec") ?? "") ?? .same
        crf = d.object(forKey: "crf") as? Double ?? 28
        speed = SpeedOption(rawValue: d.string(forKey: "speed") ?? "") ?? .small
        rateMode = RateOption(rawValue: d.string(forKey: "rateMode") ?? "") ?? .quality
        targetText = d.string(forKey: "targetMB") ?? "25"
        skipIfLarger = d.object(forKey: "skipIfLarger") as? Bool ?? true
        suffix = d.string(forKey: "suffix") ?? "_min"
        if let path = d.string(forKey: "outputDir"), FileManager.default.fileExists(atPath: path) {
            outputDir = URL(fileURLWithPath: path)
        } else {
            outputDir = nil
        }
    }

    var pendingCount: Int { items.filter { !$0.isFinished }.count }
    var canStart: Bool { !isRunning && pendingCount > 0 && outputDir != nil && missingTools.isEmpty && targetIsValid }

    /// 以 1 MB = 1,000,000 位元組計算，跟 Finder 一致
    var targetBytes: Int64? {
        guard rateMode == .size, let mb = Double(targetText.trimmingCharacters(in: .whitespaces)),
              mb >= 0.1, mb <= 100_000 else { return nil }
        return Int64(mb * 1_000_000)
    }
    var targetIsValid: Bool { rateMode == .quality || targetBytes != nil }
    var savedBytes: Int64 { items.reduce(Int64(0)) { $0 + $1.savedBytes } }

    var cleanSuffix: String { cleanFileSuffix(suffix) }

    // MARK: 加入檔案

    @discardableResult
    func add(_ urls: [URL]) -> Int {
        let known = Set(items.map { $0.url.path })
        let fresh = collectFiles(urls, extensions: Converter.extensions).filter { !known.contains($0.path) }
        for url in fresh {
            let item = Item(url: url, bytes: Converter.fileSize(url))
            items.append(item)
            loadInfo(item)
        }
        return fresh.count
    }

    /// 在背景讀取尺寸與編碼
    private func loadInfo(_ item: Item) {
        guard missingTools.isEmpty else { return }
        loader.async {
            guard let info = try? VideoInfo.read(item.url, Runner()) else { return }
            let picture = videoThumbnail(item.url)
            DispatchQueue.main.async {
                guard let index = self.items.firstIndex(where: { $0.id == item.id }) else { return }
                self.items[index].info = info
                self.items[index].thumbnail = picture
            }
        }
    }

    func recheckTools() {
        missingTools = Tools.missing
        for item in items where item.info == nil { loadInfo(item) }
    }

    func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        if panel.runModal() == .OK { add(panel.urls) }
    }

    func pickOutput() { if let url = chooseFolder() { outputDir = url } }

    func remove(_ id: UUID) { items.removeAll { $0.id == id } }

    /// 把已完成的項目改回等待中，可以用新設定再轉一次（已輸出的檔案不會刪除）
    func reset(_ id: UUID) {
        guard !isRunning else { return }
        update(id, .waiting)
    }

    func resetAll() {
        guard !isRunning else { return }
        for item in items where item.isFinished { update(item.id, .waiting) }
    }

    // MARK: 轉檔

    func start() {
        guard canStart, let dir = outputDir else { return }
        let settings = ConvertSettings(speed: speed, targetBytes: targetBytes, skipIfLarger: skipIfLarger,
                                       size: size, codec: codec, crf: Int(crf), outputDir: dir,
                                       suffix: cleanSuffix)
        let queue = items.filter { !$0.isFinished }
        let runner = Runner()
        self.runner = runner
        isRunning = true
        remaining = nil
        for item in queue { update(item.id, .waiting) }
        Notifier.requestPermission()
        let totalBytes = queue.reduce(Int64(0)) { $0 + $1.bytes }

        DispatchQueue.global(qos: .userInitiated).async {
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "影片轉檔")
            let started = Date()
            var skippedTime = 0.0       // 直接略過的影片不列入速度估算
            var encodedBytes = 0.0
            var handledBytes = 0.0
            for item in queue {
                if runner.isCancelled { break }
                self.post(item.id, .running(0))
                let itemStarted = Date()
                var encoded = false
                do {
                    let before = encodedBytes, handled = handledBytes, idle = skippedTime
                    let outcome = try Converter.convert(item.url, settings: settings, runner: runner) { fraction in
                        self.post(item.id, .running(fraction))
                        let current = Double(item.bytes) * fraction
                        self.postRemaining(done: before + current,
                                           left: Double(totalBytes) - handled - current,
                                           elapsed: Date().timeIntervalSince(started) - idle)
                    }
                    switch outcome {
                    case .converted(let result):
                        encoded = true
                        self.post(item.id, .done(result))
                    case .skipped(let reason): self.post(item.id, .skipped(reason))
                    }
                } catch {
                    self.post(item.id, runner.isCancelled ? .waiting : .failed(error.localizedDescription))
                }
                handledBytes += Double(item.bytes)
                if encoded {
                    encodedBytes += Double(item.bytes)
                } else {
                    skippedTime += Date().timeIntervalSince(itemStarted)
                }
            }
            ProcessInfo.processInfo.endActivity(activity)
            DispatchQueue.main.async {
                self.isRunning = false
                self.runner = nil
                self.remaining = nil
                if !runner.isCancelled {
                    NSSound(named: "Glass")?.play()
                    self.notifyFinished(Set(queue.map { $0.id }))
                }
            }
        }
    }

    func cancel() { runner?.cancel() }

    private func post(_ id: UUID, _ status: Item.Status) {
        DispatchQueue.main.async { self.update(id, status) }
    }

    private func postRemaining(done: Double, left: Double, elapsed: Double) {
        guard done > 0, elapsed > 3 else { return }
        let text = durationText(max(left, 0) / done * elapsed)
        DispatchQueue.main.async { if self.isRunning { self.remaining = text } }
    }

    private func notifyFinished(_ ids: Set<UUID>) {
        var done = 0, skipped = 0, failed = 0, warned = 0
        var saved: Int64 = 0
        for item in items where ids.contains(item.id) {
            switch item.status {
            case .done(let result):
                done += 1
                saved += item.savedBytes
                if result.checks.contains(where: { $0.state == .lost }) { warned += 1 }
            case .skipped: skipped += 1
            case .failed: failed += 1
            default: break
            }
        }
        var parts = ["完成 \(done) 支"]
        if saved > 0 { parts.append("省下 \(sizeText(saved))") }
        if skipped > 0 { parts.append("略過 \(skipped) 支") }
        if failed > 0 { parts.append("失敗 \(failed) 支") }
        if warned > 0 { parts.append("\(warned) 支有資訊未保留") }
        Notifier.send(title: "影片轉檔完成", body: parts.joined(separator: "，"))
    }

    private func update(_ id: UUID, _ status: Item.Status) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].status = status
    }
}

// MARK: - 共用工具

/// 展開資料夾，挑出指定副檔名的檔案並依名稱排序
func collectFiles(_ urls: [URL], extensions: Set<String>) -> [URL] {
    var found: [URL] = []
    for url in urls {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
        if isDir.boolValue {
            let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil,
                                                        options: [.skipsHiddenFiles, .skipsPackageDescendants])
            while let file = walker?.nextObject() as? URL { found.append(file) }
        } else {
            found.append(url)
        }
    }
    return found
        .filter { extensions.contains($0.pathExtension.lowercased()) }
        .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
}

/// 去掉不能用在檔名裡的字元
func cleanFileSuffix(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "/", with: "-")
        .replacingOccurrences(of: ":", with: "-")
}

func chooseFolder() -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.prompt = "選擇"
    return panel.runModal() == .OK ? panel.url : nil
}

func sizeText(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

func durationText(_ seconds: Double) -> String {
    let s = Int(seconds.rounded())
    if s < 60 { return "約 \(max(s, 1)) 秒" }
    if s < 3600 { return "約 \((s + 30) / 60) 分鐘" }
    return "約 \(s / 3600) 小時 \(s % 3600 / 60) 分鐘"
}

enum Notifier {
    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
    }
    static func send(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil), withCompletionHandler: nil)
    }
}

func videoThumbnail(_ url: URL) -> CGImage? {
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 240, height: 240)
    return try? generator.copyCGImage(at: .zero, actualTime: nil)
}

func clockText(_ seconds: Double) -> String {
    let s = Int(seconds.rounded())
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
                     : String(format: "%d:%02d", s / 60, s % 60)
}

// MARK: - 新舊比較

struct CompareRow: Identifiable {
    enum Trend { case smaller, same, larger, changed }
    let id = UUID()
    let name: String
    let old: String
    let new: String
    let difference: String
    let trend: Trend

    static func text(_ name: String, _ old: String, _ new: String) -> CompareRow {
        CompareRow(name: name, old: old, new: new, difference: old == new ? "相同" : "已更換",
                   trend: old == new ? .same : .changed)
    }

    static func size(_ old: PixelSize, _ new: PixelSize) -> CompareRow {
        number("尺寸", old.text, new.text, Double(old.width * old.height), Double(new.width * new.height), unit: "像素 ")
    }

    static func bytes(_ old: Int64, _ new: Int64) -> CompareRow {
        number("容量", sizeText(old), sizeText(new), Double(old), Double(new), unit: "")
    }

    private static func number(_ name: String, _ old: String, _ new: String,
                               _ a: Double, _ b: Double, unit: String) -> CompareRow {
        let percent = a > 0 ? (b / a - 1) * 100 : 0
        if abs(percent) < 0.5 {
            return CompareRow(name: name, old: old, new: new, difference: "相同", trend: .same)
        }
        return CompareRow(name: name, old: old, new: new, difference: unit + String(format: "%+.0f%%", percent),
                          trend: percent < 0 ? .smaller : .larger)
    }
}

/// 每個項目一欄，平均分配整列寬度：上面是名稱與差異，下面是「原檔 → 新檔」
struct CompareTable: View {
    let rows: [CompareRow]

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(row.name).foregroundColor(.secondary)
                        Text(row.difference).fontWeight(.semibold).foregroundColor(color(row.trend))
                    }
                    .font(Font.caption.monospacedDigit())
                    Text(row.old == row.new ? row.old : "\(row.old) → \(row.new)")
                        .font(Font.callout.monospacedDigit())
                }
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 2)
    }

    private func color(_ trend: CompareRow.Trend) -> Color {
        switch trend {
        case .smaller: return .green
        case .larger: return .orange
        case .same: return .secondary
        case .changed: return .primary
        }
    }
}

// MARK: - 畫面

enum AppTab: String, CaseIterable, Identifiable {
    case video, image
    var id: String { rawValue }
    var label: String { self == .video ? "影片" : "圖片" }
    var symbol: String { self == .video ? "film" : "photo" }
}

enum AppMode: String, CaseIterable, Identifiable {
    case files, library
    var id: String { rawValue }
    var label: String { self == .files ? "檔案壓縮" : "照片圖庫" }
}

final class AppState: ObservableObject {
    @Published var mode: AppMode { didSet { UserDefaults.standard.set(mode.rawValue, forKey: "mode") } }
    @Published var libraryTab: AppTab { didSet { UserDefaults.standard.set(libraryTab.rawValue, forKey: "library.tab") } }
    @Published var tab: AppTab { didSet { UserDefaults.standard.set(tab.rawValue, forKey: "tab") } }
    @Published var isDropTarget = false
    let videos = Model()
    let images = ImageModel()
    let libraryVideos = LibraryModel(isVideo: true)
    let libraryImages = LibraryModel(isVideo: false)

    init() {
        let d = UserDefaults.standard
        mode = AppMode(rawValue: d.string(forKey: "mode") ?? "") ?? .files
        tab = AppTab(rawValue: d.string(forKey: "tab") ?? "") ?? .video
        libraryTab = AppTab(rawValue: d.string(forKey: "library.tab") ?? "") ?? .image
    }

    /// 目前模式的分頁；兩個模式各自記住
    var currentTab: AppTab {
        get { mode == .files ? tab : libraryTab }
        set { if mode == .files { tab = newValue } else { libraryTab = newValue } }
    }

    /// 等所有拖入的檔案都讀到路徑後，再一次加入目前的分頁
    func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard mode == .files else { return false }
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []
        for provider in providers where provider.canLoadObject(ofClass: URL.self) {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url = url { lock.lock(); urls.append(url); lock.unlock() }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let added = self.tab == .video ? self.videos.add(urls) : self.images.add(urls)
            if added > 0 { return }
            let other: AppTab = self.tab == .video ? .image : .video
            let alert = NSAlert()
            alert.messageText = "沒有可以加入的\(self.tab.label)"
            alert.informativeText = "檔案可能已經在清單裡。如果是\(other.label)，請先切換到「\(other.label)」分頁。"
            alert.runModal()
        }
        return true
    }
}

struct RootView: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $state.mode) {
                ForEach(AppMode.allCases) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(SegmentedPickerStyle())
            .frame(maxWidth: 320)
            .padding(.top, 10)
            HStack(spacing: 10) {
                ForEach(AppTab.allCases) { tab in tabButton(tab) }
            }
            .padding(10)
            Divider()
            Group {
                if state.mode == .library {
                    LibraryTab(model: state.libraryTab == .video ? state.libraryVideos : state.libraryImages)
                        .id(state.libraryTab)
                } else if state.tab == .video {
                    VideosTab(model: state.videos)
                } else {
                    ImagesTab(model: state.images)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(4)
                    .opacity(state.isDropTarget && state.mode == .files ? 1 : 0)
                    .allowsHitTesting(false)
            )
        }
        .frame(minWidth: 880, minHeight: 700)
        .onDrop(of: [UTType.fileURL], isTargeted: $state.isDropTarget) { state.handleDrop($0) }
    }

    private func tabButton(_ tab: AppTab) -> some View {
        let selected = state.currentTab == tab
        return Button { state.currentTab = tab } label: {
            HStack(spacing: 8) {
                Image(systemName: tab.symbol)
                Text(tab.label)
            }
            .font(.title3)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .foregroundColor(selected ? .white : .primary)
            .background(RoundedRectangle(cornerRadius: 8)
                            .fill(selected ? Color.accentColor : Color.secondary.opacity(0.15)))
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }
}

struct VideosTab: View {
    @ObservedObject var model: Model

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if model.items.isEmpty { emptyState } else { fileList }
            }
            .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            SettingsPanel(model: model).frame(width: 270)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "film.stack").font(.system(size: 46)).foregroundColor(.secondary)
            Text("把影片或資料夾拖進來").font(.title3)
            Text("從「照片」App 請先用「檔案 → 輸出 → 輸出未修改的原始檔」")
                .font(.caption).foregroundColor(.secondary)
            Button("選擇檔案…") { model.pickFiles() }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footerText: String {
        var parts = ["共 \(model.items.count) 支"]
        if model.savedBytes > 0 { parts.append("已省下 \(sizeText(model.savedBytes))") }
        if model.isRunning { parts.append(model.remaining.map { "剩餘\($0)" } ?? "估算剩餘時間中…") }
        return parts.joined(separator: "　")
    }

    private var fileList: some View {
        VStack(spacing: 0) {
            List(model.items) { item in
                ItemRow(item: item, locked: model.isRunning,
                        onReset: { model.reset(item.id) },
                        onRemove: { model.remove(item.id) })
            }
            Divider()
            HStack {
                Text(footerText).foregroundColor(.secondary)
                Spacer()
                Button("全部重設") { model.resetAll() }
                    .disabled(!model.items.contains { $0.isFinished })
                    .help("把已完成的影片改回未轉檔")
                Button("加入…") { model.pickFiles() }
                Button("清空") { model.items.removeAll() }
            }
            .disabled(model.isRunning)
            .padding(10)
        }
    }
}

struct Thumbnail: View {
    let image: CGImage?
    let symbol: String
    var turns = 0

    var body: some View {
        Group {
            if let image = image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .cornerRadius(4)
                    .rotationEffect(.degrees(Double(turns) * 90))
            } else {
                Image(systemName: symbol).font(.title2).foregroundColor(.secondary)
            }
        }
        .frame(width: 72, height: 72)
    }
}

struct ItemRow: View {
    let item: Item
    let locked: Bool
    let onReset: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Thumbnail(image: item.thumbnail, symbol: "film")
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    icon
                    Text(item.url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    trailing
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
        case .done(let result):
            if result.checks.contains(where: { $0.state == .lost }) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
            }
        case .skipped: Image(systemName: "minus.circle.fill").foregroundColor(.secondary)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundColor(.red)
        }
    }

    @ViewBuilder private var detail: some View {
        switch item.status {
        case .waiting:
            Text(sourceLine).font(.caption).foregroundColor(.secondary)
        case .running(let fraction):
            HStack(alignment: .bottom) {
                CatProgressBar(fraction: fraction)
                Text("\(Int(fraction * 100))%").font(Font.caption.monospacedDigit()).foregroundColor(.secondary)
            }
        case .done(let result):
            CompareTable(rows: [
                .size(result.oldSize, result.newSize),
                .text("編碼", result.oldCodec, result.newCodec),
                .bytes(result.oldBytes, result.newBytes)
            ])
            HStack(spacing: 10) {
                ForEach(result.checks) { CheckLabel(check: $0) }
            }
            if let note = result.note { Text(note).font(.caption).foregroundColor(.orange) }
        case .skipped(let reason):
            Text("\(sourceLine)\n\(reason)").font(.caption).foregroundColor(.secondary)
        case .failed(let message):
            Text(message).font(.caption).foregroundColor(.red).lineLimit(3).help(message)
        }
    }

    @ViewBuilder private var trailing: some View {
        if case .done(let result) = item.status {
            Button { NSWorkspace.shared.activateFileViewerSelecting([result.output]) } label: {
                Image(systemName: "magnifyingglass")
            }
            .buttonStyle(BorderlessButtonStyle()).help("在 Finder 中顯示")
        }
        if !locked && item.isFinished {
            Button(action: onReset) { Image(systemName: "arrow.counterclockwise") }
                .buttonStyle(BorderlessButtonStyle()).help("重設為未轉檔，可用新設定再轉一次")
        }
        if !locked {
            Button(action: onRemove) { Image(systemName: "xmark") }
                .buttonStyle(BorderlessButtonStyle()).help("從清單移除（不會刪除檔案）")
        }
    }

    /// 例如「1440×1920　HEVC HDR　30 fps　0:23　28.8 MB」
    private var sourceLine: String {
        guard let info = item.info else { return sizeText(item.bytes) }
        return [info.displaySize.text, info.codecName, "\(Int(info.fps.rounded())) fps",
                clockText(info.duration), sizeText(item.bytes)].joined(separator: "　")
    }
}

struct CheckLabel: View {
    let check: Check
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).foregroundColor(color)
            Text(check.state == .lost ? "\(check.name)未保留" : check.name)
                .foregroundColor(check.state == .absent ? .secondary : .primary)
        }
        .font(.caption)
        .help(check.detail)
    }
    private var symbol: String {
        switch check.state {
        case .kept: return "checkmark"
        case .absent: return "minus"
        case .lost: return "exclamationmark.triangle.fill"
        }
    }
    private var color: Color {
        switch check.state {
        case .kept: return .green
        case .absent: return .secondary
        case .lost: return .orange
        }
    }
}

/// 影片的壓縮率；往右畫質越好，跟圖片的畫質滑桿方向一致
struct CRFSlider: View {
    @Binding var crf: Double
    private static let range = 18.0...36.0

    private var label: String {
        switch Int(crf) {
        case ..<23: return "畫質優先"
        case 23..<27: return "高畫質"
        case 27..<30: return "平衡"
        case 30..<33: return "檔案較小"
        default: return "檔案最小"
        }
    }

    var body: some View {
        let sum = CRFSlider.range.lowerBound + CRFSlider.range.upperBound
        return QualitySlider(value: Binding(get: { sum - crf }, set: { crf = sum - $0 }), range: CRFSlider.range, step: 1,
                             label: "\(label)（CRF \(Int(crf))）")
    }
}

struct QualitySlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let label: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Slider(value: $value, in: range, step: step)
            HStack {
                Text("檔案小")
                Spacer()
                Text(label)
                Spacer()
                Text("畫質好")
            }
            .font(.caption)
            .foregroundColor(.secondary)
        }
    }
}

struct SettingsPanel: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                section("輸出目錄") {
                    HStack {
                        Text(model.outputDir?.lastPathComponent ?? "尚未選擇")
                            .foregroundColor(model.outputDir == nil ? .orange : .primary)
                            .lineLimit(1).truncationMode(.middle)
                            .help(model.outputDir?.path ?? "")
                        Spacer()
                        Button("選擇…") { model.pickOutput() }
                    }
                }
                section("檔名結尾") {
                    TextField("不加", text: $model.suffix)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                    hint("例如 IMG_2108\(model.cleanSuffix).mov")
                }
                section("編碼") {
                    Picker("", selection: $model.codec) {
                        ForEach(CodecOption.allCases) { Text($0.label).tag($0) }
                    }.labelsHidden()
                }
                section("尺寸（等比例）") {
                    Picker("", selection: $model.size) {
                        ForEach(SizeOption.allCases) { Text($0.label).tag($0) }
                    }.labelsHidden()
                    hint("以短邊計算，較小的影片不會被放大")
                }
                section("壓縮方式") {
                    Picker("", selection: $model.rateMode) {
                        ForEach(RateOption.allCases) { Text($0.label).tag($0) }
                    }.labelsHidden().pickerStyle(SegmentedPickerStyle())
                    if model.rateMode == .quality { qualityControl } else { targetControl }
                }
                section("速度") {
                    Picker("", selection: $model.speed) {
                        ForEach(SpeedOption.allCases) { Text($0.label).tag($0) }
                    }.labelsHidden().pickerStyle(SegmentedPickerStyle())
                    hint(model.speed == .small ? "檔案最小，但比較慢" : "用 Mac 的硬體編碼，同畫質下檔案較大")
                }
                Toggle("容量沒有變小就不輸出", isOn: $model.skipIfLarger)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .disabled(model.isRunning)
            }
            if !model.missingTools.isEmpty { missingTools }
            actionButton
        }
        .padding(16)
    }

    private var qualityControl: some View { CRFSlider(crf: $model.crf) }

    private var targetControl: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("每支不超過")
                TextField("25", text: $model.targetText)
                    .textFieldStyle(RoundedBorderTextFieldStyle()).frame(width: 64)
                Text("MB")
            }
            if model.targetIsValid {
                hint("太小會變糊，可以搭配較小的尺寸")
            } else {
                Text("請輸入 0.1 以上的數字").font(.caption).foregroundColor(.red)
            }
        }
    }

    @ViewBuilder private var actionButton: some View {
        if model.isRunning {
            Button { model.cancel() } label: { Text("停止").frame(maxWidth: .infinity) }
                .controlSize(.large)
        } else {
            Button { model.start() } label: {
                Text(model.pendingCount > 0 ? "開始轉檔（\(model.pendingCount)）" : "開始轉檔").frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(!model.canStart)
        }
    }

    private var missingTools: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("缺少 \(model.missingTools.joined(separator: "、"))").foregroundColor(.orange)
            Text("brew install ffmpeg exiftool").font(.system(.caption, design: .monospaced))
            Button("重新檢查") { model.recheckTools() }
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.caption).foregroundColor(.secondary)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let state = AppState()
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        try? FileManager.default.removeItem(at: LibraryPipeline.tempRoot)   // 上次異常結束留下的暫存檔
    }
    /// app 在前景時也顯示通知
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        state.videos.cancel()
        state.images.cancel()
        state.libraryVideos.cancel()
        state.libraryImages.cancel()
    }
}

@main
struct CatCompressApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        WindowGroup("貓咪壓縮機") {
            RootView(state: delegate.state)
        }
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}
