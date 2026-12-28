import AppKit
import AVFoundation
import Photos

/// 原況照片的短片：ffmpeg 會丟掉計時資訊軌（記錄靜態照片對應哪一格），壓縮後要從原檔接回來
enum LiveMovie {
    static func contentID(_ url: URL) -> String? {
        AVURLAsset(url: url).metadata(forFormat: .quickTimeMetadata)
            .first { $0.identifier == .quickTimeMetadataContentIdentifier }?.stringValue
    }

    /// 影像與聲音取自 encoded，計時資訊軌與檔案資訊取自 original；全部直接複製，不重新編碼
    static func merge(encoded: URL, original: URL, to output: URL) throws {
        let new = AVURLAsset(url: encoded), old = AVURLAsset(url: original)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        writer.metadata = old.metadata(forFormat: .quickTimeMetadata)
        writer.shouldOptimizeForNetworkUse = true
        let newReader = try AVAssetReader(asset: new), oldReader = try AVAssetReader(asset: old)

        var pairs: [(output: AVAssetReaderTrackOutput, input: AVAssetWriterInput)] = []
        var videoInput: AVAssetWriterInput?
        func connect(_ track: AVAssetTrack, _ reader: AVAssetReader) throws {
            guard let first = track.formatDescriptions.first else { throw Failure("短片的軌道格式無法讀取") }
            let format = first as! CMFormatDescription
            let source = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            source.alwaysCopiesSampleData = false
            let input = AVAssetWriterInput(mediaType: track.mediaType, outputSettings: nil, sourceFormatHint: format)
            input.expectsMediaDataInRealTime = false
            if track.mediaType == .video {
                input.transform = track.preferredTransform
                input.mediaTimeScale = track.naturalTimeScale
                videoInput = input
            }
            guard reader.canAdd(source), writer.canAdd(input) else { throw Failure("短片的軌道無法重新封裝") }
            reader.add(source)
            writer.add(input)
            if track.mediaType == .metadata, let video = videoInput {
                let link = AVAssetTrack.AssociationType.metadataReferent.rawValue
                if input.canAddTrackAssociation(withTrackOf: video, type: link) {
                    input.addTrackAssociation(withTrackOf: video, type: link)
                }
            }
            pairs.append((source, input))
        }
        for track in new.tracks(withMediaType: .video) + new.tracks(withMediaType: .audio) { try connect(track, newReader) }
        guard videoInput != nil else { throw Failure("短片沒有影像") }
        let timed = old.tracks(withMediaType: .metadata)
        for track in timed { try connect(track, oldReader) }

        guard writer.startWriting() else { throw writer.error ?? Failure("短片封裝失敗") }
        guard newReader.startReading() else { throw newReader.error ?? Failure("短片讀取失敗") }
        if !timed.isEmpty {
            guard oldReader.startReading() else { throw oldReader.error ?? Failure("短片讀取失敗") }
        }
        writer.startSession(atSourceTime: .zero)

        let group = DispatchGroup()
        for (index, pair) in pairs.enumerated() {
            group.enter()
            var finished = false
            pair.input.requestMediaDataWhenReady(on: DispatchQueue(label: "live-movie-\(index)")) {
                while !finished && pair.input.isReadyForMoreMediaData {
                    if let sample = pair.output.copyNextSampleBuffer(), pair.input.append(sample) { continue }
                    finished = true
                    pair.input.markAsFinished()
                    group.leave()
                }
            }
        }
        group.wait()
        guard newReader.status == .completed, timed.isEmpty || oldReader.status == .completed else {
            writer.cancelWriting()
            throw newReader.error ?? oldReader.error ?? writer.error ?? Failure("短片讀取不完整")
        }
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw writer.error ?? Failure("短片封裝失敗") }
    }

    /// 交給系統判斷照片和短片能不能組成原況照片。不可在主執行緒呼叫。
    static func canPair(photo: URL, movie: URL) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var answer: Bool?
        let request = PHLivePhoto.request(withResourceFileURLs: [photo, movie], placeholderImage: nil,
                                          targetSize: .zero, contentMode: .aspectFit) { live, info in
            if info[PHLivePhotoInfoIsDegradedKey] as? Bool == true { return }
            lock.lock(); defer { lock.unlock() }
            guard answer == nil else { return }
            answer = live != nil && info[PHLivePhotoInfoErrorKey] == nil
            done.signal()
        }
        if done.wait(timeout: .now() + 30) == .timedOut { PHLivePhoto.cancelRequest(withRequestID: request) }
        lock.lock(); defer { lock.unlock() }
        return answer ?? false
    }
}
