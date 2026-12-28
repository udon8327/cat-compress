import Foundation

// MARK: - 設定

enum SizeOption: Int, CaseIterable, Identifiable {
    case original = 0, p2160 = 2160, p1440 = 1440, p1080 = 1080, p720 = 720, p540 = 540
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .original: return "維持原尺寸"
        case .p2160: return "4K（2160p）"
        default: return "\(rawValue)p"
        }
    }
}

enum CodecOption: String, CaseIterable, Identifiable {
    case same, hevc, h264
    var id: String { rawValue }
    var label: String {
        switch self {
        case .same: return "與原檔相同"
        case .hevc: return "HEVC（檔案較小）"
        case .h264: return "H.264（相容性高）"
        }
    }
}

enum SpeedOption: String, CaseIterable, Identifiable {
    case small, fast
    var id: String { rawValue }
    var label: String { self == .small ? "高壓縮" : "快速" }
}

enum RateOption: String, CaseIterable, Identifiable {
    case quality, size
    var id: String { rawValue }
    var label: String { self == .quality ? "壓縮率" : "指定大小" }
}

struct ConvertSettings {
    var speed: SpeedOption
    var targetBytes: Int64?     // 有值時改用「指定大小」
    var skipIfLarger: Bool
    var size: SizeOption
    var codec: CodecOption
    var crf: Int            // 以 HEVC 為準；H.264 會自動換算
    var outputDir: URL
    var suffix: String      // 加在檔名後面，方便在「照片」裡辨認
}

struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - 外部工具

enum Tools {
    static let searchPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin"]

    static func find(_ name: String) -> URL? {
        for dir in searchPaths {
            let path = dir + "/" + name
            if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }

    static var missing: [String] {
        ["ffmpeg", "ffprobe", "exiftool"].filter { find($0) == nil }
    }
}

/// 執行外部程式，並支援中途取消。
final class Runner {
    private let lock = NSLock()
    private var current: Process?
    private var cancelledFlag = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelledFlag
    }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelledFlag = true
        if let process = current, process.isRunning { process.terminate() }
    }

    @discardableResult
    func run(_ tool: String, _ args: [String], onLine: ((String) -> Void)? = nil)
        throws -> (status: Int32, output: Data, errors: String) {
        guard let exe = Tools.find(tool) else { throw Failure("找不到 \(tool)") }

        let errURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("videoshrink-\(UUID().uuidString).log")
        _ = FileManager.default.createFile(atPath: errURL.path, contents: nil)
        let errHandle = try FileHandle(forWritingTo: errURL)
        defer {
            try? errHandle.close()
            try? FileManager.default.removeItem(at: errURL)
        }

        let process = Process()
        process.executableURL = exe
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = Tools.searchPaths.joined(separator: ":") + ":/bin"
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = errHandle
        process.standardInput = FileHandle.nullDevice

        lock.lock()
        if cancelledFlag { lock.unlock(); throw Failure("已取消") }
        do { try process.run() } catch { lock.unlock(); throw error }
        current = process
        lock.unlock()

        var output = Data()
        var pending = Data()
        while true {
            let chunk = pipe.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            guard let onLine = onLine else { output.append(chunk); continue }
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 10) {
                let line = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self)
                pending = Data(pending[pending.index(after: newline)...])
                onLine(line)
            }
        }
        process.waitUntilExit()
        lock.lock(); current = nil; lock.unlock()

        let errors = (try? String(contentsOf: errURL, encoding: .utf8)) ?? ""
        return (process.terminationStatus, output, errors)
    }
}

// MARK: - 影片資訊

struct VideoInfo {
    var codec = ""
    var pixelFormat = ""
    var primaries = "", transfer = "", matrix = ""
    var audioCodec = ""
    var audioBitrate = 0.0
    var duration = 0.0
    var width = 0.0, height = 0.0, fps = 30.0
    var isSideways = false      // 直式影片常以橫向儲存，再加上旋轉標記

    /// 例如「HEVC HDR」「H.264」
    var codecName: String {
        let names = ["hevc": "HEVC", "h264": "H.264", "prores": "ProRes", "av1": "AV1", "vp9": "VP9",
                     "mpeg4": "MPEG-4", "mjpeg": "MJPEG"]
        return (names[codec] ?? codec.uppercased()) + (isHDR ? " HDR" : "")
    }

