package dev.afield.v1.ui

import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.afield.v1.AppState
import dev.afield.v1.LocalDraftAttachment
import dev.afield.v1.SasPairingUiState
import dev.afield.v1.core.aap.AapAgentAuthInfo
import dev.afield.v1.core.aap.AapAgentDescriptor
import dev.afield.v1.core.aap.AapCommand
import dev.afield.v1.core.aap.AapSelection
import dev.afield.v1.core.aap.AapSelectionUpdate
import dev.afield.v1.core.generated.FsEntry
import dev.afield.v1.core.generated.ListDevicesResponseDeviceRecord
import dev.afield.v1.core.merge.SidebarProjectInput
import dev.afield.v1.core.sync.DeviceSync
import dev.afield.v1.design.Afield
import dev.afield.v1.design.AfieldFont
import dev.afield.v1.design.AfieldFonts
import dev.afield.v1.design.AfieldHairline
import dev.afield.v1.design.AfieldMetrics
import dev.afield.v1.design.AfieldMotion
import dev.afield.v1.design.AfieldSheet
import dev.afield.v1.design.AfieldSpinner
import dev.afield.v1.design.AfieldSymbol
import dev.afield.v1.design.AfieldText
import dev.afield.v1.design.AfieldWordmark
import dev.afield.v1.design.GlassButton
import dev.afield.v1.design.GlassCircleButton
import dev.afield.v1.design.Press
import dev.afield.v1.design.SheetHeader
import dev.afield.v1.design.claimTouches
import dev.afield.v1.design.continuousRect
import dev.afield.v1.design.iosSpring
import dev.afield.v1.design.pressable
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonPrimitive

private sealed interface NewSessionDirectoryChoice {
    data object NoProject : NewSessionDirectoryChoice
    data object Home : NewSessionDirectoryChoice
    data class Path(val cwd: String) : NewSessionDirectoryChoice

    val rpcCwd: String?
        get() = when (this) {
            NoProject -> null
            Home -> "~"
            is Path -> cwd.trim().ifEmpty { null }
        }

    val browseSeedPath: String
        get() = when (this) {
            NoProject -> "."
            Home -> "~"
            is Path -> cwd.trim().ifEmpty { "." }
        }

    companion object {
        fun fromPreset(raw: String?): NewSessionDirectoryChoice {
            val t = raw?.trim().orEmpty()
            return when {
                t.isEmpty() -> NoProject
                t == "~" -> Home
                else -> Path(t)
            }
        }
    }
}

private enum class NewSessionPicker {
    DEVICE,
    AGENT,
    DIRECTORY,
    DIRECTORY_BROWSER,
    CUSTOM_PATH,
}

