import SwiftUI
import AppKit

struct ImageItem: Identifiable {
    enum Status {
        case waiting
        case running
        case done(ImageResult)
        case skipped(String)
        case failed(String)
    }
    let id = UUID()
    let url: URL
    let bytes: Int64
    var size: PixelSize?
    var format = ""
    var thumbnail: CGImage?
    var turns = 0               // 順時針轉幾個 90 度（0～3）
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

final class CancelFlag {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

final class ImageModel: ObservableObject {
    @Published var items: [ImageItem] = []
    @Published var format: ImageFormat { didSet { save(format.rawValue, "format") } }
    @Published var sizeMode: ImageSizeMode { didSet { save(sizeMode.rawValue, "sizeMode") } }
    @Published var pixelText: String { didSet { save(pixelText, "pixels") } }
    @Published var percentText: String { didSet { save(percentText, "percent") } }
    @Published var quality: Double { didSet { save(quality, "quality") } }
    @Published var skipIfLarger: Bool { didSet { save(skipIfLarger, "skipIfLarger") } }
    @Published var suffix: String { didSet { save(suffix, "suffix") } }
    @Published var outputDir: URL? { didSet { save(outputDir?.path, "outputDir") } }
    @Published var isRunning = false
    @Published var progress = 0.0        // 這一批的整體進度

    private var flag: CancelFlag?
    private let loader = DispatchQueue(label: "thumbnails", qos: .utility)

    init() {
        let d = UserDefaults.standard
        let savedFormat = ImageFormat(rawValue: d.string(forKey: "image.format") ?? "") ?? .same
        format = ImageFormat.choices.contains(savedFormat) ? savedFormat : .same
        sizeMode = ImageSizeMode(rawValue: d.string(forKey: "image.sizeMode") ?? "") ?? .original
        pixelText = d.string(forKey: "image.pixels") ?? "2048"
        percentText = d.string(forKey: "image.percent") ?? "50"
        quality = d.object(forKey: "image.quality") as? Double ?? 75
        skipIfLarger = d.object(forKey: "image.skipIfLarger") as? Bool ?? true
        suffix = d.string(forKey: "image.suffix") ?? "_min"
        if let path = d.string(forKey: "image.outputDir"), FileManager.default.fileExists(atPath: path) {
            outputDir = URL(fileURLWithPath: path)
        } else {
            outputDir = nil
        }
    }

    private func save(_ value: Any?, _ key: String) { UserDefaults.standard.set(value, forKey: "image." + key) }

    var sizeValue: Double? {
        if sizeMode == .original { return 100 }
        let text = sizeMode == .percent ? percentText : pixelText
        guard let value = Double(text.trimmingCharacters(in: .whitespaces)), value >= 1 else { return nil }
        if sizeMode == .percent && value > 100 { return nil }
        return value
    }
    var pendingCount: Int { items.filter { !$0.isFinished }.count }
    var canStart: Bool { !isRunning && pendingCount > 0 && outputDir != nil && sizeValue != nil }
    var savedBytes: Int64 { items.reduce(Int64(0)) { $0 + $1.savedBytes } }

    /// 目前設定下，這張圖會輸出的尺寸
    func targetSize(_ item: ImageItem) -> PixelSize? {
        guard let size = item.size, let value = sizeValue else { return nil }
        return (item.turns % 2 == 0 ? size : size.swapped).scaled(sizeMode, value)
    }

    @discardableResult
    func add(_ urls: [URL]) -> Int {
        let known = Set(items.map { $0.url.path })
        let fresh = collectFiles(urls, extensions: ImageConverter.extensions).filter { !known.contains($0.path) }
        for url in fresh {
            let item = ImageItem(url: url, bytes: Converter.fileSize(url))
            items.append(item)
            loader.async {
                autoreleasepool {
                    guard let info = try? ImageInfo(url) else { return }
                    let size = info.displaySize
                    let format = info.formatName
                    let picture = info.thumbnail(160)
                    DispatchQueue.main.async {
                        self.change(item.id) { (target: inout ImageItem) in
                            target.size = size
                            target.format = format
                            target.thumbnail = picture
                        }
                    }
                }
            }
        }
        return fresh.count
    }

