import SwiftUI

/// Dot-matrix sharks behind the sign-in screen.
///
/// The motion is baked into `LoginShark.bin` (raw-deflate): a header
/// `SHK1, frames, rows, cols` (UInt16 LE) followed, per frame, by a cell
/// count, the cell indices (UInt16 LE) and one ink level 1...15 per cell.
/// Frames play at 30 fps and loop seamlessly: the last frames of a pass
/// cross-dissolve into the first frames of the next, so there is no pause,
/// blank or jump between passes.
struct LoginSharkView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var frames: LoginSharkFrames?
    @State private var start = Date()

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                RadialGradient(
                    colors: [poolColor, poolColor.opacity(0)],
                    center: .center,
                    startRadius: 0,
                    endRadius: proxy.size.width * 0.62
                )
                if let frames {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { context in
                        Canvas(rendersAsynchronously: true) { canvas, size in
                            draw(frames, in: &canvas, size: size, at: context.date)
                        }
                    }
                }
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .task {
            guard frames == nil else { return }
            let loaded = await Task.detached(priority: .userInitiated) { LoginSharkFrames.load() }.value
            start = Date()
            frames = loaded
        }
    }

    private var poolColor: Color {
        colorScheme == .dark ? Color(red: 0.06, green: 0.10, blue: 0.12) : Color(red: 0.92, green: 0.96, blue: 0.965)
    }

    private var inkTop: Color {
        colorScheme == .dark ? Color(red: 0.55, green: 0.70, blue: 0.85) : Color(red: 24 / 255, green: 52 / 255, blue: 92 / 255)
    }

    private var inkBottom: Color {
        colorScheme == .dark ? Color(red: 0.45, green: 0.80, blue: 0.82) : Color(red: 20 / 255, green: 104 / 255, blue: 116 / 255)
    }

    private static let fps = 30.0
    /// Frames over which the end of one pass dissolves into the start of the
    /// next, so the loop has no gap, no blank and no visible seam.
    private static let blendFrames = 48
    private static let introFade = 1.2

    private func draw(_ frames: LoginSharkFrames, in canvas: inout GraphicsContext, size: CGSize, at date: Date) {
        let blend = min(Self.blendFrames, frames.count / 3)
        let period = frames.count - blend
        let elapsed = reduceMotion ? 0 : date.timeIntervalSince(start)
        let f = reduceMotion ? period / 2 : Int(elapsed * Self.fps) % period
        // Only the very first appearance fades in from nothing.
        let intro = reduceMotion ? 1 : Self.smooth(elapsed / Self.introFade)

        var layers: [(index: Int, alpha: Double)] = []
        if f < blend {
            let w = Self.smooth(Double(f) / Double(blend))
            layers.append((f + period, (1 - w) * intro))
            layers.append((f, w * intro))
        } else {
            layers.append((f, intro))
        }

        for layer in layers where layer.alpha > 0.01 {
            drawFrame(layer.index, of: frames, alpha: layer.alpha, in: &canvas, size: size)
        }
    }

    private func drawFrame(_ index: Int, of frames: LoginSharkFrames, alpha envelope: Double, in canvas: inout GraphicsContext, size: CGSize) {
        let cellW = size.width / CGFloat(frames.cols)
        let cellH = cellW * 1.5025
        let contentH = cellH * CGFloat(frames.rows)
        let originY = (size.height - contentH) / 2
        let dotW = cellW * 0.78, dotH = cellH * 0.8, radius = cellW * 0.32

        var paths = [Path](repeating: Path(), count: 16)
        frames.forEachCell(in: index) { cell, level in
            let row = cell / frames.cols, col = cell % frames.cols
            let rect = CGRect(
                x: CGFloat(col) * cellW + (cellW - dotW) / 2,
                y: originY + CGFloat(row) * cellH + (cellH - dotH) / 2,
                width: dotW,
                height: dotH
            )
            paths[level].addRoundedRect(in: rect, cornerSize: CGSize(width: radius, height: radius))
        }
        let shading = GraphicsContext.Shading.linearGradient(
            Gradient(colors: [inkTop, inkBottom]),
            startPoint: CGPoint(x: 0, y: originY),
            endPoint: CGPoint(x: 0, y: originY + contentH)
        )
        for level in 1..<16 where !paths[level].isEmpty {
            var layer = canvas
            layer.opacity = Double(level) / 15 * envelope
            layer.fill(paths[level], with: shading)
        }
    }

    private static func smooth(_ x: Double) -> Double {
        let t = min(max(x, 0), 1)
        return t * t * (3 - 2 * t)
    }
}

struct LoginSharkFrames: Sendable {
    let count: Int
    let rows: Int
    let cols: Int
    /// Start of each frame in `cells` / `levels`, plus one end marker.
    private let offsets: [Int]
    private let cells: [UInt16]
    private let levels: [UInt8]

    func forEachCell(in frame: Int, _ body: (Int, Int) -> Void) {
        for i in offsets[frame]..<offsets[frame + 1] {
            body(Int(cells[i]), Int(min(levels[i], 15)))
        }
    }

    static func load() -> LoginSharkFrames? {
        guard let url = Bundle.main.url(forResource: "LoginShark", withExtension: "bin"),
              let packed = try? Data(contentsOf: url),
              let raw = try? (packed as NSData).decompressed(using: .zlib) as Data
        else { return nil }
        return parse(raw)
    }

    static func parse(_ data: Data) -> LoginSharkFrames? {
        let bytes = [UInt8](data)
        guard bytes.count >= 10, bytes[0...3].elementsEqual(Array("SHK1".utf8)) else { return nil }
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        let count = u16(4), rows = u16(6), cols = u16(8)
        guard count > 0, rows > 0, cols > 0, rows * cols <= Int(UInt16.max) + 1 else { return nil }
        var offsets = [0]
        var cells: [UInt16] = []
        var levels: [UInt8] = []
        var p = 10
        for _ in 0..<count {
            guard p + 2 <= bytes.count else { return nil }
            let n = u16(p); p += 2
            guard p + n * 3 <= bytes.count else { return nil }
            for i in 0..<n {
                let cell = u16(p + i * 2)
                guard cell < rows * cols else { return nil }
                cells.append(UInt16(cell))
            }
            p += n * 2
            levels.append(contentsOf: bytes[p..<(p + n)])
            p += n
            offsets.append(cells.count)
        }
        return LoginSharkFrames(count: count, rows: rows, cols: cols, offsets: offsets, cells: cells, levels: levels)
    }
}
