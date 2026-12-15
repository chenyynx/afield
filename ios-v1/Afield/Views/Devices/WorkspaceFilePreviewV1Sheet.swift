import PDFKit
import QuickLook
import SwiftUI
import UIKit
import WebKit

/// Native preview for v1 device files. Text/code/markdown render in-app
/// (markdown styled, code monospaced with optional line highlight), images
/// zoom, PDFs use PDFKit and SVG loads in a local WebView; media, archives and
/// other formats hand off to the system QuickLook preview with share/reload
/// fallback. Works offline with the same states as the legacy Web preview.
struct WorkspaceFilePreviewV1Sheet: View {
    let connectorId: String
    let root: String
    let path: String
    let service: V2WorkspaceFilesService
    var session: V2SessionModel?
    var location: SessionFileReference? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var phase: Phase = .loading
    @State private var attempt = 0
    @State private var downloadedFile: WorkspaceDownloadedFile?
    @State private var shareFile: WorkspaceDownloadedFile?
    @State private var quickLookURL: URL?
    @State private var isSharing = false

    struct TextPreview: Equatable {
        let content: String
        let markdown: Bool
        let truncated: Bool
    }

    private enum Phase {
        case loading
        case text(TextPreview)
        case image(UIImage)
        case pdf(URL)
        case svg(URL)
        case unsupported(URL)
        case failed(String)
    }

    private let textPreviewByteLimit = 1_048_576

