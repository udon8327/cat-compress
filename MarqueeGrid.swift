import SwiftUI
import AppKit

/// 格子的位置全部用算的，還沒捲到、尚未產生的格子也能被框選
struct GridLayout: Equatable {
    let columns: Int
    let side: CGFloat
    static let spacing: CGFloat = 6

    init(width: CGFloat, minimum: CGFloat = 104) {
        let spacing = GridLayout.spacing
        columns = max(Int((width + spacing) / (minimum + spacing)), 1)
        side = max(((width - spacing * CGFloat(columns - 1)) / CGFloat(columns)).rounded(.down), 1)
    }

    private var step: CGFloat { side + GridLayout.spacing }

    func index(at point: CGPoint, count: Int) -> Int? {
        indices(in: CGRect(origin: point, size: .zero), count: count).first
    }

    /// 跟方框有碰到的格子
    func indices(in rect: CGRect, count: Int) -> [Int] {
        guard count > 0, rect.maxX >= 0, rect.maxY >= 0 else { return [] }
        func span(_ low: CGFloat, _ high: CGFloat, _ limit: Int) -> [Int] {
            let first = max(Int(max(low, 0) / step), 0), last = min(Int(max(high, 0) / step), limit - 1)
            guard first <= last else { return [] }
            return (first...last).filter { CGFloat($0) * step + side >= low }   // 只碰到間隔不算
        }
        let rows = (count + columns - 1) / columns
        let across = span(rect.minX, rect.maxX, columns)
        return span(rect.minY, rect.maxY, rows).flatMap { row in across.map { row * columns + $0 } }.filter { $0 < count }
    }
}

/// 可以點選、也可以按住 Shift 拖拉框選的格狀清單
struct MarqueeGrid<Cell: View>: View {
    let count: Int
    var allowsDrag: () -> Bool = { NSEvent.modifierFlags.contains(.shift) }
    let onClick: (Int) -> Void
    let onDragStart: () -> Void
    let onDrag: ([Int]) -> Void
    @ViewBuilder let cell: (Int, CGFloat) -> Cell

    @State private var start: CGPoint?
    @State private var box: CGRect?
    @StateObject private var scroller = EdgeScroller()
    private let padding: CGFloat = 20   // 留白也能起拖，太窄會不好抓

    var body: some View {
        GeometryReader { area in
            // 右側預留捲軸寬度
            let layout = GridLayout(width: area.size.width - padding * 2 - 16)
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(layout.side), spacing: GridLayout.spacing), count: layout.columns),
                          alignment: .leading, spacing: GridLayout.spacing) {
                    ForEach(0..<count, id: \.self) { cell($0, layout.side) }
                }
                .padding(padding)
                .frame(maxWidth: .infinity, minHeight: area.size.height, alignment: .topLeading)
                .background(ScrollMarker(scroller: scroller))
                .overlay(marquee, alignment: .topLeading)
                .contentShape(Rectangle())
                .gesture(drag(layout))
            }
        }
        .onDisappear { finish() }
    }

    @ViewBuilder private var marquee: some View {
        if let box = box {
            Rectangle().fill(Color.accentColor.opacity(0.2))
                .overlay(Rectangle().strokeBorder(Color.accentColor, lineWidth: 1))
                .frame(width: box.width, height: box.height)
                .offset(x: box.minX, y: box.minY)
                .allowsHitTesting(false)
        }
    }

    private func drag(_ layout: GridLayout) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                if box == nil {
                    guard hypot(value.translation.width, value.translation.height) > 4, allowsDrag() else { return }
                    start = value.startLocation
                    onDragStart()
                    scroller.begin { extend(to: $0, layout) }
                }
                extend(to: value.location, layout)
            }
            .onEnded { value in
                if box != nil {
                    extend(to: value.location, layout)
                } else if let index = layout.index(at: inGrid(value.location), count: count),
                          index == layout.index(at: inGrid(value.startLocation), count: count) {   // 手稍微滑動仍算點擊
                    onClick(index)
                }
                finish()
            }
    }

    /// 手勢座標包含外圍留白，換算成格子的座標
    private func inGrid(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x - padding, y: point.y - padding) }

    private func extend(to point: CGPoint, _ layout: GridLayout) {
        guard let start = start else { return }
        let rect = CGRect(x: min(start.x, point.x), y: min(start.y, point.y),
                          width: abs(start.x - point.x), height: abs(start.y - point.y))
        box = rect
        onDrag(layout.indices(in: rect.offsetBy(dx: -padding, dy: -padding), count: count))
    }

    private func finish() {
        scroller.end()
        start = nil
        box = nil
    }
}

/// 框選時滑鼠超出可見範圍就持續捲動
final class EdgeScroller: ObservableObject {
    weak var view: NSView?
    private var timer: Timer?

    func begin(_ onMove: @escaping (CGPoint) -> Void) {
        end()
        let timer = Timer(timeInterval: 0.03, repeats: true) { [weak self] _ in
            guard let self = self, let view = self.view, let window = view.window,
                  NSEvent.pressedMouseButtons & 1 == 1 else { return }
            let mouse = view.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
            let visible = view.visibleRect
            let distance = mouse.y < visible.minY ? mouse.y - visible.minY : max(mouse.y - visible.maxY, 0)
            guard distance != 0 else { return }
            let delta = min(max(distance, -30), 30)
            view.scrollToVisible(CGRect(x: visible.minX, y: delta < 0 ? visible.minY + delta : visible.maxY + delta - 1, width: 1, height: 1))
            onMove(view.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil))
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func end() {
        timer?.invalidate()
        timer = nil
    }
    deinit { timer?.invalidate() }
}

/// 放在格子背後，提供跟格子相同的座標
private struct ScrollMarker: NSViewRepresentable {
    let scroller: EdgeScroller
    final class Flipped: NSView { override var isFlipped: Bool { true } }

    func makeNSView(context: Context) -> NSView {
        let view = Flipped()
        scroller.view = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { scroller.view = view }
}
