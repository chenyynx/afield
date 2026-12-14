import Foundation
import SwiftUI
import UIKit

// The Code page's user-attachment image grid, drawn outside the text bubble.
//
// Every value here comes from CLOSURE.md §1 (Claude iOS 1.261005.20): square
// 140x140, wide 288x140, one large tile capped at 200x200 with its aspect
// clamped to 2/3-3/2, 8 pt grid spacing, 14 pt continuous corners, and the
// count-only layout rule (1 large / 2 squares / 2x2 / first four with `+N` on
// the fourth). Three items has three official shapes: wide on top, wide on
// the bottom, or 2+1 squares when the predicate hits neither end. The geometry
// is shared with the height measurer through `CodeAttachmentLayout`, so the
// first fit and the settled row cannot disagree.

/// The official `AttachmentDisplayState` (CLOSURE.md §1, CORRECTIONS #85):
/// only `complete` and `displayOnly` draw no overlay; `inFlight` adds the ring,
/// `failed` adds the warning glyph, and `unopenable` keeps the plain scrim.
nonisolated enum CodeAttachmentDisplayState: Equatable, Sendable {
    case inFlight
    case complete
    case failed
    case unopenable
    case displayOnly
}

/// The tile geometry every attachment surface draws with. Sizes come from
/// `CodeAttachmentLayout` (the measurer's source of truth); the 14 pt
/// continuous corner is CLOSURE.md §1 (E) but has no counterpart there yet.
nonisolated enum CodeAttachmentTileMetrics {
    static let cornerRadius: CGFloat = 14
    static let square = CGSize(width: CodeAttachmentLayout.squareSide,
                               height: CodeAttachmentLayout.squareSide)
    static let wide = CGSize(width: CodeAttachmentLayout.wideWidth,
                             height: CodeAttachmentLayout.squareSide)
    /// A file has no pixel size, so the official card is the square 140 pt
    /// tile (verified from the device screenshots: the single-file card is
    /// 140x140, not the image `large` box).
    static let largeFile = CGSize(width: CodeAttachmentLayout.squareSide,
                                  height: CodeAttachmentLayout.squareSide)
}

/// The code-card hairline shared by image tiles and the file card/preview:
/// `rgba(0.118,0.118,0.114,0.3)` light / `rgba(0.882,0.878,0.851,0.3)` dark,
/// drawn at one physical pixel. pp confirmed on the device that the official
/// image tile shows this line on light images; the all-black Code screenshot
/// cannot distinguish it from the image's own antialiased edge
/// (CORRECTIONS #103).
nonisolated enum CodeAttachmentHairline {
    static let color = CodePageTheme.SchemeColor(
        light: Color(.sRGB, red: 0.118, green: 0.118, blue: 0.114, opacity: 0.3),
        dark: Color(.sRGB, red: 0.882, green: 0.878, blue: 0.851, opacity: 0.3))
}

/// The shared official tile grid: `Grid(alignment: .center)` with 8 pt
/// spacing, pinned to the trailing edge of the row content (CLOSURE.md §1/§4).
struct CodeAttachmentGrid<Content: View>: View {
    let rows: [[CodeAttachmentGridPlan.Placement]]
    let content: (CodeAttachmentGridPlan.Placement) -> Content

    /// The memberwise initializer would not carry the builder attribute into
    /// the closure parameter, so the `if` inside a tile closure is only legal
    /// through this explicit builder parameter.
    init(rows: [[CodeAttachmentGridPlan.Placement]],
         @ViewBuilder content: @escaping (CodeAttachmentGridPlan.Placement) -> Content) {
        self.rows = rows
        self.content = content
    }

