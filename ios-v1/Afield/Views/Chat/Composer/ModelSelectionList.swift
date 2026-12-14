import SwiftUI

/// The model list shared by the add-to-chat sheet's "模型" page. Rows carry a
/// subtitle and a selection checkmark (round30 §3.5). The reasoning effort
/// lives on the sheet's own model card, not here — see `EffortSelectionList`.
///
/// Order (pp 2026-12-07): pinned models first, then the most recently chosen,
/// then the catalog's own order for models never chosen. The order is taken
/// when the page opens and kept while it is up, so pinning a row does not move
/// it under the finger; it takes its place the next time. See
/// `ModelPickerMemory`.
///
/// A pin tap changes only this page's state; storage is written when the page
/// goes away. Any UserDefaults write invalidates every `@AppStorage` holder
/// (see `ShellTabSettings`), and the composer that presents this sheet holds
/// several (`ChatComposerDock`, `ChatComposer`, `SessionChatView`, the app
/// scene): a write per tap re-ran that whole chain under the open sheet, and
/// on device the tap closed the page (pp 2026-12-07).
struct ModelSelectionList: View {
    @Bindable var settings: ConversationSettings
    var canSelectModel = true
    var isLoading = false
    var loadingError: String?
    var onReload: () async -> Void = {}
    var onApply: () async -> Bool = { true }
    var applyError: () -> String? = { nil }
    /// Called after a selection is accepted; the host closes its sheet.
    var onFinished: () -> Void = {}

    @State private var isApplying = false
    @State private var showsApplyError = false
    @State private var order: [String] = []
    /// What the pin icons show; a tap changes only this.
    @State private var pinned: Set<String> = []
    /// The pins in storage, read once when the page opens: the order is
    /// taken from them and `flushPins` writes the difference back.
    @State private var storedPins: Set<String>?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 28, style: .continuous)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if isLoading { ProgressView().padding(.vertical, 24) }
                if let loadingError {
                    VStack(spacing: 8) {
                        Text(loadingError).font(.system(size: 12)).foregroundStyle(.secondary)
                        Button(String(localized: "重新加载")) { Task { await onReload() } }
                            .font(.system(size: 12))
                    }
                }
                if settings.catalog.models.isEmpty && !isLoading {
                    Text(String(localized: "没有可选的模型"))
                        .font(.system(size: 12))
                        .foregroundStyle(AppTheme.composerSecondaryGlyph(colorScheme))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                } else {
                    modelCard
                }
            }
            .padding(.horizontal, ChatSheetMetrics.horizontalInset)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .background(AppTheme.composerSheetBackground(colorScheme).ignoresSafeArea())
        .noticeRouter(.toast, title: String(localized: "无法更改设置"), isPresented: $showsApplyError,
                      detail: applyError() ?? String(localized: "当前设置未保存，请稍后重试。"))
        .onAppear { reorder() }
        // The catalog can land after the page opens (loading, a reload).
        .onChange(of: settings.catalog.models.map(\.id)) { _, _ in reorder() }
        .onDisappear { flushPins() }
        // A pin made just before the app is suspended and killed is kept.
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { flushPins() }
        }
    }

    private func reorder() {
        // Storage is read once per open: a reload must not put the stored
        // pins back over taps not yet written, nor move rows mid-page.
        let stored = storedPins ?? ModelPickerMemory.pinnedIDs()
        if storedPins == nil {
            storedPins = stored
            pinned = stored
        }
        order = ModelPickerMemory.ordered(settings.catalog.models.map(\.id), pinned: stored)
    }

    /// Writes the pins changed on this page, once, while it goes away.
    private func flushPins() {
        guard let stored = storedPins, stored != pinned else { return }
        for id in stored.subtracting(pinned).sorted() {
            ModelPickerMemory.setPinned(false, modelID: id)
        }
        for id in pinned.subtracting(stored).sorted() {
            ModelPickerMemory.setPinned(true, modelID: id)
        }
        storedPins = pinned
    }

    /// Catalog models in the order taken at open; a model the catalog added
    /// since keeps its catalog place after them.
    private var orderedModels: [ChatModelOption] {
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return settings.catalog.models.enumerated()
            .sorted { (rank[$0.element.id] ?? order.count + $0.offset)
                < (rank[$1.element.id] ?? order.count + $1.offset) }
            .map(\.element)
    }

    private var modelCard: some View {
        VStack(spacing: 0) {
            ForEach(Array(orderedModels.enumerated()), id: \.element.id) { index, model in
                if index > 0 {
                    Divider().padding(.leading, 16)
                }
                modelRow(model)
            }
        }
        .background(AppTheme.composerTileBackground(colorScheme), in: cardShape)
    }

    private func modelRow(_ model: ChatModelOption) -> some View {
        HStack(spacing: 0) {
            selectButton(model)
            pinButton(model)
        }
        .opacity(model.option.isEnabled ? 1 : 0.5)
    }

    private func selectButton(_ model: ChatModelOption) -> some View {
        Button {
            guard canSelectModel, model.option.isEnabled else { return }
            select(model.id) { settings.selectModel(model.id) }
        } label: {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.option.title)
                        .font(.system(size: 15))
                        .foregroundStyle(AppTheme.composerControlGlyph(colorScheme))
                    if !model.option.detail.isEmpty {
                        Text(model.option.detail)
                            .font(.system(size: 12))
                            .foregroundStyle(AppTheme.composerSecondaryGlyph(colorScheme))
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                if settings.modelID == model.id {
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(AppTheme.pickerCheckmark(colorScheme))
                }
            }
            .padding(.leading, 16)
            .padding(.vertical, ChatSheetMetrics.rowVerticalPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!model.option.isEnabled)
    }

    /// A separate button beside the row, not inside it: tapping the pin must
    /// never select the model. A disabled model can still be pinned. The tap
    /// only flips local state (see the type's note on storage).
    private func pinButton(_ model: ChatModelOption) -> some View {
        let isPinned = pinned.contains(model.id)
        return Button {
            if isPinned { pinned.remove(model.id) } else { pinned.insert(model.id) }
        } label: {
            // Official pair: filled when pinned, outline otherwise.
            AppSymbol(isPinned ? "anthropicon.pin.fill" : "anthropicon.pin", size: 16)
                .foregroundStyle(isPinned
                    ? AppTheme.composerControlGlyph(colorScheme)
                    : AppTheme.composerSecondaryGlyph(colorScheme).opacity(0.45))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.trailing, 4)
        .accessibilityLabel(isPinned ? String(localized: "取消收藏") : String(localized: "收藏"))
    }

    private func select(_ modelID: String, _ change: () -> Bool) {
        guard !isApplying, canSelectModel, change() else { return }
        isApplying = true
        Task { @MainActor in
            let accepted = await onApply()
            isApplying = false
            if accepted {
                flushPins()
                ModelPickerMemory.markUsed(modelID)
                onFinished()
            } else { showsApplyError = true }
        }
    }
}