    private func change(_ id: UUID, _ edit: (inout ImageItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        edit(&items[index])
    }

    func remove(_ id: UUID) { items.removeAll { $0.id == id } }

    func rotate(_ id: UUID, by turns: Int) {
        guard !isRunning else { return }
        change(id) { (item: inout ImageItem) in
            item.turns = (item.turns + turns + 4) % 4
            item.status = .waiting
        }
    }

    func rotateAll(by turns: Int) { for item in items { rotate(item.id, by: turns) } }

    func reset(_ id: UUID) {
        guard !isRunning else { return }
        change(id) { (item: inout ImageItem) in item.status = .waiting }
    }

    func resetAll() { for item in items where item.isFinished { reset(item.id) } }

    func start() {
        guard canStart, let dir = outputDir, let value = sizeValue else { return }
        let settings = ImageSettings(format: format, sizeMode: sizeMode, sizeValue: value, quality: quality / 100,
                                     skipIfLarger: skipIfLarger, outputDir: dir, suffix: cleanFileSuffix(suffix))
        let queue = items.filter { !$0.isFinished }
        let flag = CancelFlag()
        self.flag = flag
        isRunning = true
        progress = 0
        Notifier.requestPermission()

        DispatchQueue.global(qos: .userInitiated).async {
            for (index, item) in queue.enumerated() {
                if flag.isSet { break }
                self.post(item.id, .running)
                autoreleasepool {
                    do {
                        switch try ImageConverter.convert(item.url, turns: item.turns, settings: settings) {
                        case .converted(let result): self.post(item.id, .done(result))
                        case .skipped(let reason): self.post(item.id, .skipped(reason))
                        }
                    } catch {
                        self.post(item.id, .failed(error.localizedDescription))
                    }
                }
                let finished = Double(index + 1) / Double(queue.count)
                DispatchQueue.main.async { self.progress = finished }
            }
            DispatchQueue.main.async {
                self.isRunning = false
                self.flag = nil
                if !flag.isSet {
                    NSSound(named: "Glass")?.play()
                    self.notifyFinished(Set(queue.map { $0.id }))
                }
            }
        }
    }

    func cancel() { flag?.set() }

    private func post(_ id: UUID, _ status: ImageItem.Status) {
        DispatchQueue.main.async {
            self.change(id) { (item: inout ImageItem) in item.status = status }
        }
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
        var parts = ["完成 \(done) 張"]
        if saved > 0 { parts.append("省下 \(sizeText(saved))") }
        if skipped > 0 { parts.append("略過 \(skipped) 張") }
        if failed > 0 { parts.append("失敗 \(failed) 張") }
        if warned > 0 { parts.append("\(warned) 張有資訊未保留") }
        Notifier.send(title: "圖片轉檔完成", body: parts.joined(separator: "，"))
    }
}

// MARK: - 畫面

struct ImagesTab: View {
    @ObservedObject var model: ImageModel

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if model.items.isEmpty { emptyState } else { list }
            }
            .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            ImageSettingsPanel(model: model).frame(width: 270)
        }
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        if panel.runModal() == .OK { model.add(panel.urls) }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle").font(.system(size: 46)).foregroundColor(.secondary)
            Text("把圖片或資料夾拖進來").font(.title3)
            Text("從「照片」App 請先用「檔案 → 輸出 → 輸出未修改的原始檔」")
                .font(.caption).foregroundColor(.secondary)
            Button("選擇檔案…") { pick() }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footerText: String {
        var parts = ["共 \(model.items.count) 張"]
        if model.savedBytes > 0 { parts.append("已省下 \(sizeText(model.savedBytes))") }
        if model.isRunning { parts.append("還有 \(model.pendingCount) 張") }
        return parts.joined(separator: "　")
    }

    private var list: some View {
        VStack(spacing: 0) {
            List(model.items) { item in
                ImageRow(item: item, target: model.targetSize(item), locked: model.isRunning,
                         onRotate: { model.rotate(item.id, by: $0) },
                         onReset: { model.reset(item.id) },
                         onRemove: { model.remove(item.id) })
            }
            Divider()
            if model.isRunning {
                HStack(alignment: .bottom) {
                    CatProgressBar(fraction: model.progress)
                    Text("\(Int(model.progress * 100))%").font(Font.caption.monospacedDigit()).foregroundColor(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.top, 8)
            }
            HStack {
                Text(footerText).foregroundColor(.secondary)
                Spacer()
                Button("全部重設") { model.resetAll() }
                    .disabled(!model.items.contains { $0.isFinished })
                Button("加入…") { pick() }
                Button("清空") { model.items.removeAll() }
            }
            .disabled(model.isRunning)
            .padding(10)
        }
    }
}

struct ImageRow: View {
    let item: ImageItem
    let target: PixelSize?
    let locked: Bool
    let onRotate: (Int) -> Void
    let onReset: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Thumbnail(image: item.thumbnail, symbol: "photo", turns: item.turns)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    icon
                    Text(item.url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    buttons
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

    @ViewBuilder private var buttons: some View {
        if !locked {
            iconButton("rotate.left", "向左轉") { onRotate(3) }
            iconButton("rotate.right", "向右轉") { onRotate(1) }
        }
        if case .done(let result) = item.status {
            iconButton("magnifyingglass", "在 Finder 中顯示") {
                NSWorkspace.shared.activateFileViewerSelecting([result.output])
            }
        }
        if !locked && item.isFinished {
            iconButton("arrow.counterclockwise", "重設為未轉檔，可用新設定再轉一次", action: onReset)
        }
        if !locked { iconButton("xmark", "從清單移除（不會刪除檔案）", action: onRemove) }
    }

    private func iconButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(BorderlessButtonStyle()).help(help)
    }

