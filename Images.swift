import Foundation
import ImageIO
import CoreImage

// MARK: - 圖片設定

enum ImageFormat: String, CaseIterable, Identifiable {
    case same, jpeg, png, heic, avif, tiff
    var id: String { rawValue }
    var label: String {
        switch self {
        case .same: return "與原檔相同"
        case .jpeg: return "JPEG（相容性高）"
        case .png: return "PNG（無損、可透明）"
        case .heic: return "HEIC（檔案較小）"
        case .avif: return "AVIF（檔案更小）"
        case .tiff: return "TIFF（無損、檔案大）"
        }
    }
    /// 系統的類型代號；.same 沒有固定類型
    var type: String? {
        switch self {
        case .same: return nil
        case .jpeg: return "public.jpeg"
        case .png: return "public.png"
        case .heic: return "public.heic"
        case .avif: return "public.avif"
        case .tiff: return "public.tiff"
        }
    }
    var fileExtension: String {
        switch self {
        case .same: return "heic"
        case .jpeg: return "jpg"
        default: return rawValue
        }
    }
    var isLossless: Bool { self == .png || self == .tiff }
    /// 只有這幾種格式能存景深、人像遮罩與 HDR 亮度圖
    var keepsAuxiliary: Bool { self == .same || self == .heic || self == .jpeg }

    static func from(type: String) -> ImageFormat? { allCases.first { $0.type == type } }

    private static let writable = Set((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [])
    /// 這台 Mac 能輸出的格式
    static let choices: [ImageFormat] = allCases.filter { format in
        guard let type = format.type else { return true }
        return writable.contains(type)
    }
}

enum ImageSizeMode: String, CaseIterable, Identifiable {
    case original, longEdge, width, height, percent
    var id: String { rawValue }
    var label: String {
        switch self {
        case .original: return "維持原尺寸"
        case .longEdge: return "指定長邊"
        case .width: return "指定寬度"
        case .height: return "指定高度"
        case .percent: return "百分比"
        }
    }
    var unit: String { self == .percent ? "%" : "px" }
}

struct PixelSize: Equatable {
    var width: Int
    var height: Int
    var text: String { "\(width)×\(height)" }
    var swapped: PixelSize { PixelSize(width: height, height: width) }

    /// 等比例縮小，不會放大
    func scaled(_ mode: ImageSizeMode, _ value: Double) -> PixelSize {
        let w = Double(width), h = Double(height)
        guard w > 0, h > 0 else { return self }
        let ratio: Double
        switch mode {
        case .original: ratio = 1
        case .longEdge: ratio = value / max(w, h)
        case .width: ratio = value / w
        case .height: ratio = value / h
        case .percent: ratio = value / 100
        }
        let r = min(ratio, 1)
        return PixelSize(width: max(Int((w * r).rounded()), 1), height: max(Int((h * r).rounded()), 1))
    }
}

struct ImageSettings {
    var format: ImageFormat
    var sizeMode: ImageSizeMode
    var sizeValue: Double
    var quality: Double         // 0～1
    var skipIfLarger: Bool
    var outputDir: URL
    var suffix: String
}

// MARK: - ImageIO 常數

/// 較新的常數在舊版開發工具裡不存在，所以執行時才查；系統不支援時會是 nil。
enum ImageIOSymbol {
    static func find(_ name: String) -> CFString? {
        guard let pointer = dlsym(dlopen(nil, RTLD_LAZY), name) else { return nil }
        return pointer.assumingMemoryBound(to: CFString.self).pointee
    }
    static let preserveGainMap = find("kCGImageDestinationPreserveGainMap")

    static let hdr = ["HDRGainMap", "ISOGainMap"].compactMap { find("kCGImageAuxiliaryDataType" + $0) }
    static let depth = ["Depth", "Disparity"].compactMap { find("kCGImageAuxiliaryDataType" + $0) }
    static let mattes = ["PortraitEffectsMatte", "SemanticSegmentationSkinMatte", "SemanticSegmentationHairMatte",
                         "SemanticSegmentationTeethMatte", "SemanticSegmentationGlassesMatte",
                         "SemanticSegmentationSkyMatte"].compactMap { find("kCGImageAuxiliaryDataType" + $0) }
}

// MARK: - 讀取圖片

struct ImageInfo {
    let source: CGImageSource
    let index: Int
    let count: Int
    let type: String
    let properties: [CFString: Any]
    let storedSize: PixelSize
    let orientation: Int