    /// 播放時看到的尺寸
    var displaySize: PixelSize {
        let size = PixelSize(width: Int(width), height: Int(height))
        return isSideways ? size.swapped : size
    }

    var is10Bit: Bool { pixelFormat.contains("10") || pixelFormat.contains("12") }
    var isHDR: Bool { transfer == "arib-std-b67" || transfer == "smpte2084" }

    static func read(_ url: URL, _ runner: Runner) throws -> VideoInfo {
        let result = try runner.run("ffprobe", ["-v", "error", "-show_streams", "-show_format", "-of", "json", url.path])
        guard let root = try? JSONSerialization.jsonObject(with: result.output) as? [String: Any],
              let streams = root["streams"] as? [[String: Any]] else { throw Failure("無法讀取這個檔案") }

        func isCover(_ s: [String: Any]) -> Bool {
            ((s["disposition"] as? [String: Any])?["attached_pic"] as? Int) == 1
        }
        guard let video = streams.first(where: { $0["codec_type"] as? String == "video" && !isCover($0) })
        else { throw Failure("檔案裡沒有影像") }

        func text(_ key: String) -> String {
            let value = video[key] as? String ?? ""
            return (value == "unknown" || value == "reserved") ? "" : value
        }
        var info = VideoInfo()
        info.codec = text("codec_name")
        info.pixelFormat = text("pix_fmt")
        info.primaries = text("color_primaries")
        info.transfer = text("color_transfer")
        info.matrix = text("color_space")
        let audio = streams.first { $0["codec_type"] as? String == "audio" }
        info.audioCodec = audio?["codec_name"] as? String ?? ""
        info.audioBitrate = Double(audio?["bit_rate"] as? String ?? "") ?? 0
        info.width = Double(video["width"] as? Int ?? 0)
        info.height = Double(video["height"] as? Int ?? 0)
        let sideData = video["side_data_list"] as? [[String: Any]] ?? []
        let rotation = sideData.compactMap { ($0["rotation"] as? NSNumber)?.intValue }.first ?? 0
        info.isSideways = abs(rotation) % 180 == 90
        let rate = (video["avg_frame_rate"] as? String ?? "").split(separator: "/").compactMap { Double($0) }
        if rate.count == 2, rate[0] > 0, rate[1] > 0 { info.fps = rate[0] / rate[1] }
        info.duration = Double((root["format"] as? [String: Any])?["duration"] as? String ?? "") ?? 0
        return info
    }
}

/// 需要保留並核對的資訊。
struct Metadata {
    var tags: [String: Any]

    static func read(_ url: URL, _ runner: Runner) throws -> Metadata {
        let result = try runner.run("exiftool", ["-j", "-n", "-G1", "-a", "-api", "QuickTimeUTC", "-api", "LargeFileSupport=1", url.path])
        guard let list = try? JSONSerialization.jsonObject(with: result.output) as? [[String: Any]],
              let first = list.first else { throw Failure("exiftool 無法讀取影片資訊") }
        return Metadata(tags: first)
    }

    /// 依名稱找值，不管它放在哪個群組。
    private func value(_ name: String) -> String? {
        for key in tags.keys.sorted() where key.hasSuffix(":" + name) && !key.hasPrefix("Composite:") {
            let text = "\(tags[key]!)"
            if !text.isEmpty { return text }
        }
        return nil
    }

    /// 拍攝時間：優先用 iPhone 的 CreationDate，沒有才用一般建立時間。
    var captureDateText: String? {
        for key in ["Keys:CreationDate", "QuickTime:CreateDate"] {
            if let text = tags[key] as? String, !text.hasPrefix("0000"), Metadata.parse(text) != nil { return text }
        }
        return nil
    }
    var captureDate: Date? { captureDateText.flatMap(Metadata.parse) }
    var headerDate: Date? { (tags["QuickTime:CreateDate"] as? String).flatMap(Metadata.parse) }

