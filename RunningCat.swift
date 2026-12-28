import SwiftUI
import AppKit

/// 跑步影格：RunCat.png 是 8 格橫向排列的圖
enum CatFrames {
    static let all: [CGImage] = {
        guard let url = Bundle.main.url(forResource: "RunCat", withExtension: "png"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let strip = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return [] }
        let count = 8
        let width = strip.width / count
        var frames: [CGImage] = []
        for i in 0..<count {
            if let frame = strip.cropping(to: CGRect(x: i * width, y: 0, width: width, height: strip.height)) {
                frames.append(frame)
            }
        }
        return frames
    }()
}

/// 只在貓咪出現時計時
final class CatClock: ObservableObject {
    @Published var frame = 0
    private var timer: Timer?

    func start() {
        guard timer == nil, CatFrames.all.count > 1 else { return }
        let timer = Timer(timeInterval: 0.075, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.frame = (self.frame + 1) % CatFrames.all.count
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    deinit { timer?.invalidate() }
}

struct RunningCat: View {
    @StateObject private var clock = CatClock()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if !CatFrames.all.isEmpty {
                Image(decorative: CatFrames.all[clock.frame], scale: 1)
                    .resizable().interpolation(.high).scaledToFit()
            }
        }
        .onAppear { if !reduceMotion { clock.start() } }
        .onDisappear { clock.stop() }
    }
}

/// 貓咪在進度條上往前跑
struct CatProgressBar: View {
    let fraction: Double
    private let catWidth: CGFloat = 54
    private let catHeight: CGFloat = 36

    var body: some View {
        GeometryReader { area in
            let value = CGFloat(min(max(fraction, 0), 1))
            let offset = max(area.size.width - catWidth, 0) * value
            ZStack(alignment: .bottomLeading) {
                Capsule().fill(Color.secondary.opacity(0.25)).frame(height: 5)
                Capsule().fill(Color.orange).frame(width: max(offset + catWidth / 2, 5), height: 5)
                RunningCat()
                    .frame(width: catWidth, height: catHeight)
                    .offset(x: offset, y: -3)
            }
            .animation(.linear(duration: 0.3), value: fraction)
        }
        .frame(height: catHeight + 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("轉檔進度 \(Int(fraction * 100))%"))
    }
}