    init(_ url: URL) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0,
              let type = CGImageSourceGetType(source) else { throw Failure("無法讀取這張圖片") }
        self.source = source
        self.type = type as String
        count = CGImageSourceGetCount(source)
        index = CGImageSourceGetPrimaryImageIndex(source)
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { throw Failure("無法讀取這張圖片") }
        properties = props
        storedSize = PixelSize(width: w, height: h)
        orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
    }

    /// 轉正之後看到的尺寸
    var displaySize: PixelSize { orientation >= 5 ? storedSize.swapped : storedSize }

    private func dict(_ key: CFString) -> [CFString: Any] { properties[key] as? [CFString: Any] ?? [:] }
    private var exif: [CFString: Any] { dict(kCGImagePropertyExifDictionary) }
    private var tiff: [CFString: Any] { dict(kCGImagePropertyTIFFDictionary) }
    var tiffDictionary: [CFString: Any] { tiff }
    private var apple: [String: Any] { properties[kCGImagePropertyMakerAppleDictionary] as? [String: Any] ?? [:] }

    var formatName: String {
        let names = ["public.heic": "HEIC", "public.heif": "HEIF", "public.jpeg": "JPEG", "public.png": "PNG",
                     "public.tiff": "TIFF", "public.avif": "AVIF", "org.webmproject.webp": "WebP",
                     "com.microsoft.bmp": "BMP", "com.compuserve.gif": "GIF"]
        if isRAW { return "RAW" }
        return names[type] ?? (type.components(separatedBy: ".").last ?? type).uppercased()
    }
    var isRAW: Bool { type.contains("raw") || type == "com.adobe.raw-image" }
    var hasAlpha: Bool { properties[kCGImagePropertyHasAlpha] as? Bool ?? false }
    var bitDepth: Int { properties[kCGImagePropertyDepth] as? Int ?? 8 }
    var profile: String? { properties[kCGImagePropertyProfileName] as? String }
    var liveID: String? { apple["17"] as? String }
    var hasHeadroom: Bool { apple["33"] != nil }

    var dateText: String? { exif[kCGImagePropertyExifDateTimeOriginal] as? String }
    var date: Date? {
        guard let text = dateText else { return nil }
        let offset = exif["OffsetTimeOriginal" as CFString] as? String ?? ""
        return Metadata.parse(text + offset) ?? Metadata.parse(text)
    }
    var place: String? {
        let gps = dict(kCGImagePropertyGPSDictionary)
        guard let lat = gps[kCGImagePropertyGPSLatitude] as? Double,
              let lon = gps[kCGImagePropertyGPSLongitude] as? Double else { return nil }
        let south = gps[kCGImagePropertyGPSLatitudeRef] as? String == "S"
        let west = gps[kCGImagePropertyGPSLongitudeRef] as? String == "W"
        return String(format: "%.4f, %.4f", south ? -lat : lat, west ? -lon : lon)
    }
    var device: String? {
        let parts = [tiff[kCGImagePropertyTIFFMake] as? String, tiff[kCGImagePropertyTIFFModel] as? String].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
    var lens: String? { exif[kCGImagePropertyExifLensModel] as? String }

    func auxiliary(_ type: CFString) -> CFDictionary? {
        CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, type)
    }
    func available(_ types: [CFString]) -> [CFString] { types.filter { auxiliary($0) != nil } }

    func thumbnail(_ pixels: Int) -> CGImage? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: pixels]
        return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
    }
}

struct ImageResult {
    let output: URL
    let oldBytes: Int64
    let newBytes: Int64
    let oldSize: PixelSize
    let newSize: PixelSize
    let oldFormat: String
    let newFormat: String
    let checks: [Check]
    let note: String?
}

enum ImageOutcome {
    case converted(ImageResult)
    case skipped(String)
}

// MARK: - 轉檔

enum ImageConverter {
    static let extensions: Set<String> = ["heic", "heif", "jpg", "jpeg", "png", "tif", "tiff", "webp", "bmp", "gif", "dng"]

    /// 在目前的方向上，再順時針轉 turns 個 90 度
    static func rotate(_ orientation: Int, turns: Int) -> Int {
        let next = [1: 6, 6: 3, 3: 8, 8: 1, 2: 7, 7: 4, 4: 5, 5: 2]
        var result = orientation
        for _ in 0..<(((turns % 4) + 4) % 4) { result = next[result] ?? 1 }
        return result
    }

