import SwiftUI
import UIKit

// The sheet a `+N` tile opens: every attachment of one message, in wire
// order, landed on the first item the timeline hid behind the count. The
// grid can only draw four slots, so without this sheet items 5…N had no
// entry point at all even though the agent received them.
//
// The tiles are the timeline's own (`CodeAttachmentImageTile` /
// `CodeFileTile`), so the sheet inherits their thumbnail loading, the file
// card and the hairline tokens instead of introducing a second gallery
// style. The page presents this sheet (the adapter only forwards the tap, so
// a streaming reconfigure that rebuilds a hosted cell cannot dismiss it).
// Tapping an item closes the sheet and hands the file back to the page,
// which opens the existing single-file viewer (`AttachmentImageViewerSheet`
// / QuickLook) — no second viewer is built here.

/// The page's request for one message's collection sheet: the row reports the
/// tap, the page owns the presentation.
struct AttachmentOverflowRequest: Identifiable {
    let id = UUID()
    let files: [V2AttachmentContent]
    let startIndex: Int
}

struct AttachmentOverflowSheet: View {
    let files: [V2AttachmentContent]
    /// The first attachment behind the tapped `+N` (zero-based).
    let startIndex: Int
    var loadThumbnail: (V2AttachmentContent) async throws -> Data? = { _ in nil }
    /// One item picked. The presenter opens it only after this sheet is gone,
    /// so the page's own viewer presents from its host.
    var onOpen: (V2AttachmentContent, UIImage?) -> Void = { _, _ in }

    @Environment(\.dismiss) private var dismiss

    private static let padding: CGFloat = 16
    /// One 140 pt card per attachment, centred; the same size the grid's
    /// square slots draw.
    private static let columns = [
        GridItem(.adaptive(minimum: CodeAttachmentTileMetrics.square.width,
                           maximum: CodeAttachmentTileMetrics.square.width),
                 spacing: CodeAttachmentLayout.tileSpacing)
    ]

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Self.columns,
                              alignment: .center,
                              spacing: CodeAttachmentLayout.tileSpacing) {
                        ForEach(Array(files.enumerated()), id: \.offset) { index, file in
                            cell(file)
                                .id(index)
                        }
                    }
                    .padding(Self.padding)
                }
                .task {
                    guard files.indices.contains(startIndex) else { return }
                    // A LazyVGrid has not necessarily instantiated the target
                    // cell on the first turn, so give layout a beat before
                    // asking it to scroll. The list is ≤9 items, so a short
                    // delay is cheaper than a retry loop.
                    try? await Task.sleep(for: .milliseconds(80))
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(startIndex, anchor: .center)
                }
            }
            .navigationTitle(Text(verbatim: String(localized: "全部附件")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { SheetCloseToolbar { dismiss() } }
        }
        .appSheetPresentation(.expanded)
    }

    @ViewBuilder private func cell(_ file: V2AttachmentContent) -> some View {
        if file.isImage {
            CodeAttachmentImageTile(
                file: ChatMessageAttachment(
                    id: file.fileId ?? file.cacheKey,
                    content: file,
                    previewData: nil,
                    previewPixelSize: file.serverPixelSize,
                    previewVersion: 0),
                placement: CodeAttachmentGridPlan.Placement(index: 0,
                                                            size: .square,
                                                            overflow: nil),
                state: .complete,
                onAttachment: { content, image in onOpen(content, image) },
                loadThumbnail: loadThumbnail)
        } else {
            CodeFileTile(file: file,
                         size: CodeAttachmentTileMetrics.square,
                         onOpen: { content, image in onOpen(content, image) })
        }
    }
}