    private var name: String {
        (path.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
    }

    private var fileExtension: String { (name as NSString).pathExtension.lowercased() }

    private var canRead: Bool {
        guard let session else { return true }
        return session.isValid && session.network.availability != .offline
            && session.metadata?.connectorStatus == .online
    }

    private var isLoading: Bool {
        if case .loading = phase { return true }
        return false
    }

    private var hasContent: Bool {
        switch phase {
        case .loading, .failed: return false
        default: return true
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(uiColor: CodePageTheme.pageBackgroundUIColor).ignoresSafeArea()
                content
            }
            .navigationTitle(name.isEmpty ? String(localized: "文件预览") : name)
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !canRead, hasContent {
                    Text(String(localized: "设备或网络已离线，恢复连接后可重新加载。"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(12)
                        .frame(maxWidth: .infinity)
                        .background(.regularMaterial)
                }
            }
            .toolbar {
                if isSharing {
                    ToolbarItem(placement: .topBarLeading) {
                        ProgressView().accessibilityLabel(String(localized: "正在下载"))
                    }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button(String(localized: "重新加载"), appSymbol: "arrow.clockwise") {
                        attempt += 1
                    }
                    .disabled(!canRead || isLoading)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await share() }
                    } label: {
                        Label(String(localized: "分享"), systemImage: "square.and.arrow.up")
                    }
                    .disabled(!canRead || isLoading || isSharing)
                }
                SheetCloseToolbar { dismiss() }
            }
        }
        .appSheetPresentation(.expanded)
        .sheet(item: $shareFile) { file in
            WorkspaceFileActivitySheet(file: file) { _ in shareFile = nil }
        }
        .quickLookPreview($quickLookURL)
        .task(id: "\(attempt):\(canRead)") {
            guard canRead else { return }
            await load()
        }
    }

    @ViewBuilder private var content: some View {
        if !canRead, !hasContent {
            FullScreenEmptyState.offline { attempt += 1 }
        } else {
            switch phase {
            case .loading:
                ProgressView(String(localized: "加载预览…"))
                    .padding(20)
                    .background(.regularMaterial, in: .rect(cornerRadius: 18))
            case let .failed(message):
                FullScreenEmptyState(
                    icon: "anthropicon.warning",
                    title: String(localized: "无法预览文件"),
                    message: message,
                    onRetry: canRead ? { attempt += 1 } : nil
                )
            case let .text(preview):
                VStack(spacing: 0) {
                    if preview.markdown {
                        markdownView(preview.content)
                    } else {
                        WorkspaceFilePlainTextPreview(text: preview.content, line: location?.line)
                    }
                    if preview.truncated {
                        Text(String(localized: "已截断"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity)
                            .background(.regularMaterial)
                    }
                }
            case let .image(image):
                WikiZoomableImage(image: image)
                    .ignoresSafeArea(edges: .bottom)
            case let .pdf(url):
                WorkspaceFilePDFPreview(url: url)
                    .ignoresSafeArea(edges: .bottom)
            case let .svg(url):
                WorkspaceFileLocalWebPreview(url: url)
                    .ignoresSafeArea(edges: .bottom)
            case .unsupported:
                unsupportedView
            }
        }
    }

    @ViewBuilder private func markdownView(_ content: String) -> some View {
        if let attributed = try? AttributedString(
            markdown: content,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .full)
        ) {
            ScrollView {
                Text(attributed)
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 24)
            }
        } else {
            WorkspaceFilePlainTextPreview(text: content, line: location?.line)
        }
    }

    private var unsupportedView: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 0)
            Image(systemName: "doc")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)
            VStack(spacing: 6) {
                Text(name)
                    .font(.system(size: 17, weight: .medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(String(localized: "这种文件暂不支持在应用内预览。"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: 12) {
                if downloadedFile != nil {
                    Button {
                        shareFile = downloadedFile
                    } label: {
                        Label(String(localized: "其他打开方式…"), systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                }
                if case let .unsupported(url) = phase {
                    Button {
                        quickLookURL = url
                    } label: {
                        Label(String(localized: "预览"), systemImage: "eye")
                    }
                    .buttonStyle(.bordered)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func load() async {
        phase = .loading
        let kind = WikiFileKind(name: name)
        let isSVG = fileExtension == "svg"
        if (kind == .text || kind == .markdown), !isSVG {
            do {
                let response = try await service.readText(
                    connectorId: connectorId,
                    root: root,
                    path: path,
                    maxBytes: textPreviewByteLimit
                )
                try Task.checkCancellation()
                guard !response.binary else {
                    await loadDownloaded(kind: kind, isSVG: isSVG)
                    return
                }
                downloadedFile = nil
                phase = .text(TextPreview(
                    content: response.content,
                    markdown: kind == .markdown,
                    truncated: response.truncated
                ))
                return
            } catch {
                if !Task.isCancelled {
                    phase = .failed(error.localizedDescription)
                }
                return
            }
        }
        await loadDownloaded(kind: kind, isSVG: isSVG)
    }

    private func loadDownloaded(kind: WikiFileKind, isSVG: Bool) async {
        do {
            let entry = V2WorkspaceEntry(
                name: name, path: path, type: "file", size: nil, modifiedAt: nil
            )
            let file = try await service.download(connectorId: connectorId, root: root, entry: entry)
            try Task.checkCancellation()
            downloadedFile = file
            if isSVG {
                phase = .svg(file.url)
                return
            }
            switch kind {
            case .image:
                if let image = UIImage(contentsOfFile: file.url.path) {
                    phase = .image(image)
                } else {
                    phase = .unsupported(file.url)
                    quickLookURL = file.url
                }
            case .pdf:
                phase = .pdf(file.url)
            default:
                phase = .unsupported(file.url)
                quickLookURL = file.url
            }
        } catch {
            if !Task.isCancelled {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func share() async {
        if let downloadedFile {
            shareFile = downloadedFile
            return
        }
        isSharing = true
        defer { isSharing = false }
        do {
            let entry = V2WorkspaceEntry(
                name: name, path: path, type: "file", size: nil, modifiedAt: nil
            )
            let file = try await service.download(connectorId: connectorId, root: root, entry: entry)
            try Task.checkCancellation()
            downloadedFile = file
            shareFile = file
        } catch {
            if !Task.isCancelled {
                phase = .failed(error.localizedDescription)
            }
        }
    }
}

// MARK: - Plain text / code

private struct WorkspaceFilePlainTextPreview: UIViewRepresentable {
    let text: String
    let line: Int?

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = true
        view.backgroundColor = .clear
        view.dataDetectorTypes = []
        view.textContainerInset = UIEdgeInsets(top: 14, left: 14, bottom: 24, right: 14)
        view.alwaysBounceVertical = true
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: UIFont.monospacedSystemFont(ofSize: 13, weight: .regular),
                .foregroundColor: UIColor.label,
            ]
        )
        var scrollTarget: NSRange?
        if let line, let range = Self.lineRange(in: text, line: line) {
            attributed.addAttribute(
                .backgroundColor,
                value: UIColor.systemYellow.withAlphaComponent(0.22),
                range: range
            )
            scrollTarget = range
        }
        view.attributedText = attributed
        if let scrollTarget {
            DispatchQueue.main.async {
                view.scrollRangeToVisible(scrollTarget)
            }
        }
    }

    static func lineRange(in text: String, line: Int) -> NSRange? {
        guard line > 0 else { return nil }
        let ns = text as NSString
        var current = 1
        var location = 0
        while current < line, location < ns.length {
            let range = ns.lineRange(for: NSRange(location: location, length: 0))
            location = NSMaxRange(range)
            current += 1
        }
        guard current == line, location < ns.length else { return nil }
        return ns.lineRange(for: NSRange(location: location, length: 0))
    }
}

// MARK: - PDF / SVG

private struct WorkspaceFilePDFPreview: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = .systemBackground
        view.document = PDFDocument(url: url)
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {}
}

private struct WorkspaceFileLocalWebPreview: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}
}