    var coordinates: [Double]? {
        guard let text = value("GPSCoordinates") else { return nil }
        let numbers = text.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0) }
        return numbers.count >= 2 ? numbers : nil
    }
    var device: String? {
        let parts = [value("Make"), value("Model")].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
    var lens: String? { value("LensModel") }

    static func parse(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy:MM:dd HH:mm:ssZZZZZ", "yyyy:MM:dd HH:mm:ss.SSSZZZZZ", "yyyy:MM:dd HH:mm:ss"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }
}

struct Check: Identifiable {
    enum State { case kept, absent, lost }
    let id = UUID()
    let name: String
    let state: State
    let detail: String
}

struct ConvertResult {
    let output: URL
    let oldBytes: Int64
    let newBytes: Int64
    let oldSize: PixelSize
    let newSize: PixelSize
    let oldCodec: String
    let newCodec: String
    let checks: [Check]
    let note: String?
}

enum Outcome {
    case converted(ConvertResult)
    case skipped(String)
}

/// 單次編碼的位元率控制方式
enum RateControl {
    case quality
    case bitrate(video: Int, audio: Int?, pass: Int, stats: String)   // pass 0 = 只跑一次
}

// MARK: - 轉檔

enum Converter {
    static let extensions: Set<String> = ["mov", "mp4", "m4v", "mkv", "avi", "mts", "m2ts", "3gp", "webm"]

    static func usesHEVC(_ info: VideoInfo, _ settings: ConvertSettings) -> Bool {
        if info.isHDR { return true }   // H.264 無法正確保留 HDR 色彩
        return settings.codec == .hevc || (settings.codec == .same && info.codec != "h264")
    }

    static func ffmpegArguments(input: URL, output: URL, info: VideoInfo,
                                settings: ConvertSettings, rate: RateControl) -> [String] {
        let hevc = usesHEVC(info, settings)
        let fast = settings.speed == .fast

        // 只抓第一條影像與聲音；iPhone 的空間音訊與感測器軌 ffmpeg 無法重新封裝
        var args = ["-nostdin", "-hide_banner", "-v", "error", "-y", "-i", input.path,
                    "-map", "0:V:0", "-map", "0:a:0?", "-dn", "-sn",
                    "-map_metadata", "-1", "-map_chapters", "-1"]

        let w = "trunc(iw/2)*2", h = "trunc(ih/2)*2"
        if settings.size == .original {
            args += ["-vf", "scale='\(w)':'\(h)'"]
        } else {
            let s = settings.size.rawValue
            args += ["-vf", "scale='if(gt(iw,ih),-2,min(\(s),\(w)))':'if(gt(iw,ih),min(\(s),\(h)),-2)'"]
        }

        var x265 = "log-level=error"
        if fast {
            args += ["-c:v", hevc ? "hevc_videotoolbox" : "h264_videotoolbox", "-allow_sw", "1", "-g", "240"]
            if hevc {
                args += info.is10Bit ? ["-profile:v", "main10", "-pix_fmt", "p010le"] : ["-pix_fmt", "yuv420p"]
            } else {
                args += ["-pix_fmt", "yuv420p"]
            }
        } else {
            args += ["-c:v", hevc ? "libx265" : "libx264", "-preset", "medium",
                     "-pix_fmt", hevc && info.is10Bit ? "yuv420p10le" : "yuv420p"]
        }

        var firstPass = false
        var audioBitrate: Int?
        switch rate {
        case .quality:
            if fast {
                // 硬體編碼用 1～100 的品質值，越大越好；由 CRF 換算成相近的程度
                args += ["-q:v", "\(Int(50 - Double(settings.crf - 28) * 2.5))"]
            } else {
                args += ["-crf", "\(hevc ? settings.crf : max(settings.crf - 5, 0))"]
            }
        case .bitrate(let video, let audio, let pass, let stats):
            args += ["-b:v", "\(video)"]
            audioBitrate = audio
            firstPass = pass == 1
            if pass > 0 {
                if hevc { x265 += ":pass=\(pass):stats=\(stats)" } else { args += ["-pass", "\(pass)", "-passlogfile", stats] }
            }
        }
        if hevc && !fast { args += ["-x265-params", x265] }
        if hevc { args += ["-tag:v", "hvc1"] }
        if !info.primaries.isEmpty { args += ["-color_primaries", info.primaries] }
        if !info.transfer.isEmpty { args += ["-color_trc", info.transfer] }
        if !info.matrix.isEmpty { args += ["-colorspace", info.matrix] }
        args += ["-progress", "pipe:1", "-nostats"]

        if firstPass { return args + ["-an", "-f", "null", "/dev/null"] }
        if let bitrate = audioBitrate {
            args += ["-c:a", "aac", "-b:a", "\(bitrate)"]
        } else {
            args += info.audioCodec == "aac" ? ["-c:a", "copy"] : ["-c:a", "aac", "-b:a", "192k"]
        }
        return args + ["-movflags", "+faststart", output.path]
    }

    /// 編碼一次，fraction 會對應到 range 這段進度。
    private static func encode(_ args: [String], info: VideoInfo, runner: Runner,
                               range: ClosedRange<Double>, progress: @escaping (Double) -> Void) throws {
        let result = try runner.run("ffmpeg", args) { line in
            guard line.hasPrefix("out_time_us="), info.duration > 0,
                  let micros = Double(line.dropFirst("out_time_us=".count)) else { return }
            let fraction = min(max(micros / 1_000_000 / info.duration, 0), 1)
            progress(range.lowerBound + (range.upperBound - range.lowerBound) * fraction)
        }
        if runner.isCancelled { throw Failure("已取消") }
        guard result.status == 0 else {
            let last = result.errors.split(separator: "\n").last.map(String.init) ?? "未知錯誤"
            throw Failure("轉檔失敗：\(last)")
        }
    }

    /// 壓到指定大小以內；超過就調低位元率重試，最多三次。
    private static func encodeToSize(_ target: Int64, input: URL, output: URL, info: VideoInfo,
                                     settings: ConvertSettings, runner: Runner,
                                     progress: @escaping (Double) -> Void) throws {
        guard info.duration > 0 else { throw Failure("讀不到影片長度，無法指定大小") }
        let total = Double(target) * 8 * 0.97 / info.duration   // 預留 3% 給檔案結構與影片資訊

        var audio = 0.0
        var audioOption: Int?
        if !info.audioCodec.isEmpty {
            audio = info.audioCodec == "aac" && info.audioBitrate > 0 ? info.audioBitrate : 192_000
            if info.audioCodec != "aac" || audio > total * 0.2 {
                audio = min(audio, max(32_000, min(128_000, total * 0.2)))
                audioOption = Int(audio)
            }
        }
        var video = total - audio
        guard video >= 60_000 else { throw Failure("指定的大小太小，這支影片放不下") }

        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("videoshrink-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let stats = temp.appendingPathComponent("stats").path

        for _ in 1...3 {
            func args(_ pass: Int) -> [String] {
                ffmpegArguments(input: input, output: output, info: info, settings: settings,
                                rate: .bitrate(video: Int(video), audio: audioOption, pass: pass, stats: stats))
            }
            if settings.speed == .fast {
                try encode(args(0), info: info, runner: runner, range: 0...1, progress: progress)
            } else {
                try encode(args(1), info: info, runner: runner, range: 0...0.4, progress: progress)
                try encode(args(2), info: info, runner: runner, range: 0.4...1, progress: progress)
            }
            let bytes = fileSize(output)
            if Double(bytes) <= Double(target) * 0.995 { return }
            let overshoot = Double(bytes) * 8 / info.duration - audio
            video *= min(0.95, (total - audio) / max(overshoot, 1) * 0.97)
            guard video >= 40_000 else { break }
        }
        throw Failure("壓不到指定的大小，請改用較小的尺寸或放寬大小")
    }

    static func fileSize(_ url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// 每個像素分到的位元太少時，畫面會明顯變糊。
    private static func looksTooSmall(_ target: Int64, _ info: VideoInfo, _ settings: ConvertSettings) -> Bool {
        let short = min(info.width, info.height)
        guard short > 0, info.duration > 0 else { return false }
        let scale = settings.size == .original ? 1 : min(1, Double(settings.size.rawValue) / short)
        let pixels = info.width * info.height * scale * scale * info.fps
        return Double(target) * 8 / info.duration / pixels < 0.02
    }

    static func exiftoolArguments(source: URL, target: URL, date: String?) -> [String] {
        var args = ["-overwrite_original", "-m", "-api", "QuickTimeUTC", "-api", "LargeFileSupport=1",
                    "-TagsFromFile", source.path,
                    "-Keys:all", "-VideoKeys:all", "-AudioKeys:all", "-UserData:all",
                    "-Keys:GPSCoordinates<GPSCoordinates", "-UserData:GPSCoordinates<GPSCoordinates"]
        if let date = date {
            for tag in ["QuickTime:CreateDate", "QuickTime:ModifyDate", "TrackCreateDate",
                        "TrackModifyDate", "MediaCreateDate", "MediaModifyDate"] {
                args.append("-\(tag)=\(date)")
            }
        }
        return args + [target.path]
    }

    static func convert(_ input: URL, settings: ConvertSettings, runner: Runner,
                        progress: @escaping (Double) -> Void) throws -> Outcome {
        let fm = FileManager.default
        let oldBytes = fileSize(input)
        if let target = settings.targetBytes, oldBytes > 0, oldBytes <= target {
            return .skipped("原檔已經在指定大小以內，不需要轉檔")
        }
        let info = try VideoInfo.read(input, runner)
        let before = try Metadata.read(input, runner)

        let sourceExt = input.pathExtension.lowercased()
        let ext = ["mov", "mp4", "m4v"].contains(sourceExt) ? input.pathExtension : "mov"
        let partial = settings.outputDir.appendingPathComponent(".videoshrink-\(UUID().uuidString).\(ext.lowercased())")
        defer { try? fm.removeItem(at: partial) }

        var notes: [String] = []
        if info.isHDR && settings.codec == .h264 { notes.append("HDR 影片改用 HEVC，以保留色彩") }

        if let target = settings.targetBytes {
            if looksTooSmall(target, info, settings) { notes.append("指定大小偏小，畫質可能變差，建議降低尺寸") }
            // 影片資訊會再加上一點大小，先扣掉
            try encodeToSize(target - 20_000, input: input, output: partial, info: info,
                             settings: settings, runner: runner, progress: progress)
        } else {
            let args = ffmpegArguments(input: input, output: partial, info: info, settings: settings, rate: .quality)
            try encode(args, info: info, runner: runner, range: 0...1, progress: progress)
        }

        // 有些影片本來就沒有任何資訊，exiftool 會回報非 0；是否成功以下面的核對為準
        try runner.run("exiftool", exiftoolArguments(source: input, target: partial, date: before.captureDateText))
        if runner.isCancelled { throw Failure("已取消") }
        let after = try Metadata.read(partial, runner)
        let newInfo = try VideoInfo.read(partial, runner)

        let newBytes = fileSize(partial)
        if settings.skipIfLarger && newBytes >= oldBytes {
            return .skipped("轉檔後沒有變小，沒有輸出，建議保留原檔")
        }

        let sourceAttrs = try fm.attributesOfItem(atPath: input.path)
        var dates: [FileAttributeKey: Any] = [:]
        dates[.creationDate] = before.captureDate ?? (sourceAttrs[.creationDate] as? Date)
        dates[.modificationDate] = before.captureDate ?? (sourceAttrs[.modificationDate] as? Date)

        let output = uniqueURL(for: input.deletingPathExtension().lastPathComponent + settings.suffix, ext: ext, in: settings.outputDir)
        try fm.moveItem(at: partial, to: output)
        try? fm.setAttributes(dates, ofItemAtPath: output.path)

        return .converted(ConvertResult(
            output: output,
            oldBytes: oldBytes,
            newBytes: newBytes,
            oldSize: info.displaySize,
            newSize: newInfo.displaySize,
            oldCodec: info.codecName,
            newCodec: newInfo.codecName,
            checks: compare(before, after),
            note: notes.isEmpty ? nil : notes.joined(separator: "；")))
    }

    static func uniqueURL(for name: String, ext: String, in dir: URL) -> URL {
        var url = dir.appendingPathComponent("\(name).\(ext)")
        var n = 1
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(name)-\(n).\(ext)")
            n += 1
        }
        return url
    }

    static func compare(_ a: Metadata, _ b: Metadata) -> [Check] {
        func check(_ name: String, _ original: String?, _ same: Bool) -> Check {
            guard let original = original else { return Check(name: name, state: .absent, detail: "原檔沒有這項資訊") }
            return Check(name: name, state: same ? .kept : .lost, detail: original)
        }
        func close(_ x: Date?, _ y: Date?) -> Bool {
            guard let x = x, let y = y else { return false }
            return abs(x.timeIntervalSince(y)) < 1.5
        }
        let sameDate = close(a.captureDate, b.captureDate) && close(a.captureDate, b.headerDate)
        var samePlace = false
        if let p = a.coordinates, let q = b.coordinates {
            samePlace = abs(p[0] - q[0]) < 0.0005 && abs(p[1] - q[1]) < 0.0005
        }
        let place = a.coordinates.map { String(format: "%.4f, %.4f", $0[0], $0[1]) }
        return [check("時間", a.captureDateText, sameDate),
                check("位置", place, samePlace),
                check("裝置", a.device, a.device == b.device),
                check("鏡頭", a.lens, a.lens == b.lens)]
    }
}
