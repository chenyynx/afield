import SwiftUI
import UIKit
import AfieldData

nonisolated private enum DeviceLogsLevelFilter: String, CaseIterable, Identifiable {
    case all
    case debug
    case info
    case warn
    case error

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return String(localized: "All levels")
        case .debug: return "Debug"
        case .info: return "Info"
        case .warn: return "Warning"
        case .error: return "Error"
        }
    }

    var level: DeviceLogLevel? {
        switch self {
        case .all: return nil
        case .debug: return .debug
        case .info: return .info
        case .warn: return .warn
        case .error: return .error
        }
    }
}

/// Device-side Connector log viewer backed by `afield.v1.Logs`.
struct DeviceLogsView: View {
    let device: DeviceLogDevice
    let session: DeviceDiagnosticsSession?

    @Environment(\.colorScheme) private var colorScheme
    @State private var model: DeviceLogsModel?
    @State private var setupError: String?
    @State private var isPreparing = true
    @State private var level: DeviceLogsLevelFilter = .all
    @State private var sourceText = ""
    @State private var appliedSourceText = ""
    @State private var copied = false

    private var currentFilter: DeviceLogsFilter {
        DeviceLogsFilter(minLevel: level.level, source: appliedSourceText)
    }

    private var levelSelection: Binding<String> {
        Binding(
            get: { level.rawValue },
            set: { raw in
                let next = DeviceLogsLevelFilter(rawValue: raw) ?? .all
                guard next != level else { return }
                level = next
                reloadFilter()
            }
        )
    }

    private var statusText: String {
        if isPreparing { return String(localized: "Connecting…") }
        if let setupError { return setupError }
        guard let model else { return String(localized: "Not connected") }
        switch model.phase {
        case .idle:
            return String(localized: "Idle")
        case .loading:
            return String(localized: "Loading…")
        case .live:
            if let error = model.errorMessage {
                return String(localized: "Live · \(error)")
            }
            return String(localized: "Live")
        case .failed(let message):
            return message
        }
    }

    private var entriesFooter: String {
        guard let model else { return setupError ?? "" }
        return String(localized: "\(model.entries.count) entries loaded")
    }

    var body: some View {
        SettingsScreen(title: device.displayName) {
            SettingsSection(
                footer: device.isEncrypted
                    ? String(localized: "This device uses encrypted transport; reading its logs requires the pairing pinned on this client.")
                    : nil
            ) {
                SettingsRowLabelContent(
                    icon: "anthropicon.computer",
                    title: String(localized: "Status"),
                    subtitle: statusText,
                    showsChevron: false
                )
                SettingsRowDivider()
                SettingsDisclosureRow(
                    icon: "anthropicon.arrowClockwise",
                    title: String(localized: "Refresh"),
                    showsChevron: false
                ) {
                    refreshLogs()
                }
            }

            SettingsSection(String(localized: "Filters")) {
                SettingsMenuRow(
                    icon: "anthropicon.listBullet",
                    title: String(localized: "Minimum level"),
                    value: level.title,
                    options: DeviceLogsLevelFilter.allCases.map {
                        SettingsMenuOption(id: $0.rawValue, title: $0.title)
                    },
                    selection: levelSelection
                )
                SettingsRowDivider()
                SettingsRowContainer {
                    HStack(spacing: SettingsStyle.iconGap) {
                        AppSymbol("anthropicon.search", fixed: SettingsStyle.rowIconSize("anthropicon.search"))
                            .frame(width: SettingsStyle.iconFrame)
                            .foregroundStyle(SettingsStyle.icon(colorScheme))
                        TextField(String(localized: "Source contains"), text: $sourceText)
                            .font(SettingsStyle.text(SettingsStyle.labelSize))
                            .foregroundStyle(SettingsStyle.ink(colorScheme))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.search)
                            .onSubmit { applySourceFilter() }
                    }
                }
            }

            SettingsSection(String(localized: "Entries"), footer: entriesFooter) {
                if let model {
                    if model.hasMore {
                        SettingsDisclosureRow(
                            icon: "anthropicon.download",
                            title: String(localized: "Load older entries"),
                            value: model.isLoadingOlder ? String(localized: "Loading…") : nil,
                            showsChevron: false,
                            isEnabled: !model.isLoadingOlder
                        ) {
                            Task { await model.loadOlder() }
                        }
                        SettingsRowDivider(leading: SettingsStyle.rowPadding)
                    }
                    if model.entries.isEmpty {
                        SettingsRowContainer {
                            if model.isLoading {
                                ProgressView()
                                    .frame(maxWidth: .infinity)
                            } else {
                                Text(String(localized: "No log entries"))
                                    .font(SettingsStyle.text(SettingsStyle.valueSize))
                                    .foregroundStyle(SettingsStyle.secondary(colorScheme))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    } else {
                        ForEach(Array(model.entries.enumerated()), id: \.element.seq) { index, entry in
                            if index > 0 {
                                SettingsRowDivider(leading: SettingsStyle.rowPadding)
                            }
                            entryRow(entry)
                        }
                    }
                } else if let setupError {
                    SettingsRowContainer {
                        Text(setupError)
                            .font(SettingsStyle.text(SettingsStyle.valueSize))
                            .foregroundStyle(SettingsStyle.secondary(colorScheme))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    SettingsRowContainer {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    UIPasteboard.general.string = model?.exportText ?? ""
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
                .disabled(model?.entries.isEmpty != false)
                .accessibilityLabel(String(localized: "Copy device logs"))

                ShareLink(item: model?.exportText ?? "") {
                    Image(systemName: "square.and.arrow.up")
                }
                .disabled(model?.entries.isEmpty != false)
                .accessibilityLabel(String(localized: "Share device logs"))
            }
        }
        .task { await prepare() }
        .onDisappear { model?.stop() }
    }

    private func entryRow(_ entry: DeviceLogEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(entry.level.uppercased())
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(levelColor(entry.level))
                Text(entry.source)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(SettingsStyle.secondary(colorScheme))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(entry.timestamp)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(SettingsStyle.secondary(colorScheme))
                    .lineLimit(1)
            }
            Text(entry.message)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(SettingsStyle.ink(colorScheme))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let fields = entry.fieldsText {
                Text(fields)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(SettingsStyle.secondary(colorScheme))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, SettingsStyle.rowPadding)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func levelColor(_ raw: String) -> Color {
        switch raw.lowercased() {
        case "error": return SettingsStyle.danger(colorScheme)
        case "warn": return .orange
        case "info": return SettingsStyle.controlTint(colorScheme)
        default: return SettingsStyle.secondary(colorScheme)
        }
    }

    private func applySourceFilter() {
        appliedSourceText = sourceText
        reloadFilter()
    }

    private func reloadFilter() {
        guard let model else { return }
        let filter = currentFilter
        Task { await model.refresh(filter: filter) }
    }

    private func refreshLogs() {
        Task {
            if let model {
                await model.refresh(filter: currentFilter)
            } else {
                await prepare()
            }
        }
    }

    @MainActor
    private func prepare() async {
        isPreparing = true
        setupError = nil
        defer { isPreparing = false }
        if let model {
            await model.refresh(filter: currentFilter)
            if Task.isCancelled { model.stop() }
            return
        }
        guard let session else {
            setupError = String(localized: "Sign in to load device logs.")
            return
        }
        do {
            let source = try await session.logsSource(for: device.id)
            guard !Task.isCancelled else { return }
            let created = DeviceLogsModel(source: source)
            model = created
            await created.refresh(filter: currentFilter)
            if Task.isCancelled { created.stop() }
        } catch {
            setupError = error.localizedDescription
        }
    }
}