    static func convert(_ input: URL, turns: Int, settings: ImageSettings) throws -> ImageOutcome {
        let fm = FileManager.default
        let info = try ImageInfo(input)
        if info.isRAW { return .skipped("RAW 檔轉檔會失去後製空間，保留原檔") }
        if info.count > 1 { return .skipped("含有多張影像（動圖或空間照片），轉檔會遺失內容，保留原檔") }

        var notes: [String] = []
        var format = settings.format
        if format == .same {
            if let own = ImageFormat.from(type: info.type), ImageFormat.choices.contains(own) {
                format = own
            } else {
                format = .heic
                notes.append("無法寫入原格式，已改存 HEIC")
            }
        }
        guard let type = format.type else { throw Failure("不支援的格式") }
        let ext = type == info.type ? input.pathExtension : format.fileExtension

        let orientation = rotate(info.orientation, turns: turns)
        let shown = turns % 2 == 0 ? info.displaySize : info.displaySize.swapped
        let target = shown.scaled(settings.sizeMode, settings.sizeValue)
        let resize = target != shown

        let partial = settings.outputDir.appendingPathComponent(".imageshrink-\(UUID().uuidString).\(ext)")
        let second = settings.outputDir.appendingPathComponent(".imageshrink-\(UUID().uuidString).\(ext)")
        defer {
            try? fm.removeItem(at: partial)
            try? fm.removeItem(at: second)
        }

        // 其他格式的方向標記常被忽略，直接轉像素；JPEG 不支援透明，先墊白底
        let usesTag = format == .heic || format == .jpeg
        let flatten = format == .jpeg && info.hasAlpha
        if flatten { notes.append("JPEG 不支援透明，已填上白底") }
        let baked = (!usesTag && orientation != 1) || flatten

        func write(to url: URL, preserveGainMap: Bool) throws {
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil)
            else { throw Failure("這台 Mac 無法輸出這種格式") }
            var options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: settings.quality]
            if resize { options[kCGImageDestinationImageMaxPixelSize] = max(target.width, target.height) }
            let finalOrientation = baked ? 1 : orientation
            var tiff = info.tiffDictionary
            tiff[kCGImagePropertyTIFFOrientation] = finalOrientation
            options[kCGImagePropertyOrientation] = finalOrientation
            options[kCGImagePropertyTIFFDictionary] = tiff