/**
 * 1:1 Android counterpart to iOS `NewSessionView.swift` + `NewSessionPickerSheets.swift`:
 * - Serves as the default signed-in Home page (and `+ 新对话` destination), replacing any static empty screen.
 * - Top bar: `[TextAlignStart]` glass button (hidden in split layout) + Caveat `Afield` wordmark
 *   + top-right circular `AccountAvatar` button opening `SettingsSheet`.
 * - Centered `新对话` hero + 3 Web-v3 outlined wireframe capsules (`设备` · `Agent` · `工作目录`)
 *   + status notices + full 120Hz morphing Liquid Glass `Composer` honoring `composerPlacement` (`auto`/`center`/`bottom`).
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
fun NewSessionScreen(
    state: AppState,
    presetDeviceId: String?,
    presetAgentId: String?,
    presetCwd: String?,
    isSplitLayout: Boolean,
    onOpenDrawer: () -> Unit,
    onPickPhotos: () -> Unit,
    onPickFiles: () -> Unit,
) {
    val c = Afield.colors
    val config = LocalConfiguration.current
    val haptics = LocalHapticFeedback.current
    val scope = rememberCoroutineScope()

    val sortedDevices = remember(state.devices) {
        state.devices.sortedWith(
            compareBy<ListDevicesResponseDeviceRecord> { if (it.presence == "online") 0 else 1 }
                .thenBy { it.name.lowercase() },
        )
    }

    var selectedDeviceId by remember(presetDeviceId) {
        mutableStateOf(
            presetDeviceId
                ?: sortedDevices.firstOrNull { it.presence == "online" && (it.modeHint != "encrypted" || state.isDevicePaired(it.id)) }?.id
                ?: sortedDevices.firstOrNull { it.presence == "online" }?.id
                ?: sortedDevices.firstOrNull()?.id
                ?: "",
        )
    }
    var selectedAgentId by remember(presetAgentId) { mutableStateOf(presetAgentId.orEmpty()) }
    var directoryChoice by remember(presetCwd) { mutableStateOf(NewSessionDirectoryChoice.fromPreset(presetCwd)) }

    var inventories by remember { mutableStateOf<Map<String, List<AapAgentDescriptor>>>(emptyMap()) }
    var loadingDevices by remember { mutableStateOf<Set<String>>(emptySet()) }
    var inventoryErrors by remember { mutableStateOf<Map<String, String>>(emptyMap()) }

    var contextSelections by remember { mutableStateOf<List<AapSelection>>(emptyList()) }
    var draftSelections by remember { mutableStateOf<Map<String, AapSelectionUpdate>>(emptyMap()) }
    var contextCommands by remember { mutableStateOf<List<AapCommand>>(emptyList()) }
    var isCreating by remember { mutableStateOf(false) }
    var errorMessage by remember { mutableStateOf<String?>(null) }
    var activePicker by remember { mutableStateOf<NewSessionPicker?>(null) }

    // Keep selectedDeviceId populated once devices hydrate
    LaunchedEffect(sortedDevices) {
        if (selectedDeviceId.isEmpty() || sortedDevices.none { it.id == selectedDeviceId }) {
            selectedDeviceId = presetDeviceId?.takeIf { id -> sortedDevices.any { it.id == id } }
                ?: sortedDevices.firstOrNull { it.presence == "online" && (it.modeHint != "encrypted" || state.isDevicePaired(it.id)) }?.id
                ?: sortedDevices.firstOrNull { it.presence == "online" }?.id
                ?: sortedDevices.firstOrNull()?.id
                ?: ""
        }
    }

    val selectedDevice = sortedDevices.firstOrNull { it.id == selectedDeviceId }
    val selectedDeviceName = selectedDevice?.let { state.resolveDeviceName(it.id) }
    val isDeviceOnline = selectedDevice?.presence == "online"
    val isDeviceNormalDowngraded = selectedDevice != null && state.isDeviceNormalDowngraded(selectedDevice)
    val isDevicePaired = selectedDevice?.let { it.modeHint != "encrypted" || state.isDevicePaired(it.id) } ?: false
    val isDeviceAccessible = selectedDevice != null && state.isDeviceAccessible(selectedDevice)

    fun loadInventoryFor(devId: String, force: Boolean = false) {
        if (devId.isEmpty() || (!force && devId in loadingDevices)) return
        val dev = state.devices.firstOrNull { it.id == devId } ?: return
        if (!state.isDeviceAccessible(dev)) return
        scope.launch {
            loadingDevices = loadingDevices + devId
            inventoryErrors = inventoryErrors - devId
            try {
                val list = state.loadAgentsForDevice(devId)
                inventories = inventories + (devId to list)
                if (devId == selectedDeviceId && (selectedAgentId.isEmpty() || list.none { it.id == selectedAgentId })) {
                    selectedAgentId = list.firstOrNull { it.status == "ready" }?.id ?: list.firstOrNull()?.id.orEmpty()
                }
            } catch (e: CancellationException) {
                throw e
            } catch (err: Throwable) {
                inventoryErrors = inventoryErrors + (devId to (err.message ?: "无法加载设备 Agent 列表"))
            } finally {
                loadingDevices = loadingDevices - devId
            }
        }
    }

    LaunchedEffect(selectedDeviceId, isDeviceAccessible, state.connectivityEpoch) {
        if (selectedDeviceId.isNotEmpty() && isDeviceAccessible && inventories[selectedDeviceId] == null) {
            loadInventoryFor(selectedDeviceId)
        }
    }

    // Live `afield.v1.Agents/watch` subscription (PR #1046): keeps enabled/installed agents fresh when toggled on another client.
    LaunchedEffect(selectedDeviceId, isDeviceAccessible, state.connectivityEpoch) {
        if (state.debugDemoActive || selectedDeviceId.isEmpty() || !isDeviceAccessible) return@LaunchedEffect
        val targetDeviceId = selectedDeviceId
        state.watchAgentsForDevice(targetDeviceId) { rawAgents ->
            val enabled = DeviceSync.enabledInstalledAgents(rawAgents)
            val prevList = inventories[targetDeviceId].orEmpty()
            val prevById = prevList.associateBy { it.id }
            val prevIds = prevList.map { it.id }
            val nextList = enabled.map { info ->
                prevById[info.agentId]?.copy(
                    title = info.name.ifBlank { info.agentId },
                    status = if (info.status == "running") "ready" else info.status,
                ) ?: AapAgentDescriptor(
                    id = info.agentId,
                    title = info.name.ifBlank { info.agentId },
                    version = info.version,
                    status = if (info.status == "running") "ready" else info.status,
                    errorMessage = info.lastError,
                    auth = AapAgentAuthInfo(status = "unknown"),
                )
            }
            val nextIds = nextList.map { it.id }
            inventories = inventories + (targetDeviceId to nextList)
            inventoryErrors = inventoryErrors - targetDeviceId
            if (targetDeviceId == selectedDeviceId) {
                if (selectedAgentId.isEmpty() || nextList.none { it.id == selectedAgentId }) {
                    selectedAgentId = nextList.firstOrNull { it.status == "ready" }?.id ?: nextList.firstOrNull()?.id.orEmpty()
                }
            }
            // Hydrate full AAP descriptors (capabilities / auth) whenever a newly enabled agent appears.
            if (nextIds.any { it !in prevById } || nextIds != prevIds) {
                loadInventoryFor(targetDeviceId, force = true)
            }
        }
    }

    // Refresh inspect_context whenever device, agent, or directory changes
    LaunchedEffect(selectedDeviceId, selectedAgentId, directoryChoice, isDeviceAccessible) {
        if (!isDeviceAccessible || selectedAgentId.isEmpty()) {
            contextSelections = emptyList()
            contextCommands = emptyList()
            return@LaunchedEffect
        }
        val resp = state.inspectContextForDevice(
            deviceId = selectedDeviceId,
            agentId = selectedAgentId,
            cwd = directoryChoice.rpcCwd,
            draftSelections = draftSelections.takeIf { it.isNotEmpty() },
        )
        if (resp != null) {
            contextSelections = resp.selections
            contextCommands = resp.commands
        }
    }

    val currentAgents = inventories[selectedDeviceId].orEmpty()
    val selectedAgent = currentAgents.firstOrNull { it.id == selectedAgentId }
    val selectedAgentLabel = selectedAgent?.let { agentDisplayName(it.id, it.title) }
        ?: selectedAgentId.takeIf { it.isNotEmpty() }?.let { agentDisplayName(it, null) }

    val availableProjects = remember(state.projectsByDevice, selectedDeviceId) {
        state.projectsByDevice[selectedDeviceId].orEmpty().filter { !it.archived }
    }

    val directoryDisplayName = when (val choice = directoryChoice) {
        NewSessionDirectoryChoice.NoProject -> "不选择项目"
        NewSessionDirectoryChoice.Home -> "主目录"
        is NewSessionDirectoryChoice.Path -> {
            availableProjects.firstOrNull { it.cwd == choice.cwd }?.name
                ?: choice.cwd.trimEnd('/', '\\').substringAfterLast('/').substringAfterLast('\\').ifEmpty { choice.cwd }
        }
    }

    val resolvedSelections = remember(contextSelections, draftSelections) {
        if (draftSelections.isEmpty()) contextSelections
        else contextSelections.map { sel ->
            val upd = draftSelections[sel.id] ?: return@map sel
            when (upd) {
                is AapSelectionUpdate.Text -> sel.copy(value = JsonPrimitive(upd.value))
                is AapSelectionUpdate.Toggle -> sel.copy(value = JsonPrimitive(upd.value))
                is AapSelectionUpdate.Multi -> sel.copy(value = JsonPrimitive(upd.values.joinToString(",")))
            }
        }
    }

    val useCenteredComposer = when (state.composerPlacement) {
        "center" -> true
        "bottom" -> false
        else -> config.screenWidthDp >= 600 // "auto": bottom on compact phone, centered on tablet/foldable
    }

    val canCreate = isDeviceAccessible && selectedAgentId.isNotEmpty() && !isCreating
    val isDevicesBootstrapping = !state.devicesLoaded && state.devices.isEmpty() && state.devicesError == null
    val isLoadingAgents = selectedDeviceId in loadingDevices && inventories[selectedDeviceId] == null
    val noDevices = state.devicesLoaded && state.devices.isEmpty()

    fun submitCreate(text: String, attachments: List<LocalDraftAttachment>) {
        if (!canCreate) return
        isCreating = true
        errorMessage = null
        scope.launch {
            try {
                state.createConversation(
                    deviceId = selectedDeviceId,
                    agentId = selectedAgentId.takeIf { it.isNotBlank() },
                    cwd = directoryChoice.rpcCwd,
                    initialPrompt = text,
                    attachments = attachments,
                    selections = draftSelections,
                )
            } catch (e: CancellationException) {
                throw e
            } catch (err: Throwable) {
                errorMessage = err.message ?: "创建对话失败，请稍后重试。"
            } finally {
                isCreating = false
            }
        }
    }

    val composerDisabledPlaceholder = when {
        noDevices -> "请先连接工作设备"
        selectedDevice != null && !isDeviceOnline -> "设备离线"
        selectedDevice != null && isDeviceNormalDowngraded -> "设备已切回标准保护，请先更新信任"
        selectedDevice != null && !isDevicePaired -> "请先完成设备配对"
        isLoadingAgents -> "正在加载 Agent…"
        selectedAgentId.isEmpty() -> "请选择可用的 Agent"
        else -> "询问 Agents..."
    }

    @Composable
    fun renderComposer() {
        Composer(
            agentLabel = selectedAgentLabel ?: "Agent",
            running = false,
            sending = isCreating,
            uploading = state.isUploadingAttachment,
            disabled = !canCreate,
            disabledPlaceholder = composerDisabledPlaceholder,
            canQueue = false,
            canSteer = false,
            canCompact = false,
            selections = resolvedSelections,
            commands = contextCommands,
            usage = null,
            recalledDraft = state.pendingRecalledDraft,
            onConsumeRecalledDraft = { state.pendingRecalledDraft = null },
            pickedAttachments = state.pendingPickedAttachments,
            onConsumePickedAttachments = { state.pendingPickedAttachments = emptyList() },
            onSend = { text, atts, _ -> submitCreate(text, atts) },
            onInterrupt = {},
            onPickPhotos = onPickPhotos,
            onPickFiles = onPickFiles,
            onSearchWorkspaceFiles = { q ->
                val cwd = directoryChoice.rpcCwd.orEmpty()
                if (cwd.isBlank() || !isDeviceAccessible) emptyList()
                else state.searchDeviceFiles(selectedDeviceId, cwd, q)
            },
            onUpdateSelection = { selId, upd ->
                draftSelections = draftSelections + (selId to upd)
            },
            onExecuteSlashCommand = { _, _ -> },
            onCompactContext = {},
            state = state,
            deviceId = selectedDeviceId.takeIf { it.isNotBlank() && isDeviceAccessible },
            sessionId = null,
            agentId = selectedAgentId.takeIf { it.isNotBlank() },
            cwd = directoryChoice.rpcCwd,
            draftKey = "new_session",
        )
    }

    Box(Modifier.fillMaxSize().background(c.background)) {
        Column(
            Modifier
                .fillMaxSize()
                .windowInsetsPadding(WindowInsets.statusBars),
        ) {
            // 1:1 iOS NewSession Top Bar: always show leading Liquid Glass sidebar toggle;
            // show Caveat Wordmark when sidebar is collapsed or on compact screens (avoid duplicate wordmarks in split view).
            Row(
                Modifier
                    .fillMaxWidth()
                    .padding(horizontal = AfieldMetrics.toolbarHorizontalInset, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(AfieldMetrics.toolbarTitleGap),
            ) {
                GlassCircleButton(
                    symbol = "TextAlignStart",
                    label = if (isSplitLayout) "切换侧栏" else "打开侧栏",
                    onClick = onOpenDrawer,
                )
                if (!isSplitLayout || !state.splitSidebarOpen) {
                    Box(Modifier.weight(1f), contentAlignment = Alignment.CenterStart) {
                        AfieldWordmark()
                    }
                }
            }

            // Main Hero Canvas (centered vertically matching iOS `NewSessionVerticalCenterLayout`)
            Box(
                Modifier
                    .weight(1f)
                    .fillMaxWidth(),
            ) {
                Column(
                    Modifier
                        .fillMaxSize()
                        .verticalScroll(rememberScrollState())
                        .padding(horizontal = 16.dp)
                        .padding(bottom = if (useCenteredComposer) 24.dp else 112.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.Center,
                ) {
                    Column(
                        Modifier
                            .widthIn(max = 680.dp)
                            .fillMaxWidth()
                            .animateContentSize(iosSpring(AfieldMotion.panelSpring.response, AfieldMotion.panelSpring.dampingRatio)),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(20.dp),
                    ) {
                        // Header Title + Subtitle
                        Column(
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(8.dp),
                            modifier = Modifier.padding(horizontal = 8.dp),
                        ) {
                            AfieldText(
                                "新对话",
                                font = AfieldFont(28f, 34f, 600),
                                color = c.label,
                                letterSpacing = (-0.4).sp,
                                align = TextAlign.Center,
                            )
                            AfieldText(
                                "选好设备、Agent 和工作目录，然后写下第一条消息。",
                                font = AfieldFonts.subheadline,
                                color = c.secondaryLabel,
                                align = TextAlign.Center,
                            )
                        }

                        // 3 Web-v3 Outlined Wireframe Capsules (`设备` · `Agent` · `工作目录`)
                        FlowRow(
                            horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
                            verticalArrangement = Arrangement.spacedBy(8.dp),
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            // 1. Device Capsule
                            WebCapsuleChip(
                                title = selectedDeviceName ?: "选择设备",
                                disabled = sortedDevices.isEmpty(),
                                onClick = {
                                    haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                    activePicker = NewSessionPicker.DEVICE
                                },
                                leading = {
                                    when {
                                        isDevicesBootstrapping -> AfieldSpinner(14.dp)
                                        selectedDevice != null -> DeviceStatusBadge(
                                            device = selectedDevice,
                                            isPaired = state.isDevicePaired(selectedDevice.id),
                                            resolvedColor = state.resolveDeviceColor(selectedDevice.id),
                                        )
                                        else -> AfieldSymbol("Laptop", size = 15.dp, tint = c.secondaryLabel)
                                    }
                                },
                            )

                            // 2. Agent Capsule
                            val agentDisabled = sortedDevices.isEmpty() || (currentAgents.isEmpty() && !isLoadingAgents)
                            WebCapsuleChip(
                                title = selectedAgentLabel ?: "选择 Agent",
                                disabled = agentDisabled,
                                onClick = {
                                    haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                    activePicker = NewSessionPicker.AGENT
                                },
                                leading = {
                                    when {
                                        isLoadingAgents -> AfieldSpinner(14.dp)
                                        selectedAgentId.isNotEmpty() -> AfieldSymbol(
                                            agentSymbolName(selectedAgentId),
                                            size = 15.dp,
                                            tint = c.label,
                                        )
                                        else -> AfieldSymbol("Bot", size = 15.dp, tint = c.secondaryLabel)
                                    }
                                },
                            )

                            // 3. Directory Capsule
                            val dirDisabled = noDevices || !isDeviceOnline
                            WebCapsuleChip(
                                title = if (noDevices) "选择目录" else directoryDisplayName,
                                disabled = dirDisabled,
                                onClick = {
                                    haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                    activePicker = NewSessionPicker.DIRECTORY
                                },
                                leading = {
                                    val dirIcon = when {
                                        noDevices -> "Folder"
                                        directoryChoice is NewSessionDirectoryChoice.NoProject -> "MessageSquareText"
                                        directoryChoice is NewSessionDirectoryChoice.Home -> "House"
                                        else -> "Folder"
                                    }
                                    AfieldSymbol(dirIcon, size = 14.dp, tint = c.secondaryLabel)
                                },
                            )
                        }

                        // Status Notices (1:1 `NewSessionView.swift`)
                        when {
                            noDevices -> Column(
                                horizontalAlignment = Alignment.CenterHorizontally,
                                verticalArrangement = Arrangement.spacedBy(6.dp),
                                modifier = Modifier.padding(horizontal = 12.dp),
                            ) {
                                AfieldText("没有已连接的设备", font = AfieldFonts.subheadline, weight = 500, color = c.label)
                                AfieldText(
                                    state.devicesError ?: "在电脑上打开桌面客户端或使用 CLI 登录后，即可在此发起对话。",
                                    font = AfieldFonts.footnote,
                                    color = c.secondaryLabel,
                                    align = TextAlign.Center,
                                )
                                Row(horizontalArrangement = Arrangement.spacedBy(16.dp), modifier = Modifier.padding(top = 4.dp)) {
                                    AfieldText(
                                        "刷新设备",
                                        font = AfieldFonts.footnote,
                                        weight = 500,
                                        color = c.label,
                                        modifier = Modifier.pressable(Press.Dim) { state.refreshNow() },
                                    )
                                    AfieldText(
                                        "打开侧边栏",
                                        font = AfieldFonts.footnote,
                                        weight = 500,
                                        color = c.label,
                                        modifier = Modifier.pressable(Press.Dim) { onOpenDrawer() },
                                    )
                                }
                            }
                            selectedDevice != null && isDeviceNormalDowngraded -> Column(
                                horizontalAlignment = Alignment.CenterHorizontally,
                                verticalArrangement = Arrangement.spacedBy(10.dp),
                                modifier = Modifier.padding(horizontal = 12.dp),
                            ) {
                                AfieldText(
                                    "「${selectedDeviceName ?: selectedDevice.id}」目前使用标准保护，但本机仍要求端到端加密连接。",
                                    font = AfieldFonts.footnote,
                                    color = c.secondaryLabel,
                                    align = TextAlign.Center,
                                )
                                Row(
                                    Modifier
                                        .clip(RoundedCornerShape(50))
                                        .border(1.dp, c.orange.copy(alpha = 0.7f), RoundedCornerShape(50))
                                        .pressable(Press.Scale) {
                                            state.requestNormalFallbackConfirm(selectedDevice.id)
                                        }
                                        .padding(horizontal = 14.dp, vertical = 8.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                ) {
                                    AfieldSymbol("ShieldAlert", size = 14.dp, tint = c.orange)
                                    AfieldText("以标准保护重新连接", font = AfieldFonts.footnote, weight = 600, color = c.orange)
                                }
                            }
                            selectedDevice != null && selectedDevice.modeHint == "encrypted" && !state.isDevicePaired(selectedDevice.id) -> Column(
                                horizontalAlignment = Alignment.CenterHorizontally,
                                verticalArrangement = Arrangement.spacedBy(10.dp),
                            ) {
                                AfieldText(
                                    "这台设备开启了端到端加密，核对 8 位安全码后即可建立安全直连。",
                                    font = AfieldFonts.footnote,
                                    color = c.secondaryLabel,
                                    align = TextAlign.Center,
                                )
                                Row(
                                    Modifier
                                        .clip(RoundedCornerShape(50))
                                        .background(c.primaryControlBackground)
                                        .pressable(Press.Scale) {
                                            state.sasPairingSheet = SasPairingUiState.Ready(selectedDevice.id, selectedDeviceName ?: selectedDevice.id)
                                        }
                                        .padding(horizontal = 14.dp, vertical = 8.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                ) {
                                    AfieldSymbol("ShieldCheck", size = 14.dp, tint = c.primaryControlForeground)
                                    AfieldText("配对 ${selectedDeviceName ?: selectedDevice.id}", font = AfieldFonts.footnote, weight = 600, color = c.primaryControlForeground)
                                }
                            }
                            selectedDevice != null && !isDeviceOnline -> {
                                AfieldText("这台设备离线，需要在线才能开始对话。", font = AfieldFonts.footnote, color = c.secondaryLabel, align = TextAlign.Center)
                            }
                            selectedDevice != null && inventoryErrors[selectedDevice.id] != null -> Column(
                                horizontalAlignment = Alignment.CenterHorizontally,
                                verticalArrangement = Arrangement.spacedBy(6.dp),
                            ) {
                                AfieldText(inventoryErrors[selectedDevice.id]!!, font = AfieldFonts.footnote, color = c.secondaryLabel, align = TextAlign.Center)
                                AfieldText(
                                    "重试",
                                    font = AfieldFonts.footnote,
                                    weight = 500,
                                    color = c.label,
                                    modifier = Modifier.pressable(Press.Dim) { loadInventoryFor(selectedDevice.id) },
                                )
                            }
                            selectedDevice != null && selectedDevice.id !in loadingDevices && inventories[selectedDevice.id]?.isEmpty() == true -> Column(
                                horizontalAlignment = Alignment.CenterHorizontally,
                                verticalArrangement = Arrangement.spacedBy(10.dp),
                            ) {
                                AfieldText(
                                    "这台设备没有上报可用的 Agent — 前往设备页安装或开启 Agent 后即可开始。",
                                    font = AfieldFonts.footnote,
                                    color = c.secondaryLabel,
                                    align = TextAlign.Center,
                                )
                                Box(
                                    Modifier
                                        .clip(RoundedCornerShape(50))
                                        .border(1.dp, c.secondaryControlStroke, RoundedCornerShape(50))
                                        .pressable(Press.Dim) { state.openDevice(selectedDevice.id) }
                                        .padding(horizontal = 14.dp, vertical = 7.dp),
                                ) {
                                    AfieldText("前往 ${selectedDeviceName ?: selectedDevice.id} 管理 Agent", font = AfieldFonts.footnote, weight = 500, color = c.label)
                                }
                            }
                        }

                        errorMessage?.let {
                            AfieldText(it, font = AfieldFonts.footnote, color = c.red, align = TextAlign.Center)
                        }

                        if (useCenteredComposer) {
                            Spacer(Modifier.height(4.dp))
                            renderComposer()
                        }
                    }
                }

                if (!useCenteredComposer) {
                    Box(
                        Modifier
                            .align(Alignment.BottomCenter)
                            .fillMaxWidth()
                            .windowInsetsPadding(WindowInsets.navigationBars.union(WindowInsets.ime))
                            .padding(bottom = 10.dp)
                            .claimTouches(),
                        contentAlignment = Alignment.Center,
                    ) {
                        renderComposer()
                    }
                }
            }
        }

        // ── Picker Sheets (1:1 `NewSessionPickerSheets.swift`) ──

        NewSessionDeviceSheet(
            visible = activePicker == NewSessionPicker.DEVICE,
            devices = sortedDevices,
            selectedDeviceId = selectedDeviceId,
            state = state,
            onSelect = { devId ->
                selectedDeviceId = devId
                selectedAgentId = ""
                directoryChoice = NewSessionDirectoryChoice.NoProject
                draftSelections = emptyMap()
                activePicker = null
            },
            onDismiss = { activePicker = null },
        )

        NewSessionAgentSheet(
            visible = activePicker == NewSessionPicker.AGENT,
            agents = currentAgents,
            selectedAgentId = selectedAgentId,
            deviceName = selectedDeviceName,
            onSelect = { agentId ->
                selectedAgentId = agentId
                draftSelections = emptyMap()
                activePicker = null
            },
            onDismiss = { activePicker = null },
        )

        NewSessionDirectorySheet(
            visible = activePicker == NewSessionPicker.DIRECTORY,
            currentChoice = directoryChoice,
            recentProjects = availableProjects,
            canBrowse = isDeviceAccessible,
            onSelect = { choice ->
                directoryChoice = choice
                activePicker = null
            },
            onBrowse = { activePicker = NewSessionPicker.DIRECTORY_BROWSER },
            onCustomPath = { activePicker = NewSessionPicker.CUSTOM_PATH },
            onDismiss = { activePicker = null },
        )

        DeviceDirectoryBrowserSheet(
            visible = activePicker == NewSessionPicker.DIRECTORY_BROWSER && selectedDevice != null,
            deviceId = selectedDeviceId,
            deviceName = selectedDeviceName.orEmpty(),
            initialPath = directoryChoice.browseSeedPath,
            state = state,
            onSelectPath = { chosen ->
                directoryChoice = NewSessionDirectoryChoice.fromPreset(chosen)
                activePicker = null
            },
            onDismiss = { activePicker = null },
        )

        if (activePicker == NewSessionPicker.CUSTOM_PATH) {
            NativeRenameDialog(
                title = "输入工作目录",
                initialValue = directoryChoice.rpcCwd.orEmpty(),
                placeholder = "~/code/project",
                confirmLabel = "确定",
                onConfirm = { entered ->
                    directoryChoice = NewSessionDirectoryChoice.fromPreset(entered)
                    activePicker = null
                },
                onDismiss = { activePicker = null },
            )
        }
    }
}

@Composable
private fun WebCapsuleChip(
    title: String,
    disabled: Boolean,
    onClick: () -> Unit,
    leading: @Composable () -> Unit,
) {
    val c = Afield.colors
    Row(
        Modifier
            .height(36.dp)
            .clip(RoundedCornerShape(50))
            .border(1.dp, c.secondaryControlStroke, RoundedCornerShape(50))
            .graphicsLayer { alpha = if (disabled) 0.45f else 1f }
            .pressable(Press.Dim, enabled = !disabled, onClick = onClick)
            .padding(horizontal = 14.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(7.dp),
    ) {
        leading()
        AfieldText(title, font = AfieldFont(14f, 18f, 400), color = c.label, maxLines = 1, modifier = Modifier.widthIn(max = 180.dp))
        AfieldSymbol("ChevronDown", size = 12.dp, tint = c.label.copy(alpha = 0.60f))
    }
}

@Composable
private fun DeviceStatusBadge(
    device: ListDevicesResponseDeviceRecord,
    isPaired: Boolean,
    resolvedColor: String? = device.color,
) {
    DeviceStatusDotWithLock(
        device = device,
        isPaired = isPaired,
        isDowngraded = false,
        compactLeading = true,
        resolvedColor = resolvedColor,
    )
}

@Composable
private fun NewSessionDeviceSheet(
    visible: Boolean,
    devices: List<ListDevicesResponseDeviceRecord>,
    selectedDeviceId: String,
    state: AppState,
    onSelect: (String) -> Unit,
    onDismiss: () -> Unit,
) {
    AfieldSheet(visible = visible, onDismiss = onDismiss, allowsLarge = true) {
        val c = Afield.colors
        val online = devices.filter { it.presence == "online" }
        val offline = devices.filter { it.presence != "online" }

        SheetHeader(title = "选择设备") { onDismiss() }

        Column(
            Modifier
                .fillMaxWidth()
                .weight(1f)
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp, vertical = 10.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            if (online.isNotEmpty()) {
                PickerGroupCard(header = if (offline.isNotEmpty()) "在线设备" else null) {
                    online.forEachIndexed { idx, dev ->
                        if (idx > 0) PickerDivider()
                        DevicePickerRow(dev, dev.id == selectedDeviceId, state) { onSelect(dev.id) }
                    }
                }
            }
            if (offline.isNotEmpty()) {
                PickerGroupCard(header = if (online.isEmpty()) "设备" else "离线设备") {
                    offline.forEachIndexed { idx, dev ->
                        if (idx > 0) PickerDivider()
                        DevicePickerRow(dev, dev.id == selectedDeviceId, state) { onSelect(dev.id) }
                    }
                }
            }
            if (devices.isEmpty()) {
                AfieldText("暂无已连接设备", font = AfieldFonts.subheadline, color = c.secondaryLabel, modifier = Modifier.padding(12.dp))
            }
            Spacer(Modifier.height(16.dp))
        }
    }
}

@Composable
private fun DevicePickerRow(
    device: ListDevicesResponseDeviceRecord,
    selected: Boolean,
    state: AppState,
    onClick: () -> Unit,
) {
    val c = Afield.colors
    val online = device.presence == "online"
    val paired = state.isDevicePaired(device.id)
    val shared = state.isSharedDevice(device)
    val ownerHint = device.ownerDisplayName?.trim()?.takeIf { it.isNotEmpty() }
    val (statusText, isWarning) = when {
        !online -> "离线" to false
        device.modeHint == "encrypted" && !paired -> "待配对" to true
        device.modeHint == "encrypted" -> "已加密" to false
        else -> "在线" to false
    }

    Row(
        Modifier
            .fillMaxWidth()
            .graphicsLayer { alpha = if (online) 1f else 0.6f }
            .pressable(Press.Dim, enabled = online, onClick = onClick)
            .padding(vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        DeviceStatusBadge(device, paired, resolvedColor = state.resolveDeviceColor(device.id))
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(1.dp)) {
            AfieldText(
                state.resolveDeviceName(device.id),
                font = AfieldFonts.body,
                weight = if (selected) 600 else 400,
                color = if (online) c.label else c.secondaryLabel,
                maxLines = 1,
            )
            if (shared) {
                AfieldText(
                    if (ownerHint != null) "由 $ownerHint 共享" else "共享设备",
                    font = AfieldFonts.caption,
                    color = c.secondaryLabel,
                    maxLines = 1,
                )
            }
        }
        AfieldText(statusText, font = AfieldFonts.subheadline, color = if (isWarning) c.orange else c.secondaryLabel)
        if (selected) {
            AfieldSymbol("Check", size = 16.dp, tint = c.label)
        }
    }
}

@Composable
private fun NewSessionAgentSheet(
    visible: Boolean,
    agents: List<AapAgentDescriptor>,
    selectedAgentId: String,
    deviceName: String?,
    onSelect: (String) -> Unit,
    onDismiss: () -> Unit,
) {
    AfieldSheet(visible = visible, onDismiss = onDismiss, allowsLarge = true) {
        val c = Afield.colors
        SheetHeader(title = "选择 Agent") { onDismiss() }

        Column(
            Modifier
                .fillMaxWidth()
                .weight(1f)
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp, vertical = 10.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            PickerGroupCard(header = deviceName?.takeIf { it.isNotBlank() }) {
                agents.forEachIndexed { idx, agent ->
                    if (idx > 0) PickerDivider()
                    val selected = agent.id == selectedAgentId
                    val (meta, warning) = when {
                        !agent.errorMessage.isNullOrBlank() -> agent.errorMessage!! to true
                        agent.status == "ready" -> agent.version?.takeIf { it.isNotBlank() }?.let { "v${it.trimStart('v', 'V')}" to false }
                        agent.status == "auth_required" -> "需要登录" to true
                        agent.status == "disabled" -> "已停用" to false
                        agent.status == "unavailable" || agent.status == "not_installed" -> "未安装" to true
                        else -> agent.status.takeIf { it.isNotBlank() }?.let { it to false }
                    } ?: (null to false)

                    Row(
                        Modifier
                            .fillMaxWidth()
                            .pressable(Press.Dim) { onSelect(agent.id) }
                            .padding(vertical = 10.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        AfieldSymbol(agentSymbolName(agent.id), size = 20.dp, tint = c.label)
                        AfieldText(
                            agentDisplayName(agent.id, agent.title),
                            font = AfieldFonts.body,
                            weight = if (selected) 600 else 400,
                            color = c.label,
                            maxLines = 1,
                            modifier = Modifier.weight(1f),
                        )
                        if (meta != null) {
                            AfieldText(meta, font = AfieldFonts.subheadline, color = if (warning) c.orange else c.secondaryLabel, maxLines = 1)
                        }
                        if (selected) {
                            AfieldSymbol("Check", size = 16.dp, tint = c.label)
                        }
                    }
                }
            }
            Spacer(Modifier.height(16.dp))
        }
    }
}

@Composable
private fun NewSessionDirectorySheet(
    visible: Boolean,
    currentChoice: NewSessionDirectoryChoice,
    recentProjects: List<SidebarProjectInput>,
    canBrowse: Boolean,
    onSelect: (NewSessionDirectoryChoice) -> Unit,
    onBrowse: () -> Unit,
    onCustomPath: () -> Unit,
    onDismiss: () -> Unit,
) {
    AfieldSheet(visible = visible, onDismiss = onDismiss, allowsLarge = true) {
        val c = Afield.colors
        SheetHeader(title = "选择工作目录") { onDismiss() }

        Column(
            Modifier
                .fillMaxWidth()
                .weight(1f)
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp, vertical = 10.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            PickerGroupCard {
                DirectoryChoiceRow(
                    symbol = "MessageSquareText",
                    title = "不选择项目",
                    trailing = "临时对话",
                    monoTrailing = false,
                    selected = currentChoice == NewSessionDirectoryChoice.NoProject,
                ) { onSelect(NewSessionDirectoryChoice.NoProject) }
                PickerDivider()
                DirectoryChoiceRow(
                    symbol = "House",
                    title = "主目录",
                    trailing = "~",
                    monoTrailing = true,
                    selected = currentChoice == NewSessionDirectoryChoice.Home,
                ) { onSelect(NewSessionDirectoryChoice.Home) }
            }

            if (recentProjects.isNotEmpty()) {
                PickerGroupCard(header = "最近项目") {
                    recentProjects.forEachIndexed { idx, proj ->
                        if (idx > 0) PickerDivider()
                        val selected = currentChoice == NewSessionDirectoryChoice.Path(proj.cwd)
                        Row(
                            Modifier
                                .fillMaxWidth()
                                .pressable(Press.Dim) { onSelect(NewSessionDirectoryChoice.Path(proj.cwd)) }
                                .padding(vertical = 9.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            AfieldSymbol("Folder", size = 18.dp, tint = c.secondaryLabel)
                            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                AfieldText(proj.name, font = AfieldFonts.body, weight = if (selected) 600 else 400, color = c.label, maxLines = 1)
                                AfieldText(abbreviateHomePath(proj.cwd), font = AfieldFonts.caption, color = c.secondaryLabel, mono = true, maxLines = 1)
                            }
                            if (selected) AfieldSymbol("Check", size = 16.dp, tint = c.label)
                        }
                    }
                }
            }

            PickerGroupCard {
                Row(
                    Modifier
                        .fillMaxWidth()
                        .graphicsLayer { alpha = if (canBrowse) 1f else 0.5f }
                        .pressable(Press.Dim, enabled = canBrowse, onClick = onBrowse)
                        .padding(vertical = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    AfieldSymbol("Folder", size = 18.dp, tint = c.secondaryLabel)
                    AfieldText("浏览文件夹…", font = AfieldFonts.body, color = c.label, modifier = Modifier.weight(1f))
                    AfieldSymbol("ChevronRight", size = 14.dp, tint = c.secondaryLabel)
                }
                PickerDivider()
                Row(
                    Modifier
                        .fillMaxWidth()
                        .pressable(Press.Dim, onClick = onCustomPath)
                        .padding(vertical = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    AfieldSymbol("SquareTerminal", size = 18.dp, tint = c.secondaryLabel)
                    AfieldText("输入路径…", font = AfieldFonts.body, color = c.label, modifier = Modifier.weight(1f))
                    AfieldSymbol("ChevronRight", size = 14.dp, tint = c.secondaryLabel)
                }
            }
            Spacer(Modifier.height(16.dp))
        }
    }
}

@Composable
private fun DirectoryChoiceRow(
    symbol: String,
    title: String,
    trailing: String,
    monoTrailing: Boolean,
    selected: Boolean,
    onClick: () -> Unit,
) {
    val c = Afield.colors
    Row(
        Modifier
            .fillMaxWidth()
            .pressable(Press.Dim, onClick = onClick)
            .padding(vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        AfieldSymbol(symbol, size = 18.dp, tint = c.secondaryLabel)
        AfieldText(title, font = AfieldFonts.body, weight = if (selected) 600 else 400, color = c.label, modifier = Modifier.weight(1f))
        AfieldText(trailing, font = AfieldFonts.subheadline, color = c.secondaryLabel, mono = monoTrailing)
        if (selected) AfieldSymbol("Check", size = 16.dp, tint = c.label)
    }
}

@Composable
private fun DeviceDirectoryBrowserSheet(
    visible: Boolean,
    deviceId: String,
    deviceName: String,
    initialPath: String,
    state: AppState,
    onSelectPath: (String) -> Unit,
    onDismiss: () -> Unit,
) {
    AfieldSheet(visible = visible, onDismiss = onDismiss, allowsLarge = true, initialLarge = true) {
        val c = Afield.colors
        var currentPath by remember(visible, deviceId, initialPath) { mutableStateOf(initialPath.ifBlank { "~" }) }
        var resolvedPath by remember(visible, deviceId) { mutableStateOf(initialPath.ifBlank { "~" }) }
        var entries by remember(visible, deviceId) { mutableStateOf<List<FsEntry>>(emptyList()) }
        var loading by remember(visible, deviceId) { mutableStateOf(false) }
        var loadError by remember(visible, deviceId) { mutableStateOf<String?>(null) }

        LaunchedEffect(visible, deviceId, currentPath) {
            if (!visible || deviceId.isBlank()) return@LaunchedEffect
            loading = true
            loadError = null
            try {
                val res = state.listDeviceDirectory(deviceId, currentPath)
                resolvedPath = res.path
                entries = res.entries.filter { it.kind == "dir" }.sortedBy { it.name.lowercase() }
            } catch (e: CancellationException) {
                throw e
            } catch (err: Throwable) {
                loadError = err.message ?: "无法读取目录"
            } finally {
                loading = false
            }
        }

        SheetHeader(title = deviceName.ifBlank { "浏览文件夹" }) { onDismiss() }

        Column(
            Modifier
                .fillMaxWidth()
                .weight(1f)
                .padding(horizontal = 20.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            // Current path pill + Up button
            Row(
                Modifier
                    .fillMaxWidth()
                    .clip(continuousRect(16.dp))
                    .background(c.sheetCard)
                    .padding(horizontal = 14.dp, vertical = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                val parentPath = resolvedPath.trimEnd('/').substringBeforeLast('/', "").ifEmpty { "/" }
                if (resolvedPath != "/" && parentPath != resolvedPath) {
                    Box(
                        Modifier
                            .size(28.dp)
                            .clip(CircleShape)
                            .background(c.groupedFill)
                            .pressable(Press.Scale, label = "上级目录") { currentPath = parentPath },
                        contentAlignment = Alignment.Center,
                    ) {
                        AfieldSymbol("ArrowLeft", size = 14.dp, tint = c.label)
                    }
                }
                AfieldText(abbreviateHomePath(resolvedPath), font = AfieldFonts.caption, color = c.label, mono = true, maxLines = 1, modifier = Modifier.weight(1f))
            }

            Box(Modifier.weight(1f).fillMaxWidth()) {
                when {
                    loading -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { AfieldSpinner(20.dp) }
                    loadError != null -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                        AfieldText(loadError!!, font = AfieldFonts.footnote, color = c.red, align = TextAlign.Center)
                    }
                    entries.isEmpty() -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                        AfieldText("此目录下没有子文件夹", font = AfieldFonts.subheadline, color = c.secondaryLabel)
                    }
                    else -> Column(
                        Modifier
                            .fillMaxSize()
                            .verticalScroll(rememberScrollState()),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        PickerGroupCard {
                            entries.forEachIndexed { idx, entry ->
                                if (idx > 0) PickerDivider()
                                Row(
                                    Modifier
                                        .fillMaxWidth()
                                        .pressable(Press.Dim) { currentPath = entry.path }
                                        .padding(vertical = 10.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                                ) {
                                    AfieldSymbol("Folder", size = 18.dp, tint = c.secondaryLabel)
                                    AfieldText(entry.name, font = AfieldFonts.body, color = c.label, maxLines = 1, modifier = Modifier.weight(1f))
                                    AfieldSymbol("ChevronRight", size = 14.dp, tint = c.tertiaryLabel)
                                }
                            }
                        }
                        Spacer(Modifier.height(12.dp))
                    }
                }
            }

            GlassButton(
                title = "选择此目录",
                symbol = "Check",
                prominent = true,
                modifier = Modifier.fillMaxWidth().padding(bottom = 18.dp),
                onClick = { onSelectPath(resolvedPath) },
            )
        }
    }
}

@Composable
private fun PickerGroupCard(header: String? = null, content: @Composable () -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        if (header != null) {
            AfieldText(header, font = AfieldFonts.footnote, weight = 600, color = Afield.colors.secondaryLabel, modifier = Modifier.padding(horizontal = 8.dp))
        }
        Column(
            Modifier
                .fillMaxWidth()
                .clip(continuousRect(AfieldMetrics.sheetCardCornerRadius))
                .background(Afield.colors.sheetCard)
                .padding(horizontal = 16.dp, vertical = 4.dp),
        ) {
            content()
        }
    }
}

@Composable
private fun PickerDivider(indent: androidx.compose.ui.unit.Dp = 30.dp) {
    AfieldHairline(indent = indent)
}

internal fun agentSymbolName(agentId: String): String =
    dev.afield.v1.design.resolveAgentIconName(agentId)

internal fun agentDisplayName(agentId: String, fallback: String?): String =
    dev.afield.v1.design.resolveAgentDisplayName(agentId, fallback)

private val homePrefixRegex = Regex("^/(Users|home)/[^/]+")

internal fun abbreviateHomePath(path: String): String =
    homePrefixRegex.replace(path, "~")
