import Foundation

// The official `AttachmentTileLayout` row shapes
// (`attachment-tiles-arrangement.md` §1, E). Three items is the only count
// with three shapes: the wide row sits on the side the official predicate
// selects, and when neither the first nor the last item is wide the grid
// falls through to two squares plus one trailing square (a leading Color
// filler aligns it with the right edge).
//
// The predicate body (`0x101895bf4`) is still U. This client reads the same
// `pixelSize` the tile draws with and treats "landscape" (`width > height`)
// as the wide hit; a file with no pixel size is never wide. That matches the
// evidence's acceptance rule ("no pixelSize → 2+1") and keeps the three
// official branches representable.
//
// This plan lives in Models (not Views) so ClientCore compiles it and the
// unit tests can pin the row shapes and the `+N` arithmetic without a hosted
// view. The tile views read the same value.
nonisolated enum CodeAttachmentGridPlan {
    nonisolated enum TileSize: Sendable {
        case square
        case wide
        case large
    }

    nonisolated struct Placement: Identifiable, Equatable, Sendable {
        let index: Int
        let size: TileSize
        /// `items.dropFirst(4).count` on the fourth tile, nil elsewhere
        /// (CLOSURE.md §1: `N = 总数 - 4`).
        let overflow: Int?

        var id: Int { index }

        /// The official `GridRow` is `(Color?) + AttachmentTile`: a leading
        /// filler pushes the 2+1 fallback's single square to the trailing
        /// edge, matching the user row's right alignment (the `edge` field is
        /// E; the filler side is I). Filler placements carry index -1.
        var isFiller: Bool { index < 0 }
    }

    /// The zero-based slot that carries the `+N` overlay when a grid
    /// overflows: the fourth tile (index 3).
    static let overflowTileIndex = 3
    /// The zero-based index of the first attachment hidden behind `+N`:
    /// 5+ attachments draw slots 0…3 and hide 4…count-1.
    static let overflowStartIndex = 4

    /// The [I] reading of the unresolved three-item predicate: a landscape
    /// pixel size selects the wide row; a missing/non-positive size does not.
    /// Kept here so the gate can pin the predicate without a hosted view.
    static func isWide(pixelSize: CGSize?) -> Bool {
        guard let pixelSize, pixelSize.width > 0, pixelSize.height > 0 else {
            return false
        }
        return pixelSize.width > pixelSize.height
    }

    static func rows(count: Int,
                     wideFirst: Bool = false,
                     wideLast: Bool = false) -> [[Placement]] {
        switch count {
        case ..<1:
            return []
        case 1:
            return [[Placement(index: 0, size: .large, overflow: nil)]]
        case 2:
            return [[square(0), square(1)]]
        case 3:
            if wideFirst {
                return [[wide(0)], [square(1), square(2)]]
            }
            if wideLast {
                return [[square(0), square(1)], [wide(2)]]
            }
            return [[square(0), square(1)], [filler, square(2)]]
        case 4:
            return [[square(0), square(1)], [square(2), square(3)]]
        default:
            return [[square(0), square(1)],
                    [square(2), Placement(index: overflowTileIndex,
                                           size: .square,
                                           overflow: count - overflowStartIndex)]]
        }
    }

    private static func square(_ index: Int) -> Placement {
        Placement(index: index, size: .square, overflow: nil)
    }

    private static func wide(_ index: Int) -> Placement {
        Placement(index: index, size: .wide, overflow: nil)
    }

    private static var filler: Placement {
        Placement(index: -1, size: .square, overflow: nil)
    }

    // MARK: - Overflow files

    /// The attachments the `+N` tile stands for: every item from
    /// `overflowStartIndex` to the end, in wire order. A grid of four or fewer
    /// has no hidden item and returns nil, so a plain four-tile row keeps
    /// opening its own fourth attachment. The caller shows the full message
    /// list starting at `overflowStartIndex`; this pin keeps the hidden tail
    /// enumerable and proves it is non-empty.
    @MainActor
    static func overflowFiles(
        files: [ChatMessageAttachment]
    ) -> [ChatMessageAttachment]? {
        overflowSlice(files)
    }

    /// Content-only flavour for the file and mixed grids, which draw
    /// `V2AttachmentContent` instead of the image cache's attachment.
    static func overflowFiles(
        files: [V2AttachmentContent]
    ) -> [V2AttachmentContent]? {
        overflowSlice(files)
    }

    private static func overflowSlice<Element>(_ files: [Element]) -> [Element]? {
        guard files.indices.contains(overflowStartIndex) else { return nil }
        return Array(files[overflowStartIndex...])
    }
}