            if baked {
                let image = try bake(info, orientation: orientation, whiteBackground: flatten)
                var all = info.properties
                for key in options.keys { all[key] = options[key] }
                CGImageDestinationAddImage(destination, image, all as CFDictionary)
            } else {
                if usesTag, preserveGainMap, let key = ImageIOSymbol.preserveGainMap { options[key] = true }
                CGImageDestinationAddImageFromSource(destination, info.source, info.index, options as CFDictionary)
                // 方向只改標記、像素不動，所以景深與遮罩會繼續對齊
                var types = usesTag ? ImageIOSymbol.depth + ImageIOSymbol.mattes : []
                if usesTag && !preserveGainMap { types += ImageIOSymbol.hdr }
                for kind in types {
                    if let data = info.auxiliary(kind) { CGImageDestinationAddAuxiliaryDataInfo(destination, kind, data) }
                }
            }
            guard CGImageDestinationFinalize(destination) else { throw Failure("寫入圖片失敗") }
        }

        try write(to: partial, preserveGainMap: true)
        var after = try ImageInfo(partial)
        var file = partial

        // 系統沒有自動帶過去 HDR 亮度圖時，改成手動複製再試一次
        if usesTag, !baked, !info.available(ImageIOSymbol.hdr).isEmpty, after.available(ImageIOSymbol.hdr).isEmpty {
            if (try? write(to: second, preserveGainMap: false)) != nil, let retry = try? ImageInfo(second),
               !retry.available(ImageIOSymbol.hdr).isEmpty {
                after = retry
                file = second
            }
        }

        // 確認方向和尺寸真的有套用
        let result = after.displaySize
        guard abs(result.width - target.width) <= 2, abs(result.height - target.height) <= 2,
              after.orientation == (baked ? 1 : orientation) else {
            throw Failure("輸出的尺寸或方向不正確（預期 \(target.text)，實際 \(result.text)），沒有輸出")
        }

        let oldBytes = Converter.fileSize(input), newBytes = Converter.fileSize(file)
        // 有轉向或指定換格式時，就算沒有變小也要輸出
        if settings.skipIfLarger && turns % 4 == 0 && type == info.type && newBytes >= oldBytes {
            return .skipped("轉檔後沒有變小，沒有輸出，建議保留原檔")
        }

        // 原況照片：旁邊有同名短片時一起複製，匯入時才能重新配對
        let movie = info.liveID == nil ? nil : liveMovie(for: input)
        let base = input.deletingPathExtension().lastPathComponent + settings.suffix
        let output = uniqueURL(base, ext: ext, withMovie: movie != nil, in: settings.outputDir)
        let attrs = try fm.attributesOfItem(atPath: input.path)
        try fm.moveItem(at: file, to: output)
        var dates: [FileAttributeKey: Any] = [:]
        dates[.creationDate] = info.date ?? (attrs[.creationDate] as? Date)
        dates[.modificationDate] = info.date ?? (attrs[.modificationDate] as? Date)
        try? fm.setAttributes(dates, ofItemAtPath: output.path)

        if info.liveID != nil {
            if let movie = movie {
                try fm.copyItem(at: movie, to: output.deletingPathExtension().appendingPathExtension("mov"))
                notes.append(turns % 4 == 0 ? "原況照片：短片已一起複製，請兩個檔案一起匯入"
                                            : "原況照片：短片已一起複製，但短片沒有轉向")
            } else {
                notes.append("原況照片：旁邊沒有找到短片，只會輸出靜態照片")
            }
        }

        return .converted(ImageResult(output: output, oldBytes: oldBytes, newBytes: newBytes,
                                      oldSize: info.displaySize, newSize: result,
                                      oldFormat: info.formatName, newFormat: after.formatName,
                                      checks: compare(info, after),
                                      note: notes.isEmpty ? nil : notes.joined(separator: "；")))
    }

    /// 把方向套用到像素上，需要時墊白底
    private static func bake(_ info: ImageInfo, orientation: Int, whiteBackground: Bool) throws -> CGImage {
        guard let original = CGImageSourceCreateImageAtIndex(info.source, info.index, nil) else { throw Failure("無法解碼圖片") }
        var image = CIImage(cgImage: original).oriented(forExifOrientation: Int32(orientation))
        if whiteBackground {
            image = image.composited(over: CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: image.extent))
        }
        var space = CGColorSpace(name: CGColorSpace.sRGB)
        if let own = original.colorSpace, own.model == .rgb { space = own }
        let format: CIFormat = info.bitDepth > 8 ? .RGBA16 : .RGBA8
        guard let output = CIContext().createCGImage(image, from: image.extent, format: format, colorSpace: space)
        else { throw Failure("無法處理圖片") }
        return output
    }

    private static func liveMovie(for url: URL) -> URL? {
        let base = url.deletingPathExtension()
        for ext in ["mov", "MOV"] {
            let movie = base.appendingPathExtension(ext)
            if FileManager.default.fileExists(atPath: movie.path) { return movie }
        }
        return nil
    }

    private static func uniqueURL(_ name: String, ext: String, withMovie: Bool, in dir: URL) -> URL {
        let fm = FileManager.default
        var n = 0
        while true {
            let base = dir.appendingPathComponent(n == 0 ? name : "\(name)-\(n)").path
            if !fm.fileExists(atPath: base + "." + ext) && !(withMovie && fm.fileExists(atPath: base + ".mov")) {
                return URL(fileURLWithPath: base + "." + ext)
            }
            n += 1
        }
    }

    static func compare(_ a: ImageInfo, _ b: ImageInfo) -> [Check] {
        func text(_ name: String, _ x: String?, _ y: String?) -> Check {
            guard let x = x else { return Check(name: name, state: .absent, detail: "原檔沒有這項資訊") }
            return Check(name: name, state: x == y ? .kept : .lost, detail: x)
        }
        func extra(_ name: String, _ types: [CFString], also: Bool = true) -> Check? {
            let had = a.available(types)
            if had.isEmpty { return nil }
            let kept = b.available(types).count >= had.count && also
            return Check(name: name, state: kept ? .kept : .lost, detail: "\(b.available(types).count)／\(had.count) 項保留")
        }
        var checks = [text("時間", a.dateText, b.dateText), text("位置", a.place, b.place),
                      text("裝置", a.device, b.device), text("鏡頭", a.lens, b.lens)]
        if a.profile != nil { checks.append(text("色彩", a.profile, b.profile)) }
        if a.bitDepth > 8 {
            checks.append(Check(name: "\(a.bitDepth) 位元", state: b.bitDepth >= a.bitDepth ? .kept : .lost,
                                detail: "輸出為 \(b.bitDepth) 位元"))
        }
        // iPhone 的 HDR 還需要相機資訊裡的亮度參數
        let extras = [extra("HDR", ImageIOSymbol.hdr, also: !a.hasHeadroom || b.hasHeadroom),
                      extra("景深", ImageIOSymbol.depth), extra("人像遮罩", ImageIOSymbol.mattes)]
        checks += extras.compactMap { $0 }
        if a.liveID != nil { checks.append(text("原況", a.liveID, b.liveID)) }
        return checks
    }
}