    private var sizeLine: String {
        guard let size = item.size else { return sizeText(item.bytes) }
        guard let target = target, target != size else { return "\(size.text)　\(item.format)　\(sizeText(item.bytes))" }
        return "\(size.text) → \(target.text)　\(item.format)　\(sizeText(item.bytes))"
    }

    @ViewBuilder private var detail: some View {
        switch item.status {
        case .waiting:
            Text(sizeLine).font(.caption).foregroundColor(.secondary)
        case .running:
            Text("轉檔中…").font(.caption).foregroundColor(.accentColor)
        case .done(let result):
            CompareTable(rows: [
                .size(result.oldSize, result.newSize),
                .text("格式", result.oldFormat, result.newFormat),
                .bytes(result.oldBytes, result.newBytes)
            ])
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6, alignment: .leading)],
                      alignment: .leading, spacing: 3) {
                ForEach(result.checks) { CheckLabel(check: $0) }
            }
            if let note = result.note { Text(note).font(.caption).foregroundColor(.orange) }
        case .skipped(let reason):
            Text("\(sizeLine)\n\(reason)").font(.caption).foregroundColor(.secondary)
        case .failed(let message):
            Text(message).font(.caption).foregroundColor(.red).lineLimit(3).help(message)
        }
    }

}

struct ImageSettingsPanel: View {
    @ObservedObject var model: ImageModel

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
                            Button("選擇…") { if let url = chooseFolder() { model.outputDir = url } }
                        }
                    }
                    section("檔名結尾") {
                        TextField("不加", text: $model.suffix)
                            .textFieldStyle(RoundedBorderTextFieldStyle())
                        hint("例如 IMG_2108\(cleanFileSuffix(model.suffix)).\(model.format.fileExtension)")
                    }
                    section("格式") {
                        Picker("", selection: $model.format) {
                            ForEach(ImageFormat.choices) { Text($0.label).tag($0) }
                        }.labelsHidden()
                        if !model.format.keepsAuxiliary { hint("這個格式無法保留景深、人像遮罩和 HDR 亮度") }
                    }
                    section("尺寸（等比例）") {
                        Picker("", selection: $model.sizeMode) {
                            ForEach(ImageSizeMode.allCases) { Text($0.label).tag($0) }
                        }.labelsHidden()
                        if model.sizeMode != .original { sizeField }
                    }
                    section("轉向") {
                        HStack {
                            Button("全部左轉") { model.rotateAll(by: 3) }
                            Button("全部右轉") { model.rotateAll(by: 1) }
                        }
                        .disabled(model.items.isEmpty)
                        hint("單張請用清單右邊的旋轉按鈕")
                    }
                    section("畫質") {
                        Slider(value: $model.quality, in: 30...100, step: 5)
                        HStack {
                            hint("檔案小")
                            Spacer()
                            hint("\(Int(model.quality))")
                            Spacer()
                            hint("畫質好")
                        }
                        if model.format == .same || model.format.isLossless { hint("PNG、TIFF 是無損格式，不受畫質影響") }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("容量沒有變小就不輸出", isOn: $model.skipIfLarger)
                        hint("換格式或有轉向時，一定會輸出")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .disabled(model.isRunning)
            }
            actionButton
        }
        .padding(16)
    }

    private var sizeField: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                TextField("", text: model.sizeMode == .percent ? $model.percentText : $model.pixelText)
                    .textFieldStyle(RoundedBorderTextFieldStyle()).frame(width: 80)
                Text(model.sizeMode.unit)
            }
            if model.sizeValue == nil {
                Text(model.sizeMode == .percent ? "請輸入 1～100" : "請輸入 1 以上的數字")
                    .font(.caption).foregroundColor(.red)
            } else {
                hint("另一邊自動計算，不會放大；以轉向後的樣子為準")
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

    private func hint(_ text: String) -> some View {
        Text(text).font(.caption).foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content()
        }
    }
}