    var body: some View {
        Grid(alignment: .center,
             horizontalSpacing: CodeAttachmentLayout.tileSpacing,
             verticalSpacing: CodeAttachmentLayout.tileSpacing) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    ForEach(row) { placement in
                        if placement.isFiller {
                            // The filler must own exactly the square slot. A
                            // bare `Color.clear` is flexible, so the grid hands
                            // it the row's spare width; that widens its column
                            // and, with `.center` alignment, pushes the two
                            // squares of the 2+1 row apart (device: 39 pt
                            // horizontal gap against the 8 pt vertical one).
                            Color.clear
                                .frame(width: CodeAttachmentLayout.squareSide,
                                       height: CodeAttachmentLayout.squareSide)
                        } else {
                            content(placement)
                                // The wide tile occupies the two square
                                // columns, so its row is 288 pt wide, not
                                // 288 + 140 (CLOSURE.md §1).
                                .gridCellColumns(placement.size == .wide ? 2 : 1)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// One message's image attachments, in the official grid shape.
struct CodeAttachmentTiles: View {
    let files: [ChatMessageAttachment]
    var state: (V2AttachmentContent) -> CodeAttachmentDisplayState = { _ in .complete }
    var onAttachment: (V2AttachmentContent, UIImage?) -> Void = { _, _ in }
    /// A tap on the `+N` tile: the message's complete attachment list and
    /// `CodeAttachmentGridPlan.overflowStartIndex`, so the page can show all
    /// of them. nil keeps the old four-tile tap (open the fourth image).
    var onOverflow: (([V2AttachmentContent], Int) -> Void)? = nil
    var loadThumbnail: (V2AttachmentContent) async throws -> Data? = { _ in nil }

    var body: some View {
        let rows = CodeAttachmentGridPlan.rows(count: files.count,
                                               wideFirst: isWide(files.first),
                                               wideLast: isWide(files.last))
        CodeAttachmentGrid(rows: rows) { placement in
            // Fillers are drawn by the grid itself; this closure only sees real
            // tiles.
            if files.indices.contains(placement.index) {
                CodeAttachmentImageTile(
                    file: files[placement.index],
                    placement: placement,
                    state: state(files[placement.index].content),
                    onAttachment: onAttachment,
                    onOverflowTap: overflowTap(for: placement),
                    loadThumbnail: loadThumbnail)
            }
        }
    }

    /// The `+N` tile's tap target. nil for every ordinary tile, so a four-item
    /// grid keeps opening its own fourth image.
    private func overflowTap(
        for placement: CodeAttachmentGridPlan.Placement
    ) -> (() -> Void)? {
        guard let onOverflow,
              placement.overflow != nil,
              CodeAttachmentGridPlan.overflowFiles(files: files) != nil
        else { return nil }
        return {
            onOverflow(files.map(\.content),
                       CodeAttachmentGridPlan.overflowStartIndex)
        }
    }

    /// The official three-item predicate is U (`0x101895bf4`); "landscape"
    /// is the natural reading of the wide row. A missing size is not wide,
    /// which sends three files (and three size-less images) to the 2+1
    /// branch the evidence records.
    private func isWide(_ file: ChatMessageAttachment?) -> Bool {
        guard let file else { return false }
        let size = file.previewPixelSize ?? file.content.serverPixelSize
        return CodeAttachmentGridPlan.isWide(pixelSize: size)
    }
}

/// One image tile: the decoded thumbnail cropped to the tile box, the state
/// overlay, and the `+N` count on the fourth tile when the grid overflows.
struct CodeAttachmentImageTile: View {
    let file: ChatMessageAttachment
    let placement: CodeAttachmentGridPlan.Placement
    let state: CodeAttachmentDisplayState
    let onAttachment: (V2AttachmentContent, UIImage?) -> Void
    /// Set on the tile that carries `+N`: a tap opens the message's whole
    /// attachment set instead of the fourth image alone.
    let onOverflowTap: (() -> Void)?
    let loadThumbnail: (V2AttachmentContent) async throws -> Data?

    /// Explicit because the private `@State` fields would otherwise make the
    /// memberwise initializer private; the mixed image+file grid in
    /// `CodeAttachmentRow` builds these tiles from another file.
    init(file: ChatMessageAttachment,
         placement: CodeAttachmentGridPlan.Placement,
         state: CodeAttachmentDisplayState,
         onAttachment: @escaping (V2AttachmentContent, UIImage?) -> Void,
         onOverflowTap: (() -> Void)? = nil,
         loadThumbnail: @escaping (V2AttachmentContent) async throws -> Data?) {
        self.file = file
        self.placement = placement
        self.state = state
        self.onAttachment = onAttachment
        self.onOverflowTap = onOverflowTap
        self.loadThumbnail = loadThumbnail
    }

    @State private var image: UIImage?
    @State private var loadFailed = false
    @State private var retry = 0
    /// The request whose bytes produced `image`. A hosted cell can be
    /// reconfigured for a different message at the same placement index, so
    /// the tile must reload when the file key changes instead of keeping the
    /// previous row's image (`image != nil` alone cannot tell them apart).
    @State private var loadedRequest: Request?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    private var tileSize: CGSize {
        switch placement.size {
        case .square:
            return CodeAttachmentTileMetrics.square
        case .wide:
            return CodeAttachmentTileMetrics.wide
        case .large:
            // The large slot is a 200 pt box with the image's aspect clamped
            // to 2/3-3/2; a missing size reads as 4:3 (CLOSURE.md §1). The
            // measurer uses the same function, so the box cannot change after
            // the first frame.
            let height = CodeAttachmentLayout.largeImageHeight(pixelSize: sourcePixelSize)
            let aspect = layoutAspectRatio
            return CGSize(width: height * aspect, height: height)
        }
    }

    /// A locally decoded preview size wins over the server's metadata: it is
    /// the exact size of the bytes this tile draws (CLOSURE.md §1, task §3.4).
    private var sourcePixelSize: CGSize? {
        file.previewPixelSize ?? file.content.serverPixelSize
    }

    private var layoutAspectRatio: CGFloat {
        guard let size = sourcePixelSize, size.width > 0, size.height > 0 else {
            return CodeAttachmentLayout.defaultImageAspect
        }
        return min(max(size.width / size.height,
                       CodeAttachmentLayout.minimumImageAspect),
                   CodeAttachmentLayout.maximumImageAspect)
    }

    private var accessibilityLabel: Text {
        // Keep the file name as the label even when the tile failed. The
        // card's `upload_failed` key is E, but the tile-overlay's own key is
        // U (`attachment-badge-failure-deep.md` §3.3 note); the failure goes
        // into the value so the only identifying text is not discarded.
        Text(verbatim: file.content.name ?? String(localized: "图片附件"))
    }

    private var accessibilityValue: Text {
        if state == .failed {
            return Text(verbatim: String(localized: "upload_failed"))
        }
        // The count overlay is decorative for VoiceOver; the tile itself has
        // to say that more attachments are behind it.
        if let overflow = placement.overflow {
            return Text(verbatim: String(localized: "还有 \(overflow) 个附件"))
        }
        return Text(verbatim: "")
    }

    private var accessibilityHint: Text {
        placement.overflow == nil
            ? Text(verbatim: "")
            : Text(verbatim: String(localized: "查看全部附件"))
    }

    var body: some View {
        Button(action: handleTap) {
            ZStack {
                // [I] The official loading placeholder is not in CLOSURE.md;
                // the tinted fill only keeps the tile visible before decode.
                Color(.secondarySystemFill)
                if let image {
                    Image(uiImage: image)
                        // CLOSURE.md §1 / CORRECTIONS #80: resizable
                        // stretchy + aspectRatio + Rectangle crop, centered,
                        // contentMode fill.
                        .resizable(resizingMode: .stretch)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: tileSize.width, height: tileSize.height)
                        .clipped()
                }
                // The official tile chooses one overlay: a grid that
                // overflows uses `TileCountOverlay` (which carries its own
                // status child), not the state overlay plus a separate +N.
                // Official device screenshots 2026-12-04: the overflow tile
                // sits under a black 0.4 scrim (page 248 -> 149 sampled),
                // uploading or not; the ring (in flight) stacks above +N.
                if let overflow = placement.overflow {
                    ZStack {
                        Color.black.opacity(0.4)
                        CodeAttachmentCountOverlay(count: overflow, state: state)
                    }
                } else {
                    CodeAttachmentStateOverlay(state: state)
                }
            }
            .frame(width: tileSize.width, height: tileSize.height)
            .clipShape(RoundedRectangle(cornerRadius: CodeAttachmentTileMetrics.cornerRadius,
                                        style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: CodeAttachmentTileMetrics.cornerRadius,
                                 style: .continuous)
                    .strokeBorder(CodeAttachmentHairline.color.resolved(for: colorScheme),
                                  lineWidth: 1 / displayScale)
            )
            .contentShape(RoundedRectangle(cornerRadius: CodeAttachmentTileMetrics.cornerRadius,
                                           style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue)
        .accessibilityHint(accessibilityHint)
        .task(id: request) { await load() }
    }

    private var request: Request {
        // `previewVersion` lets a preview that lands in the cache after a
        // failed load re-run the task by itself.
        Request(key: file.content.cacheKey,
                retry: retry,
                previewVersion: file.previewVersion,
                maxPixelSize: ChatImageThumbnail.maximumPixelSize(
                    for: tileSize, displayScale: displayScale))
    }

    private func handleTap() {
        // The overflow tile is a doorway to the whole set, not a retry button:
        // its thumbnail is decorative, and the hidden items are unreachable
        // anywhere else.
        if let onOverflowTap {
            onOverflowTap()
            return
        }
        if loadFailed && image == nil {
            loadFailed = false
            retry += 1
        } else {
            onAttachment(file.content, image)
        }
    }

    private func load() async {
        let current = request
        guard loadedRequest != current else { return }
        if loadedRequest?.key != current.key {
            image = nil
            loadFailed = false
        }
        do {
            let sourceData: Data
            if let previewData = file.previewData {
                sourceData = previewData
            } else {
                guard let data = try await loadThumbnail(file.content) else {
                    loadFailed = true
                    loadedRequest = current
                    return
                }
                sourceData = data
            }
            let maxPixelSize = current.maxPixelSize
            let data = await Task.detached(priority: .utility) {
                ChatImageThumbnail.make(data: sourceData, maxPixelSize: maxPixelSize) ?? sourceData
            }.value
            guard !Task.isCancelled else { return }
            let decoded = UIImage(data: data)
            image = decoded
            loadFailed = decoded == nil
            loadedRequest = current
        } catch {
            if !Task.isCancelled {
                loadFailed = true
                loadedRequest = current
            }
        }
    }

    private struct Request: Equatable {
        let key: String
        let retry: Int
        let previewVersion: Int
        let maxPixelSize: Int
    }
}

/// The `+N` overlay (`TileCountOverlay`). Its body is a VStack of a status
/// child and the count text with 4 pt spacing
/// (`attachment-tiles-overlay.md` §一屏: `VStack<TupleView<
/// _ConditionalContent<ProgressView…, Anthropicon…>, Text>>`, spacing 4.0).
/// The count text is white, 20 pt / 500 / 28 pt line height in Anthropic
/// Sans, always signed through `IntegerFormatStyle`. The overlay has no
/// scrim of its own (CLOSURE.md §1, CORRECTIONS #78); the tile under it puts
/// the black 0.4 scrim (device screenshots 2026-12-04).
///
/// The non-in-flight status child is U; this client keeps the ring for
/// `.inFlight`, the warning glyph for `.failed`, and leaves the other states
/// text-only instead of inventing an icon.
struct CodeAttachmentCountOverlay: View {
    let count: Int
    var state: CodeAttachmentDisplayState = .complete

    @ScaledMetric(relativeTo: .title3) private var fontSize: CGFloat = 20
    @ScaledMetric(relativeTo: .title3) private var lineHeight: CGFloat = 28

    var body: some View {
        VStack(spacing: 4) {
            status
            Text(verbatim: Self.text(count))
                .font(Font(MarkdownFontFactory.font(name: CodePageTheme.sansFontName,
                                                    size: fontSize, weight: 500)))
                .foregroundStyle(.white)
                .frame(height: lineHeight)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var status: some View {
        switch state {
        case .inFlight:
            CodeAttachmentUploadRing()
        case .failed:
            AnthropiconView(name: "anthropicon.warning", size: .large)
                .foregroundStyle(.white)
        case .complete, .displayOnly, .unopenable:
            EmptyView()
        }
    }

    /// `+N`, not `N`: the official number style always displays the sign
    /// (CLOSURE.md §1: E).
    static func text(_ count: Int) -> String {
        var style = IntegerFormatStyle<Int>.number
        style = style.sign(strategy: .always(includingZero: true))
        return count.formatted(style)
    }
}

/// The official state scrim. `inFlight`, `failed` and `unopenable` paint
/// `Color.black.opacity(0.5)`; `failed` adds the warning glyph; `complete` and
/// `displayOnly` draw nothing (CLOSURE.md §1, CORRECTIONS #85).
struct CodeAttachmentStateOverlay: View {
    let state: CodeAttachmentDisplayState

    var body: some View {
        switch state {
        case .complete, .displayOnly:
            EmptyView()
        case .inFlight:
            ZStack {
                scrim
                CodeAttachmentUploadRing()
            }
        case .failed:
            ZStack {
                scrim
                AnthropiconView(name: "anthropicon.warning", size: .large)
                    .foregroundStyle(.white)
            }
        case .unopenable:
            scrim
        }
    }

    private var scrim: some View {
        Color.black.opacity(0.5)
    }
}

/// The in-flight indicator: a 24 pt ring, 3 pt stroke, white on a 0.3 white
/// track (CLOSURE.md §1: 上传态).
private struct CodeAttachmentUploadRing: View {
    @State private var spinning = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.3), lineWidth: 3)
            Circle()
                .trim(from: 0, to: 0.25)
                .stroke(Color.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(spinning ? 360 : 0))
                .animation(.linear(duration: 1).repeatForever(autoreverses: false),
                           value: spinning)
        }
        .frame(width: 24, height: 24)
        .onAppear { spinning = true }
        .accessibilityHidden(true)
    }
}
