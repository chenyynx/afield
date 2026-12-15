import AfieldClientCore
import SwiftUI
import UIKit

struct PairDeviceSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var path: [Step] = []
    @State private var code = ""
    @State private var preview: DeviceAuthPreviewResponse?
    @State private var isWorking = false
    @State private var claimed = false
    @State private var error: String?
    @State private var copied = false
    private enum Step: Hashable { case connectionMethod, desktop, cliConfirm, cliLogin }

    var body: some View {
        NavigationStack(path: $path) {
            page(.connectionMethod)
                .navigationDestination(for: Step.self) { page($0) }
        }
        .appSheetPresentation(.compact)
        .disabled(isWorking)
        .interactiveDismissDisabled(isWorking)
        .onChange(of: path) { _, next in
            error = nil
            copied = false
            preview = nil
            if !next.contains(.cliLogin) {
                code = ""
                claimed = false
            }
        }
    }

    private func page(_ step: Step) -> some View {
        Group {
            if step == .cliLogin { cliLoginPage }
            else { instructionsPage(step) }
        }
        .frame(maxWidth: .infinity)
        .navigationTitle(title(for: step))
        .navigationBarTitleDisplayMode(.inline)
        // The system back glyph is ~19 pt tall; the official sheet back is the
        // 14 pt chevron (7.3 x 12.7 pt ink), so pushed pages draw their own.
        .navigationBarBackButtonHidden(!path.isEmpty)
        .toolbar {
            if !path.isEmpty {
                ToolbarItem(placement: .topBarLeading) {
                    SheetBackButton { path.removeLast() }
                }
            }
            SheetCloseToolbar(disabled: isWorking) { dismiss() }
        }
    }

    private func instructionsPage(_ step: Step) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if step == .desktop { desktopInstructions }
                else if step == .cliConfirm { cliConfirmation }
                else {
                    Text(String(localized: "选择设备的连接方式")).font(.title2.bold())
                    Text(String(localized: "dashboard.pairDevice.connectionDescription")).foregroundStyle(.secondary)
                    AppGlassButton(String(localized: "桌面应用"), systemImage: "desktopcomputer", style: .prominent) {
                        path.append(.desktop)
                    }
                    Text(String(localized: "在电脑上安装桌面应用，并登录同一账号。设备会自动显示在侧栏。")).foregroundStyle(.secondary)
                    AppGlassButton(String(localized: "命令行"), systemImage: "terminal") {
                        path.append(.cliConfirm)
                    }
                    Text(String(localized: "适合通过 CLI 连接远程主机或无界面的设备。")).foregroundStyle(.secondary)
                }
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            }.padding(22).frame(maxWidth: 560)
        }
    }

    @ViewBuilder private var cliLoginPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if claimed {
                    Label(String(localized: "设备已批准登录"), appSymbol: "checkmark.circle")
                        .font(.title2.bold())
                    Text(String(localized: "设备上线后会出现在设备列表中。若尚未上线，请在设备上运行 afield-connector online。"))
                        .foregroundStyle(.secondary)
                    AppGlassButton(String(localized: "完成"), systemImage: "checkmark", style: .prominent) {
                        dismiss()
                    }
                } else if let preview {
                    previewSection(preview)
                } else {
                    Text(String(localized: "在目标设备上运行以下命令，然后输入命令行显示的 8 位配对码。"))
                        .foregroundStyle(.secondary)
                    commandBlock(V2PairingCommand.login(server: appState.serverURL))
                    PairingCodeField(code: $code)
                    AppGlassButton(String(localized: "继续"), systemImage: "arrow.right", style: .prominent, isLoading: isWorking) {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        Task { await loadPreview() }
                    }
                    .disabled(!hasCompleteCode || isWorking || !canConnect)
                }
                if !canConnect {
                    Text(String(localized: "连接恢复后可以继续，已填写的内容会保留。"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            }.padding(22).frame(maxWidth: 560)
        }
    }

    private func previewSection(_ preview: DeviceAuthPreviewResponse) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(String(localized: "确认要登录的设备"), appSymbol: "desktopcomputer")
                .font(.title2.bold())
            VStack(alignment: .leading, spacing: 6) {
                if let label = preview.clientLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                    Text(label).font(.headline)
                }
                if let platform = preview.platform?.trimmingCharacters(in: .whitespacesAndNewlines), !platform.isEmpty {
                    Text(platform).font(.subheadline).foregroundStyle(.secondary)
                }
                Text(accessLevelText(preview.accessLevel))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            AppGlassButton(String(localized: "批准登录"), systemImage: "checkmark.shield", style: .prominent, isLoading: isWorking) {
                Task { await approve() }
            }
            .disabled(isWorking || !canConnect)
            AppGlassButton(String(localized: "重新输入")) {
                self.preview = nil
                code = ""
                error = nil
            }
            .disabled(isWorking)
        }
    }

    private func title(for step: Step) -> String {
        switch step {
        case .connectionMethod: String(localized: "添加设备")
        case .desktop: String(localized: "桌面应用")
        case .cliConfirm: String(localized: "命令行")
        case .cliLogin: String(localized: "连接设备")
        }
    }

    private var desktopInstructions: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label(String(localized: "Afield Desktop"), appSymbol: "desktopcomputer").font(.title2.bold())
            Text(String(localized: "在电脑上安装桌面应用，使用以下服务器地址登录当前账号。连接后，可以在设备管理中添加 Agent。"))
            Text(appState.serverURL?.absoluteString ?? "").font(.callout.monospaced()).textSelection(.enabled)
            AppGlassButton(String(localized: "下载桌面应用"), style: .prominent) {
                openURL(URL(string: "https://afield.pipicore.cn/")!)
            }
        }
    }

    private var cliConfirmation: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(String(localized: "确定要使用命令行吗？")).font(.title2.bold())
            Text(String(localized: "此方式需要会使用终端以及 uv / uvx 命令行工具。"))
            Text(String(localized: "如果使用 Windows 或 macOS，桌面程序的连接和日常使用更方便。"))
                .foregroundStyle(.secondary)
            AppGlassButton(String(localized: "继续使用命令行"), style: .prominent) {
                path.append(.cliLogin)
            }
            AppGlassButton(String(localized: "使用桌面程序")) {
                path.append(.desktop)
            }
        }
    }

    private func commandBlock(_ command: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(command).font(.footnote.monospaced()).textSelection(.enabled)
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
            AppGlassButton(copied ? String(localized: "已复制") : String(localized: "复制命令"), systemImage: copied ? "checkmark" : "doc.on.doc") {
                UIPasteboard.general.string = command; copied = true
            }
        }.onChange(of: command) { _, _ in copied = false }
    }

    private var canConnect: Bool { appState.nativeChatServices?.dashboardRepository.canWrite == true }
    private var hasCompleteCode: Bool { SASProtocol.normalizeCode(code) != nil }

    private func accessLevelText(_ level: String) -> String {
        level == "full"
            ? String(localized: "完全访问权限")
            : String(localized: "设备访问权限")
    }

    private func loadPreview() async {
        guard !isWorking, canConnect, let formatted = SASProtocol.formatCode(code) else { return }
        isWorking = true; error = nil
        defer { isWorking = false }
        do {
            let response = try await appState.previewDeviceAuthorization(code: formatted)
            switch response.status {
            case "pending":
                preview = response
            case "claimed":
                error = String(localized: "该配对码已被使用。")
            case "expired":
                error = String(localized: "配对码已过期，请在设备上重新运行命令。")
            default:
                error = String(localized: "配对码不可用，请在设备上重新运行命令。")
            }
        } catch { self.error = error.localizedDescription }
    }

    private func approve() async {
        guard !isWorking, canConnect, let formatted = SASProtocol.formatCode(code) else { return }
        isWorking = true; error = nil
        defer { isWorking = false }
        do {
            _ = try await appState.claimDeviceAuthorization(code: formatted)
            claimed = true
            preview = nil
        } catch { self.error = error.localizedDescription }
    }
}
