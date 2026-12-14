package dev.afield.v3.ui

import android.content.Intent
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import dev.afield.v3.AppState
import dev.afield.v3.DeviceSettingsRequest
import dev.afield.v3.DeviceSettingsSection
import dev.afield.v3.SasPairingUiState
import dev.afield.v3.core.auth.ControlHttpException
import dev.afield.v3.core.auth.DeviceShareInviteView
import dev.afield.v3.core.auth.DeviceShareMemberView
import dev.afield.v3.core.bridge.BridgeRoute
import dev.afield.v3.core.generated.ListDevicesResponseDeviceRecord
import dev.afield.v3.core.merge.SidebarTree
import dev.afield.v3.core.push.NotificationDeviceColor
import dev.afield.v3.core.security.SasCrypto
import dev.afield.v3.core.sync.DeviceSync
import dev.afield.v3.design.Afield
import dev.afield.v3.design.AfieldFonts
import dev.afield.v3.design.AfieldHairline
import dev.afield.v3.design.AfieldMetrics
import dev.afield.v3.design.AfieldSheet
import dev.afield.v3.design.AfieldSheetNavStack
import dev.afield.v3.design.AfieldSpinner
import dev.afield.v3.design.AfieldSwitch
import dev.afield.v3.design.AfieldSymbol
import dev.afield.v3.design.AfieldText
import dev.afield.v3.design.AccountAvatar
import dev.afield.v3.design.AgentIcon
import dev.afield.v3.design.LocalDark
import dev.afield.v3.design.LocalWebBackdrop
import dev.afield.v3.design.Press
import dev.afield.v3.design.SheetLargeTitleHeader
import dev.afield.v3.design.SheetSubpageHeader
import dev.afield.v3.design.continuousRect
import dev.afield.v3.design.pressable
import dev.afield.v3.design.style
import kotlinx.coroutines.launch
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale

/**
 * 1:1 Android counterpart to iOS `DeviceSettingsSheet.swift` & Web `DeviceSettingsDialog`:
 * - Owner: `通用`, `远程与加密`, `外部控制` (normal only), `分享` (native), `已隐藏` (native).
 * - Collaborator (`ownership == "shared"`): `通用` (native read-only name + local 16-color override + Leave Share),
 *   `远程与加密` (native pair/unpair/fingerprint ONLY when encrypted/paired), `已隐藏` (native).
 */
@Composable
fun DeviceSettingsSheet(
    state: AppState,
    request: DeviceSettingsRequest?,
) {
    AfieldSheet(
        visible = request != null,
        onDismiss = {
            state.closeDeviceSettingsSheet()
            state.refreshNow()
        },
        allowsLarge = true,
        initialLarge = true,
    ) {
        val current = request ?: return@AfieldSheet
        val c = Afield.colors
        val device = state.devices.firstOrNull { it.id == current.deviceId }
        val deviceName = state.resolveDeviceName(current.deviceId)
        val isShared = state.isSharedDevice(device)
        val ownerName = device?.ownerDisplayName?.trim()?.takeIf { it.isNotEmpty() } ?: "共享设备"
        val isEncrypted = device?.modeHint == "encrypted"
        val isPaired = state.isDevicePaired(current.deviceId)
        val isNormalDowngraded = device != null && state.isDeviceNormalDowngraded(device)
        val deviceOnline = device?.presence == "online"
        val deviceAccessible = device != null && state.isDeviceAccessible(device)
        val pairedClientsRev = state.pairedClientsRevision(current.deviceId)
        val resolvedColor = state.resolveDeviceColor(current.deviceId)

        val visibleSections = remember(isShared, isEncrypted, isPaired) {
            if (isShared) {
                buildList {
                    add(DeviceSettingsSection.GENERAL)
                    if (isEncrypted || isPaired) add(DeviceSettingsSection.ENCRYPTION)
                    add(DeviceSettingsSection.HIDDEN)
                }
            } else {
                buildList {
                    add(DeviceSettingsSection.GENERAL)
                    add(DeviceSettingsSection.ENCRYPTION)
                    if (!isEncrypted) add(DeviceSettingsSection.PERMISSIONS)
                    add(DeviceSettingsSection.SHARING)
                    add(DeviceSettingsSection.HIDDEN)
                }
            }
        }

        var activeSection by remember(current.deviceId, current.initialSection, visibleSections) {
            mutableStateOf(current.initialSection?.takeIf { it in visibleSections })
        }

        LaunchedEffect(current.deviceId) {
            if (deviceAccessible) {
                state.refreshDeviceProjects(current.deviceId)
            }
        }

        BackHandler(enabled = activeSection != null) {
            activeSection = null
        }

        val hiddenItems = state.hiddenItemsForDevice(current.deviceId)
        val hiddenCount = hiddenItems.hiddenProjects.size + hiddenItems.hiddenSessions.size

        AfieldSheetNavStack(
            currentPage = activeSection,
            depth = if (activeSection == null) 0 else 1,
            onClose = { state.closeDeviceSettingsSheet() },
            modifier = Modifier.fillMaxWidth().weight(1f),
        ) { section ->
            if (section == null) {
                SheetLargeTitleHeader(title = "设备设置", showCloseButton = false)
            } else {
                SheetSubpageHeader(title = section.title, onBack = { activeSection = null })
            }
            when {
                section == null -> {
                    Column(
                        Modifier
                            .fillMaxSize()
                            .verticalScroll(rememberScrollState())
                            .padding(horizontal = 20.dp, vertical = 10.dp),
                        verticalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        // Device name + semantic badge header
                        Row(
                            Modifier.padding(horizontal = 4.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            if (device != null) {
                                DeviceStatusDotWithLock(
                                    device = device,
                                    isPaired = isPaired,
                                    isDowngraded = state.isDeviceDowngraded(device),
                                    compactLeading = true,
                                    resolvedColor = resolvedColor,
                                )
                            } else {
                                Box(
                                    Modifier
                                        .size(8.dp)
                                        .clip(CircleShape)
                                        .background(if (deviceOnline) semanticDeviceColor(current.deviceId, resolvedColor) else c.tertiaryLabel),
                                )
                            }
                            AfieldText(deviceName, font = AfieldFonts.subheadline, weight = 500, color = c.secondaryLabel, maxLines = 1)
                            if (isShared) {
                                Box(
                                    Modifier
                                        .clip(RoundedCornerShape(50))
                                        .background(c.groupedFill)
                                        .padding(horizontal = 8.dp, vertical = 2.dp),
                                ) {
                                    AfieldText("由 $ownerName 共享", font = AfieldFonts.caption2, weight = 500, color = c.secondaryLabel, maxLines = 1)
                                }
                            } else if (isNormalDowngraded) {
                                AfieldSymbol("ShieldAlert", size = 14.dp, tint = c.orange)
                            } else if (isEncrypted) {
                                AfieldSymbol(
                                    if (isPaired) "Lock" else "ShieldAlert",
                                    size = 13.dp,
                                    tint = if (isPaired) c.green else c.orange,
                                )
                            }
                        }

                        if (isNormalDowngraded) {
                            DowngradeRecoveryBannerCard(onReconnect = { state.requestNormalFallbackConfirm(current.deviceId) })
                        }

                        // Grouped native section list matching iOS `DeviceSettingsSheet`
                        Column(
                            Modifier
                                .fillMaxWidth()
                                .clip(continuousRect(AfieldMetrics.sheetCardCornerRadius))
                                .background(c.sheetCard),
                        ) {
                            visibleSections.forEachIndexed { idx, sec ->
                                if (idx > 0) {
                                    AfieldHairline(indent = 56.dp)
                                }
                                val iconName = if (sec == DeviceSettingsSection.ENCRYPTION && isEncrypted) "Lock" else sec.symbol
                                Row(
                                    Modifier
                                        .fillMaxWidth()
                                        .height(54.dp)
                                        .pressable(Press.Dim) { activeSection = sec }
                                        .padding(horizontal = 18.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(14.dp),
                                ) {
                                    AfieldSymbol(iconName, size = 19.dp, tint = c.secondaryLabel)
                                    AfieldText(sec.title, font = AfieldFonts.body, color = c.label, modifier = Modifier.weight(1f))
                                    if (sec == DeviceSettingsSection.HIDDEN && hiddenCount > 0) {
                                        AfieldText("$hiddenCount", font = AfieldFonts.subheadline, color = c.secondaryLabel)
                                    }
                                    AfieldSymbol("ChevronRight", size = 14.dp, tint = c.tertiaryLabel)
                                }
                            }
                        }

                        if (isPaired) {
                            Column(
                                Modifier
                                    .fillMaxWidth()
                                    .clip(continuousRect(AfieldMetrics.sheetCardCornerRadius))
                                    .background(c.sheetCard),
                            ) {
                                Row(
                                    Modifier
                                        .fillMaxWidth()
                                        .height(54.dp)
                                        .pressable(Press.Dim) { state.requestUnpairDeviceConfirm(current.deviceId) }
                                        .padding(horizontal = 18.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(14.dp),
                                ) {
                                    AfieldSymbol("Unlink", size = 18.dp, tint = c.red)
                                    AfieldText("取消本机配对", font = AfieldFonts.body, color = c.red, modifier = Modifier.weight(1f))
                                }
                            }
                        }
                    }
                }

                section == DeviceSettingsSection.HIDDEN -> {
                    HiddenDeviceItemsSection(
                        state = state,
                        deviceId = current.deviceId,
                        deviceOnline = deviceOnline,
                        deviceAccessible = deviceAccessible,
                        hiddenItems = hiddenItems,
                    )
                }

                section == DeviceSettingsSection.SHARING && !isShared -> {
                    OwnerSharingSection(
                        state = state,
                        deviceId = current.deviceId,
                        isEncrypted = isEncrypted,
                    )
                }

                isShared && section == DeviceSettingsSection.GENERAL -> {
                    CollaboratorGeneralSection(
                        state = state,
                        deviceId = current.deviceId,
                        device = device,
                        deviceName = deviceName,
                        ownerName = ownerName,
                        resolvedColor = resolvedColor,
                    )
                }

                isShared && section == DeviceSettingsSection.ENCRYPTION -> {
                    CollaboratorEncryptionSection(
                        state = state,
                        deviceId = current.deviceId,
                        deviceName = deviceName,
                        deviceOnline = deviceOnline,
                        isEncrypted = isEncrypted,
                        isPaired = isPaired,
                        isNormalDowngraded = isNormalDowngraded,
                    )
                }

                else -> {
                    // Owner on-demand headerless WebView for `general` / `encryption` / `permissions` (destroyed on sheet close)
                    val sheetBridge = remember(current.deviceId) { state.acquireSheetBridge() }
                    val dark = LocalDark.current
                    val config = LocalConfiguration.current
                    var lastAppliedPairedRev by remember(current.deviceId, section) { mutableStateOf(pairedClientsRev) }

                    LaunchedEffect(dark, config.fontScale, sheetBridge.isReady) {
                        sheetBridge.setTheme(
                            dark = dark,
                            topDp = 0f,
                            bottomDp = 0f,
                            fontScale = dev.afield.v3.bridge.NativeWebViewBridge.bodyAnchoredWebFontScale(config.fontScale),
                            reduceMotion = false,
                            highContrast = false,
                        )
                        if (sheetBridge.isReady) {
                            sheetBridge.setSafeTop(0f)
                        }
                    }
                    // Reload Remote & Encryption sheet when `Device/watch` reports `paired_clients_updated` live.
                    LaunchedEffect(section, pairedClientsRev) {
                        if (section == DeviceSettingsSection.ENCRYPTION && pairedClientsRev > lastAppliedPairedRev) {
                            lastAppliedPairedRev = pairedClientsRev
                            sheetBridge.load()
                        }
                    }
                    LaunchedEffect(
                        current.deviceId,
                        section,
                        sheetBridge.isReady,
                        device?.name,
                        device?.color,
                        device?.presence,
                        device?.modeHint,
                        isPaired,
                    ) {
                        sheetBridge.navigate(
                            BridgeRoute(
                                kind = "device_settings",
                                deviceId = current.deviceId,
                                tab = section.wire,
                                encrypted = isEncrypted,
                                paired = if (isEncrypted) isPaired else null,
                                userId = state.auth.currentUser?.id,
                                devices = state.devicesJsonForBridge(),
                            ),
                        )
                    }

                    CompositionLocalProvider(LocalWebBackdrop provides null) {
                        WebViewHost(
                            bridge = sheetBridge,
                            owner = "device_settings:${current.deviceId}:${section.wire}",
                            modifier = Modifier.fillMaxSize(),
                            backdrop = null,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun DowngradeRecoveryBannerCard(onReconnect: () -> Unit) {
    val c = Afield.colors
    Column(
        Modifier
            .fillMaxWidth()
            .clip(continuousRect(AfieldMetrics.sheetCardCornerRadius))
            .background(c.orange.copy(alpha = 0.12f))
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Row(
            verticalAlignment = Alignment.Top,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            AfieldSymbol("ShieldAlert", size = 17.dp, tint = c.orange, modifier = Modifier.padding(top = 2.dp))
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                AfieldText("保护级别已切换为标准保护", font = AfieldFonts.subheadline, weight = 600, color = c.label)
                AfieldText(
                    "此设备已关闭端到端加密，但本机仍要求加密连接。如确认是你本人的操作，可更新信任后重新连接。",
                    font = AfieldFonts.footnote,
                    color = c.secondaryLabel,
                )
            }
        }
        Row(
            Modifier
                .fillMaxWidth()
                .height(40.dp)
                .clip(RoundedCornerShape(50))
                .background(c.orange.copy(alpha = 0.18f))
                .pressable(Press.Dim, onClick = onReconnect),
            horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            AfieldSymbol("ShieldAlert", size = 15.dp, tint = c.orange)
            AfieldText("以标准保护重新连接", font = AfieldFonts.subheadline, weight = 600, color = c.orange)
        }
    }
}

// ── Collaborator Native General Section (Read-Only Name + Local 16-Color Picker + Leave Share) ──

@Composable
private fun CollaboratorGeneralSection(
    state: AppState,
    deviceId: String,
    device: ListDevicesResponseDeviceRecord?,
    deviceName: String,
    ownerName: String,
    resolvedColor: String?,
) {
    val c = Afield.colors
    val dark = LocalDark.current
    val scope = rememberCoroutineScope()
    val localOverride = state.sharedDeviceColors[deviceId]
    val effectiveSwatch = NotificationDeviceColor.resolve(deviceId, resolvedColor)
    var leaveConfirmOpen by remember { mutableStateOf(false) }
    var leaving by remember { mutableStateOf(false) }

    Column(
        Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 20.dp, vertical = 10.dp),
        verticalArrangement = Arrangement.spacedBy(18.dp),
    ) {
        // Read-only shared device metadata
        Column(
            Modifier
                .fillMaxWidth()
                .clip(continuousRect(AfieldMetrics.sheetCardCornerRadius))
                .background(c.sheetCard),
        ) {
            DeviceInfoKeyValueRow("设备名称", deviceName)
            AfieldHairline(indent = 18.dp)
            DeviceInfoKeyValueRow("共享来源", "由 $ownerName 共享")
            AfieldHairline(indent = 18.dp)
            DeviceInfoKeyValueRow("在线状态", if (device?.presence == "online") "在线" else "离线")
            AfieldHairline(indent = 18.dp)
            DeviceInfoKeyValueRow("保护模式", if (device?.modeHint == "encrypted") "端到端加密" else "标准保护")
            device?.platform?.takeIf { it.isNotBlank() }?.let { plat ->
                AfieldHairline(indent = 18.dp)
                DeviceInfoKeyValueRow("系统平台", formatDevicePlatform(plat))
            }
        }

        // Local 16-color swatch picker (2 rows x 8 cols; saved strictly on this device)
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(
                Modifier.fillMaxWidth().padding(horizontal = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                AfieldText("本机设备标识色", font = AfieldFonts.subheadline, weight = 500, color = c.secondaryLabel, modifier = Modifier.weight(1f))
                if (localOverride != null) {
                    AfieldText(
                        "恢复默认",
                        font = AfieldFonts.footnote,
                        weight = 500,
                        color = c.label,
                        modifier = Modifier.pressable(Press.Dim) { state.setLocalSharedDeviceColor(deviceId, null) },
                    )
                }
            }
            Column(
                Modifier
                    .fillMaxWidth()
                    .clip(continuousRect(AfieldMetrics.sheetCardCornerRadius))
                    .background(c.sheetCard)
                    .padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                val rows = NotificationDeviceColor.paletteOrder.chunked(8)
                for (rowColors in rows) {
                    Row(
                        Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        for (swatch in rowColors) {
                            val selected = effectiveSwatch == swatch
                            val fill = Color(swatch.uiArgb(dark))
                            Box(
                                Modifier
                                    .size(32.dp)
                                    .clip(CircleShape)
                                    .then(
                                        if (selected) Modifier.border(2.dp, c.label, CircleShape).padding(3.dp)
                                        else Modifier.padding(3.dp),
                                    )
                                    .clip(CircleShape)
                                    .background(fill)
                                    .pressable(Press.Dim, label = swatch.wire) {
                                        state.setLocalSharedDeviceColor(deviceId, swatch.wire)
                                    },
                                contentAlignment = Alignment.Center,
                            ) {
                                if (selected) {
                                    AfieldSymbol("Check", size = 12.dp, tint = Color.White)
                                }
                            }
                        }
                    }
                }
                AfieldText(
                    "仅在本机生效，不会修改设备所有者的标识色设置。",
                    font = AfieldFonts.caption,
                    color = c.secondaryLabel,
                )
            }
        }

        // Leave Share destructive card
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            AfieldText("退出共享", font = AfieldFonts.subheadline, weight = 500, color = c.secondaryLabel, modifier = Modifier.padding(horizontal = 4.dp))
            Column(
                Modifier
                    .fillMaxWidth()
                    .clip(continuousRect(AfieldMetrics.sheetCardCornerRadius))
                    .background(c.sheetCard)
                    .padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                AfieldText(
                    "退出后将从设备列表中移除这台电脑，本端保存的加密配对记录也会一并清除；如需再次访问需要对方重新邀请。",
                    font = AfieldFonts.footnote,
                    color = c.secondaryLabel,
                )
                Row(
                    Modifier
                        .fillMaxWidth()
                        .height(44.dp)
                        .clip(RoundedCornerShape(50))
                        .background(c.red.copy(alpha = 0.12f))
                        .pressable(Press.Dim, enabled = !leaving) { leaveConfirmOpen = true },
                    horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    if (leaving) {
                        AfieldSpinner(15.dp, color = c.red)
                    } else {
                        AfieldSymbol("LogOut", size = 16.dp, tint = c.red)
                    }
                    AfieldText("退出共享", font = AfieldFonts.subheadline, weight = 600, color = c.red)
                }
            }
        }

        Spacer(Modifier.height(16.dp))
    }

    if (leaveConfirmOpen) {
        NativeConfirmDialog(
            title = "退出「$deviceName」的共享？",
            message = "退出后你将无法再访问这台电脑，本端保存的加密配对记录也会一并清除。",
            confirmLabel = "退出共享",
            cancelLabel = "取消",
            destructive = true,
            busy = leaving,
            onDismiss = { if (!leaving) leaveConfirmOpen = false },
            onConfirm = {
                if (leaving) return@NativeConfirmDialog
                leaving = true
                scope.launch {
                    try {
                        state.leaveSharedDevice(deviceId)
                        leaveConfirmOpen = false
                    } catch (err: Throwable) {
                        state.showToast(err.message ?: "退出共享失败", "danger")
                    } finally {
                        leaving = false
                    }
                }
            },
        )
    }
}

// ── Collaborator Native Encryption Section (Pair / Fingerprint / Unpair — Zero Owner Leakage) ──

@Composable
private fun CollaboratorEncryptionSection(
    state: AppState,
    deviceId: String,
    deviceName: String,
    deviceOnline: Boolean,
    isEncrypted: Boolean,
    isPaired: Boolean,
    isNormalDowngraded: Boolean,
) {
    val c = Afield.colors
    val trust = remember(state.trustStoreRevision, deviceId) { state.trustStore.record(deviceId) }

    Column(
        Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 20.dp, vertical = 10.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        if (isNormalDowngraded) {
            DowngradeRecoveryBannerCard(onReconnect = { state.requestNormalFallbackConfirm(deviceId) })
        }

        Column(
            Modifier
                .fillMaxWidth()
                .clip(continuousRect(AfieldMetrics.sheetCardCornerRadius))
                .background(c.sheetCard)
                .padding(18.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                AfieldSymbol(
                    when {
                        isNormalDowngraded -> "ShieldAlert"
                        isPaired -> "Lock"
                        else -> "ShieldCheck"
                    },
                    size = 18.dp,
                    tint = when {
                        isNormalDowngraded -> c.orange
                        isPaired -> c.green
                        else -> c.label
                    },
                )
                AfieldText(
                    when {
                        isNormalDowngraded -> "已切回标准保护（本机拦截中）"
                        isPaired -> "已完成端到端加密配对"
                        else -> "尚未与这台加密设备配对"
                    },
                    font = AfieldFonts.headline,
                    color = c.label,
                )
            }
            AfieldText(
                if (isPaired) {
                    "本机已钉扎该设备的端到端公钥。退出共享或对方撤销你的访问权限时，本机信任记录会自动清除。"
                } else {
                    "这台共享设备已开启端到端加密。点击下方按钮发起配对后，请设备所有者在电脑上核对 8 位安全码并批准。"
                },
                font = AfieldFonts.footnote,
                color = c.secondaryLabel,
            )
            if (trust != null) {
                val fp = remember(trust.devicePub) {
                    runCatching { SasCrypto.formatKeyFingerprint(trust.devicePub) }.getOrDefault(trust.devicePub)
                }
                AfieldText("设备公钥指纹：$fp", font = AfieldFonts.caption, color = c.secondaryLabel, mono = true)
            }
            if (!isPaired && isEncrypted && deviceOnline) {
                Row(
                    Modifier
                        .fillMaxWidth()
                        .height(44.dp)
                        .clip(RoundedCornerShape(50))
                        .background(c.primaryControlBackground)
                        .pressable(Press.Dim) {
                            state.closeDeviceSettingsSheet()
                            state.sasPairingSheet = SasPairingUiState.Ready(deviceId, deviceName)
                        },
                    horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    AfieldSymbol("ShieldCheck", size = 16.dp, tint = c.primaryControlForeground)
                    AfieldText("核对 8 位安全码并连接", font = AfieldFonts.subheadline, weight = 600, color = c.primaryControlForeground)
                }
            }
            if (isPaired) {
                Row(
                    Modifier
                        .fillMaxWidth()
                        .height(44.dp)
                        .clip(RoundedCornerShape(50))
                        .background(c.red.copy(alpha = 0.12f))
                        .pressable(Press.Dim) { state.requestUnpairDeviceConfirm(deviceId) },
                    horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    AfieldSymbol("Unlink", size = 16.dp, tint = c.red)
                    AfieldText("解除本机信任并取消配对", font = AfieldFonts.subheadline, weight = 600, color = c.red)
                }
            }
        }
    }
}

// ── Owner Native Sharing Section (`device-share-panel.tsx` PR #1068 1:1 parity) ──

@Composable
private fun OwnerSharingSection(
    state: AppState,
    deviceId: String,
    isEncrypted: Boolean,
) {
    val c = Afield.colors
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()

    var shares by remember(deviceId) { mutableStateOf<List<DeviceShareMemberView>>(emptyList()) }
    var invites by remember(deviceId) { mutableStateOf<List<DeviceShareInviteView>>(emptyList()) }
    var loading by remember(deviceId) { mutableStateOf(true) }
    var loaded by remember(deviceId) { mutableStateOf(false) }
    var errorMsg by remember(deviceId) { mutableStateOf<String?>(null) }
    var userEnabled by remember(deviceId) { mutableStateOf(false) }

    // Secondary "Create Share Link" modal state (expiry-only, reusable max_uses = 20)
    var createModalOpen by remember(deviceId) { mutableStateOf(false) }
    var expiryHours by remember(deviceId) { mutableIntStateOf(168) } // 7 days default
    var creating by remember(deviceId) { mutableStateOf(false) }
    var createdShareUrl by remember(deviceId) { mutableStateOf<String?>(null) }

    // Disable-all confirmation state
    var disableConfirmOpen by remember(deviceId) { mutableStateOf(false) }
    var disabling by remember(deviceId) { mutableStateOf(false) }

    // Per-item removal / revocation state
    var removingMember by remember(deviceId) { mutableStateOf<DeviceShareMemberView?>(null) }
    var removingBusy by remember(deviceId) { mutableStateOf(false) }
    var revokingInviteId by remember(deviceId) { mutableStateOf<String?>(null) }

    fun formatShareError(err: Throwable, fallback: String): String =
        if (err is ControlHttpException && err.isNotFound) {
            "当前服务端暂未启用设备共享接口，请确认服务端已升级至支持设备共享的版本。"
        } else {
            err.message?.takeIf { it.isNotBlank() } ?: fallback
        }

    fun reload() {
        scope.launch {
            loading = true
            errorMsg = null
            try {
                val res = state.listDeviceShares(deviceId)
                shares = res.shares
                invites = res.invites
                loaded = true
            } catch (err: Throwable) {
                errorMsg = formatShareError(err, "无法加载共享成员列表。")
            } finally {
                loading = false
            }
        }
    }

    LaunchedEffect(deviceId) {
        userEnabled = false
        loaded = false
        createModalOpen = false
        createdShareUrl = null
        reload()
    }

    val hasActive = shares.isNotEmpty() || invites.isNotEmpty()
    val sharingOn = DeviceSync.isDeviceSharingMasterEnabled(
        sharesCount = shares.size,
        invitesCount = invites.size,
        userEnabled = userEnabled,
    )

    Column(
        Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 20.dp, vertical = 10.dp),
        verticalArrangement = Arrangement.spacedBy(18.dp),
    ) {
        AfieldText(
            "开启后可生成邀请链接，让他人协作使用这台电脑上的对话、文件与终端。协作者无法修改设备设置、查看日志或管理 Agent。",
            font = AfieldFonts.footnote,
            color = c.secondaryLabel,
            modifier = Modifier.padding(horizontal = 4.dp),
        )

        if (isEncrypted) {
            HiddenNoticeCard(
                symbol = "Lock",
                text = "这台电脑已开启端到端加密：对方接受邀请后，还需要在本机核对 8 位安全码并由你批准才能接入。",
            )
        }

        // 1. Master toggle card (+ "生成分享链接" entry once turned ON)
        Column(
            Modifier
                .fillMaxWidth()
                .clip(continuousRect(AfieldMetrics.sheetCardCornerRadius))
                .background(c.sheetCard),
        ) {
            if (errorMsg != null && !loaded) {
                Column(
                    Modifier
                        .fillMaxWidth()
                        .padding(16.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                ) {
                    AfieldText(errorMsg!!, font = AfieldFonts.subheadline, color = c.red, align = TextAlign.Center)
                    Box(
                        Modifier
                            .clip(RoundedCornerShape(50))
                            .background(c.groupedFill)
                            .pressable(Press.Dim) { reload() }
                            .padding(horizontal = 14.dp, vertical = 7.dp),
                    ) {
                        AfieldText("重试", font = AfieldFonts.footnote, weight = 500, color = c.label)
                    }
                }
            } else {
                Row(
                    Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 14.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                        AfieldText("允许分享这台电脑", font = AfieldFonts.body, weight = 500, color = c.label)
                        if (sharingOn) {
                            AfieldText(
                                "关闭后将断开并移除全部协作者与有效邀请链接。",
                                font = AfieldFonts.caption,
                                color = c.secondaryLabel,
                            )
                        }
                    }
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        if (loading && !loaded) {
                            AfieldSpinner(14.dp, color = c.secondaryLabel)
                        }
                        AfieldSwitch(
                            checked = sharingOn,
                            enabled = loaded || !loading,
                            onChange = { checked ->
                                if (checked) {
                                    userEnabled = true
                                } else if (!hasActive) {
                                    userEnabled = false
                                } else {
                                    disableConfirmOpen = true
                                }
                            },
                        )
                    }
                }

                if (sharingOn) {
                    AfieldHairline(indent = 16.dp)
                    Column(
                        Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 16.dp, vertical = 14.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Row(
                            Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            AfieldText(
                                "生成分享链接",
                                font = AfieldFonts.body,
                                weight = 500,
                                color = c.label,
                                modifier = Modifier.weight(1f),
                            )
                            Row(
                                Modifier
                                    .height(34.dp)
                                    .clip(RoundedCornerShape(50))
                                    .background(c.primaryControlBackground)
                                    .pressable(Press.Dim) {
                                        expiryHours = 168
                                        createdShareUrl = null
                                        createModalOpen = true
                                    }
                                    .padding(horizontal = 14.dp),
                                horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                AfieldSymbol("Link", size = 14.dp, tint = c.primaryControlForeground)
                                AfieldText(
                                    "生成分享链接",
                                    font = AfieldFonts.footnote,
                                    weight = 600,
                                    color = c.primaryControlForeground,
                                )
                            }
                        }
                        AfieldText(
                            "链接仅控制何时失效，有效期内可多次接受；成员加入后不会随链接过期而自动失效。",
                            font = AfieldFonts.caption,
                            color = c.secondaryLabel,
                        )
                    }
                }
            }
        }

        // 2 & 3. Collaborators and Active Share Links (shown only while sharing is ON)
        if (sharingOn) {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                AfieldText(
                    if (shares.isNotEmpty()) "协作者 (${shares.size})" else "协作者",
                    font = AfieldFonts.subheadline,
                    weight = 500,
                    color = c.secondaryLabel,
                    modifier = Modifier.padding(horizontal = 4.dp),
                )
                Column(
                    Modifier
                        .fillMaxWidth()
                        .clip(continuousRect(AfieldMetrics.sheetCardCornerRadius))
                        .background(c.sheetCard),
                ) {
                    if (loading && shares.isEmpty()) {
                        Row(
                            Modifier.fillMaxWidth().padding(16.dp),
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            AfieldSpinner(14.dp, color = c.secondaryLabel)
                            AfieldText("正在加载…", font = AfieldFonts.subheadline, color = c.secondaryLabel)
                        }
                    } else if (shares.isEmpty()) {
                        AfieldText(
                            "还没有已加入的协作者。",
                            font = AfieldFonts.subheadline,
                            color = c.secondaryLabel,
                            modifier = Modifier.padding(16.dp),
                        )
                    } else {
                        shares.forEachIndexed { idx, member ->
                            if (idx > 0) AfieldHairline(indent = 62.dp)
                            val display = member.guestDisplayName.ifBlank { member.guestEmail ?: member.guestUserId }
                            Row(
                                Modifier
                                    .fillMaxWidth()
                                    .padding(horizontal = 16.dp, vertical = 12.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(12.dp),
                            ) {
                                AccountAvatar(
                                    name = display,
                                    size = 34.dp,
                                    avatarUrl = state.resolveAvatarUrl(member.guestAvatar),
                                    backgroundColor = c.groupedFill,
                                    textColor = c.label,
                                )
                                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                    Row(
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                                    ) {
                                        AfieldText(display, font = AfieldFonts.subheadline, weight = 500, color = c.label, maxLines = 1)
                                        Box(
                                            Modifier
                                                .clip(RoundedCornerShape(50))
                                                .background(c.groupedFill)
                                                .padding(horizontal = 6.dp, vertical = 1.dp),
                                        ) {
                                            AfieldText("协作者", font = AfieldFonts.caption2, color = c.secondaryLabel)
                                        }
                                    }
                                    val subParts = listOfNotNull(
                                        member.guestEmail?.takeIf { it.isNotBlank() && it != display },
                                        formatShortDate(member.createdAt)?.let { "加入于 $it" },
                                    )
                                    if (subParts.isNotEmpty()) {
                                        AfieldText(subParts.joinToString(" · "), font = AfieldFonts.caption, color = c.secondaryLabel, maxLines = 1)
                                    }
                                }
                                AfieldText(
                                    "移除",
                                    font = AfieldFonts.subheadline,
                                    color = c.red,
                                    modifier = Modifier.pressable(Press.Dim) { removingMember = member },
                                )
                            }
                        }
                    }
                }
            }

            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                AfieldText(
                    if (invites.isNotEmpty()) "有效的分享链接 (${invites.size})" else "有效的分享链接",
                    font = AfieldFonts.subheadline,
                    weight = 500,
                    color = c.secondaryLabel,
                    modifier = Modifier.padding(horizontal = 4.dp),
                )
                Column(
                    Modifier
                        .fillMaxWidth()
                        .clip(continuousRect(AfieldMetrics.sheetCardCornerRadius))
                        .background(c.sheetCard),
                ) {
                    if (loading && invites.isEmpty()) {
                        Row(
                            Modifier.fillMaxWidth().padding(16.dp),
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            AfieldSpinner(14.dp, color = c.secondaryLabel)
                            AfieldText("正在加载…", font = AfieldFonts.subheadline, color = c.secondaryLabel)
                        }
                    } else if (invites.isEmpty()) {
                        AfieldText(
                            "没有有效的分享链接。",
                            font = AfieldFonts.subheadline,
                            color = c.secondaryLabel,
                            modifier = Modifier.padding(16.dp),
                        )
                    } else {
                        invites.forEachIndexed { idx, inv ->
                            if (idx > 0) AfieldHairline(indent = 16.dp)
                            val headline = DeviceSync.formatShareInviteHeadline(
                                formattedExpiry = formatShortDateTime(inv.expiresAt) ?: inv.expiresAt,
                                legacyInviteeEmail = inv.inviteeEmail,
                            )
                            val subtitle = DeviceSync.formatShareInviteSubtitle(inv.useCount)
                            val revoking = revokingInviteId == inv.inviteId
                            Row(
                                Modifier
                                    .fillMaxWidth()
                                    .padding(horizontal = 16.dp, vertical = 12.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(12.dp),
                            ) {
                                AfieldSymbol("Link", size = 16.dp, tint = c.secondaryLabel)
                                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                    AfieldText(headline, font = AfieldFonts.subheadline, weight = 500, color = c.label, maxLines = 1)
                                    AfieldText(subtitle, font = AfieldFonts.caption, color = c.secondaryLabel, maxLines = 1)
                                }
                                if (revoking) {
                                    AfieldSpinner(14.dp, color = c.red)
                                } else {
                                    AfieldText(
                                        "撤销",
                                        font = AfieldFonts.subheadline,
                                        color = c.red,
                                        modifier = Modifier.pressable(Press.Dim) {
                                            if (revokingInviteId != null) return@pressable
                                            revokingInviteId = inv.inviteId
                                            scope.launch {
                                                try {
                                                    state.revokeDeviceShareInvite(deviceId, inv.inviteId)
                                                    invites = invites.filterNot { it.inviteId == inv.inviteId }
                                                    state.showToast("已撤销分享链接。", "success")
                                                } catch (err: Throwable) {
                                                    state.showToast(formatShareError(err, "撤销失败"), "danger")
                                                } finally {
                                                    revokingInviteId = null
                                                }
                                            }
                                        },
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }

        Spacer(Modifier.height(16.dp))
    }

    // Secondary Modal: Create Share Link (expiry-only; reusable max_uses = 20)
    if (createModalOpen) {
        CreateShareLinkModal(
            expiryHours = expiryHours,
            creating = creating,
            createdShareUrl = createdShareUrl,
            onExpiryChange = { expiryHours = it },
            onCreate = {
                if (creating) return@CreateShareLinkModal
                creating = true
                scope.launch {
                    try {
                        val resp = state.createDeviceShareInvite(
                            deviceId = deviceId,
                            expiresInHours = expiryHours,
                            maxUses = DeviceSync.REUSABLE_SHARE_INVITE_MAX_USES,
                        )
                        createdShareUrl = resp.shareUrl
                        invites = listOf(resp.invite) + invites.filterNot { it.inviteId == resp.invite.inviteId }
                        state.showToast("已生成分享链接。", "success")
                    } catch (err: Throwable) {
                        state.showToast(formatShareError(err, "生成分享链接失败"), "danger")
                    } finally {
                        creating = false
                    }
                }
            },
            onCopy = { url ->
                state.copyToClipboard(url)
                state.showToast("已复制邀请链接", "success")
            },
            onSystemShare = { url ->
                val intent = Intent(Intent.ACTION_SEND).apply {
                    type = "text/plain"
                    putExtra(Intent.EXTRA_TEXT, url)
                }
                runCatching { ctx.startActivity(Intent.createChooser(intent, "分享设备邀请链接")) }
            },
            onCreateAnother = { createdShareUrl = null },
            onDismiss = { if (!creating) createModalOpen = false },
        )
    }

    // Disable-all confirmation dialog when turning OFF master switch with active collaborators/links
    if (disableConfirmOpen) {
        NativeConfirmDialog(
            title = "关闭这台电脑的共享？",
            message = "关闭后将立即断开并移除所有已加入的协作者，并撤销全部有效邀请链接。再次开启时需重新生成链接邀请。",
            confirmLabel = "关闭共享",
            cancelLabel = "取消",
            destructive = true,
            busy = disabling,
            onDismiss = { if (!disabling) disableConfirmOpen = false },
            onConfirm = {
                if (disabling) return@NativeConfirmDialog
                disabling = true
                scope.launch {
                    try {
                        val res = state.disableAllDeviceSharing(deviceId, shares, invites)
                        if (!res.allSucceeded) {
                            reload()
                            val msg = res.firstFailure?.let { formatShareError(it, "关闭共享失败") } ?: "关闭共享失败"
                            state.showToast(msg, "danger")
                            return@launch
                        }
                        shares = emptyList()
                        invites = emptyList()
                        userEnabled = false
                        disableConfirmOpen = false
                        val note = if (isEncrypted && res.anyDeviceNotifyDeferred) {
                            "已关闭共享。若设备当前离线，已配对的协作者将在设备下次上线时彻底清理。"
                        } else {
                            "已关闭共享，并清空全部协作者与邀请链接。"
                        }
                        state.showToast(note, "success")
                    } catch (err: Throwable) {
                        reload()
                        state.showToast(formatShareError(err, "关闭共享失败"), "danger")
                    } finally {
                        disabling = false
                    }
                }
            },
        )
    }

    removingMember?.let { member ->
        val display = member.guestDisplayName.ifBlank { member.guestEmail ?: member.guestUserId }
        NativeConfirmDialog(
            title = "移除协作者「$display」？",
            message = "移除后，对方将立即断开连接并无法再访问这台电脑上的对话、文件和终端。",
            confirmLabel = "移除协作者",
            cancelLabel = "取消",
            destructive = true,
            busy = removingBusy,
            onDismiss = { if (!removingBusy) removingMember = null },
            onConfirm = {
                if (removingBusy) return@NativeConfirmDialog
                removingBusy = true
                scope.launch {
                    try {
                        val resp = state.revokeDeviceShare(deviceId, member.shareId)
                        shares = shares.filterNot { it.shareId == member.shareId }
                        removingMember = null
                        val note = if (isEncrypted && !resp.deviceNotified) {
                            "已移除「$display」。若设备当前离线，将在设备下次上线时彻底清理对方加密配对。"
                        } else {
                            "已移除协作者「$display」。"
                        }
                        state.showToast(note, "success")
                    } catch (err: Throwable) {
                        state.showToast(formatShareError(err, "移除协作者失败"), "danger")
                    } finally {
                        removingBusy = false
                    }
                }
            },
        )
    }
}

@Composable
private fun CreateShareLinkModal(
    expiryHours: Int,
    creating: Boolean,
    createdShareUrl: String?,
    onExpiryChange: (Int) -> Unit,
    onCreate: () -> Unit,
    onCopy: (String) -> Unit,
    onSystemShare: (String) -> Unit,
    onCreateAnother: () -> Unit,
    onDismiss: () -> Unit,
) {
    val c = Afield.colors
    androidx.compose.ui.window.Dialog(onDismissRequest = onDismiss) {
        Column(
            Modifier
                .fillMaxWidth()
                .clip(continuousRect(24.dp))
                .background(c.sheetBackgroundOpaque)
                .padding(22.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                AfieldText("生成分享链接", font = AfieldFonts.headline, color = c.label)
                AfieldText(
                    "链接仅控制何时失效，有效期内可多次接受；成员加入后不会随链接过期而自动失效。",
                    font = AfieldFonts.footnote,
                    color = c.secondaryLabel,
                )
            }

            if (createdShareUrl != null) {
                Column(
                    Modifier
                        .fillMaxWidth()
                        .clip(continuousRect(16.dp))
                        .background(c.green.copy(alpha = 0.10f))
                        .border(1.dp, c.green.copy(alpha = 0.28f), continuousRect(16.dp))
                        .padding(14.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    AfieldText("邀请链接（请仅发给可信任的人）", font = AfieldFonts.caption, weight = 600, color = c.green)
                    AfieldText(createdShareUrl, font = AfieldFonts.caption, color = c.label, mono = true, maxLines = 4)
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Row(
                            Modifier
                                .weight(1f)
                                .height(36.dp)
                                .clip(RoundedCornerShape(50))
                                .background(c.background)
                                .pressable(Press.Dim) { onCopy(createdShareUrl) },
                            horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            AfieldSymbol("Copy", size = 14.dp, tint = c.label)
                            AfieldText("复制链接", font = AfieldFonts.footnote, weight = 600, color = c.label)
                        }
                        Row(
                            Modifier
                                .weight(1f)
                                .height(36.dp)
                                .clip(RoundedCornerShape(50))
                                .background(c.background)
                                .pressable(Press.Dim) { onSystemShare(createdShareUrl) },
                            horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            AfieldSymbol("Share2", size = 14.dp, tint = c.label)
                            AfieldText("分享", font = AfieldFonts.footnote, weight = 600, color = c.label)
                        }
                    }
                }

                AfieldText(
                    "请仅将链接发给可信任的人。随时可在此撤销链接或移除协作者。",
                    font = AfieldFonts.caption,
                    color = c.secondaryLabel,
                )

                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Box(
                        Modifier
                            .fillMaxWidth()
                            .height(44.dp)
                            .clip(RoundedCornerShape(50))
                            .background(c.primaryControlBackground)
                            .pressable(Press.Dim, onClick = onDismiss),
                        contentAlignment = Alignment.Center,
                    ) {
                        AfieldText("完成", font = AfieldFonts.subheadline, weight = 600, color = c.primaryControlForeground)
                    }
                    Box(
                        Modifier
                            .fillMaxWidth()
                            .height(44.dp)
                            .clip(RoundedCornerShape(50))
                            .background(c.groupedFill)
                            .pressable(Press.Dim, onClick = onCreateAnother),
                        contentAlignment = Alignment.Center,
                    ) {
                        AfieldText("再生成一个", font = AfieldFonts.subheadline, weight = 500, color = c.label)
                    }
                }
            } else {
                Column(
                    Modifier
                        .fillMaxWidth()
                        .clip(continuousRect(16.dp))
                        .background(c.sheetCard)
                        .padding(14.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    AfieldText("链接有效期", font = AfieldFonts.caption, weight = 500, color = c.secondaryLabel)
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        listOf(1 to "1 小时", 24 to "24 小时", 168 to "7 天", 720 to "30 天").forEach { (hrs, label) ->
                            OptionChipPill(
                                label = label,
                                selected = expiryHours == hrs,
                                modifier = Modifier.weight(1f),
                                onClick = { if (!creating) onExpiryChange(hrs) },
                            )
                        }
                    }
                }

                AfieldText(
                    "请仅将链接发给可信任的人。随时可在此撤销链接或移除协作者。",
                    font = AfieldFonts.caption,
                    color = c.secondaryLabel,
                )

                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Row(
                        Modifier
                            .fillMaxWidth()
                            .height(44.dp)
                            .clip(RoundedCornerShape(50))
                            .background(c.primaryControlBackground)
                            .pressable(Press.Dim, enabled = !creating, onClick = onCreate),
                        horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        if (creating) {
                            AfieldSpinner(15.dp, color = c.primaryControlForeground)
                            AfieldText("正在生成…", font = AfieldFonts.subheadline, weight = 600, color = c.primaryControlForeground)
                        } else {
                            AfieldSymbol("Link", size = 15.dp, tint = c.primaryControlForeground)
                            AfieldText("生成链接", font = AfieldFonts.subheadline, weight = 600, color = c.primaryControlForeground)
                        }
                    }
                    Box(
                        Modifier
                            .fillMaxWidth()
                            .height(44.dp)
                            .clip(RoundedCornerShape(50))
                            .background(c.groupedFill)
                            .pressable(Press.Dim, enabled = !creating, onClick = onDismiss),
                        contentAlignment = Alignment.Center,
                    ) {
                        AfieldText("取消", font = AfieldFonts.subheadline, weight = 500, color = c.label)
                    }
                }
            }
        }
    }
}

@Composable
private fun HiddenDeviceItemsSection(
    state: AppState,
    deviceId: String,
    deviceOnline: Boolean,
    deviceAccessible: Boolean,
    hiddenItems: dev.afield.v3.core.merge.HiddenDeviceItems,
) {
    val c = Afield.colors
    Column(
        Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 20.dp, vertical = 10.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        AfieldText(
            "隐藏的项目和对话不会删除本地记录，可随时在这里恢复显示。隐藏项目时，已置顶的对话仍会保留显示。",
            font = AfieldFonts.footnote,
            color = c.secondaryLabel,
            modifier = Modifier.padding(horizontal = 4.dp),
        )

        if (!deviceOnline) {
            HiddenNoticeCard("WifiOff", "设备当前离线，上线后即可恢复隐藏的项目或对话。")
        } else if (!deviceAccessible) {
            HiddenNoticeCard("Lock", "设备尚未完成配对，配对后即可恢复隐藏的项目或对话。")
        }

        if (hiddenItems.hiddenProjects.isEmpty() && hiddenItems.hiddenSessions.isEmpty()) {
            Column(
                Modifier
                    .fillMaxWidth()
                    .clip(continuousRect(AfieldMetrics.sheetCardCornerRadius))
                    .background(c.sheetCard)
                    .padding(vertical = 32.dp, horizontal = 20.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                AfieldSymbol("EyeOff", size = 24.dp, tint = c.tertiaryLabel)
                AfieldText("还没有隐藏的项目或对话。", font = AfieldFonts.subheadline, color = c.secondaryLabel, align = TextAlign.Center)
            }
        } else {
            if (hiddenItems.hiddenProjects.isNotEmpty()) {
                AfieldText("已隐藏的项目 (${hiddenItems.hiddenProjects.size})", font = AfieldFonts.footnote, color = c.secondaryLabel, modifier = Modifier.padding(horizontal = 4.dp))
                Column(
                    Modifier
                        .fillMaxWidth()
                        .clip(continuousRect(AfieldMetrics.sheetCardCornerRadius))
                        .background(c.sheetCard),
                ) {
                    hiddenItems.hiddenProjects.forEachIndexed { idx, entry ->
                        if (idx > 0) {
                            AfieldHairline(indent = 52.dp)
                        }
                        Row(
                            Modifier
                                .fillMaxWidth()
                                .padding(horizontal = 16.dp, vertical = 12.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            AfieldSymbol("Folder", size = 18.dp, tint = c.secondaryLabel)
                            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                AfieldText(
                                    SidebarTree.formatProjectDisplayName(entry.canonicalCwd, entry.record.name),
                                    font = AfieldFonts.subheadline,
                                    weight = 500,
                                    color = c.label,
                                    maxLines = 1,
                                )
                                val sub = buildString {
                                    append(SidebarTree.tildePath(entry.canonicalCwd))
                                    if (entry.hiddenSessionCount > 0) {
                                        append(" · 含 ${entry.hiddenSessionCount} 条对话")
                                    }
                                }
                                AfieldText(sub, font = AfieldFonts.caption, color = c.secondaryLabel, maxLines = 1)
                            }
                            RestorePillButton(enabled = deviceAccessible || state.debugDemoActive) {
                                state.restoreProject(deviceId, entry.record.id)
                            }
                        }
                    }
                }
            }

            if (hiddenItems.hiddenSessions.isNotEmpty()) {
                AfieldText("已隐藏的对话 (${hiddenItems.hiddenSessions.size})", font = AfieldFonts.footnote, color = c.secondaryLabel, modifier = Modifier.padding(horizontal = 4.dp))
                Column(
                    Modifier
                        .fillMaxWidth()
                        .clip(continuousRect(AfieldMetrics.sheetCardCornerRadius))
                        .background(c.sheetCard),
                ) {
                    hiddenItems.hiddenSessions.forEachIndexed { idx, entry ->
                        if (idx > 0) {
                            AfieldHairline(indent = 52.dp)
                        }
                        Row(
                            Modifier
                                .fillMaxWidth()
                                .padding(horizontal = 16.dp, vertical = 12.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            AgentIcon(entry.session.agent, size = 18.dp, tint = c.secondaryLabel)
                            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                AfieldText(
                                    entry.session.title.ifBlank { "未命名对话" },
                                    font = AfieldFonts.subheadline,
                                    weight = 500,
                                    color = c.label,
                                    maxLines = 1,
                                )
                                val parentNote = entry.parentProjectName?.let { "所属项目「$it」已隐藏 · 恢复时一并显示" }
                                    ?: entry.projectCwd?.let { SidebarTree.tildePath(it) }
                                if (!parentNote.isNullOrBlank()) {
                                    AfieldText(parentNote, font = AfieldFonts.caption, color = c.secondaryLabel, maxLines = 1)
                                }
                            }
                            RestorePillButton(enabled = deviceAccessible || state.debugDemoActive) {
                                state.restoreSession(deviceId, entry.session.id)
                            }
                        }
                    }
                }
            }
        }
        Spacer(Modifier.height(16.dp))
    }
}

@Composable
private fun DeviceInfoKeyValueRow(label: String, value: String) {
    val c = Afield.colors
    Row(
        Modifier
            .fillMaxWidth()
            .padding(horizontal = 18.dp, vertical = 14.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        AfieldText(label, font = AfieldFonts.body, color = c.label)
        Spacer(Modifier.weight(1f))
        AfieldText(value, font = AfieldFonts.subheadline, color = c.secondaryLabel, maxLines = 1)
    }
}

@Composable
private fun OptionChipPill(
    label: String,
    selected: Boolean,
    modifier: Modifier = Modifier,
    onClick: () -> Unit,
) {
    val c = Afield.colors
    Box(
        modifier
            .height(34.dp)
            .clip(RoundedCornerShape(50))
            .background(if (selected) c.primaryControlBackground else c.background)
            .border(1.dp, if (selected) Color.Transparent else c.separator, RoundedCornerShape(50))
            .pressable(Press.Dim, onClick = onClick),
        contentAlignment = Alignment.Center,
    ) {
        AfieldText(
            label,
            font = AfieldFonts.caption,
            weight = if (selected) 600 else 400,
            color = if (selected) c.primaryControlForeground else c.label,
            maxLines = 1,
        )
    }
}

@Composable
private fun NativeConfirmDialog(
    title: String,
    message: String,
    confirmLabel: String,
    cancelLabel: String,
    destructive: Boolean,
    busy: Boolean,
    onDismiss: () -> Unit,
    onConfirm: () -> Unit,
) {
    val c = Afield.colors
    androidx.compose.ui.window.Dialog(onDismissRequest = onDismiss) {
        Column(
            Modifier
                .fillMaxWidth()
                .clip(continuousRect(24.dp))
                .background(c.sheetBackgroundOpaque)
                .padding(22.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            AfieldText(title, font = AfieldFonts.headline, color = c.label)
            AfieldText(message, font = AfieldFonts.subheadline, color = c.secondaryLabel)
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Row(
                    Modifier
                        .fillMaxWidth()
                        .height(44.dp)
                        .clip(RoundedCornerShape(50))
                        .background(if (destructive) c.red else c.primaryControlBackground)
                        .pressable(Press.Dim, enabled = !busy, onClick = onConfirm),
                    horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    if (busy) AfieldSpinner(15.dp, color = Color.White)
                    AfieldText(
                        confirmLabel,
                        font = AfieldFonts.subheadline,
                        weight = 600,
                        color = if (destructive) Color.White else c.primaryControlForeground,
                    )
                }
                Box(
                    Modifier
                        .fillMaxWidth()
                        .height(44.dp)
                        .clip(RoundedCornerShape(50))
                        .background(c.groupedFill)
                        .pressable(Press.Dim, enabled = !busy, onClick = onDismiss),
                    contentAlignment = Alignment.Center,
                ) {
                    AfieldText(cancelLabel, font = AfieldFonts.subheadline, weight = 500, color = c.label)
                }
            }
        }
    }
}

@Composable
private fun HiddenNoticeCard(symbol: String, text: String) {
    val c = Afield.colors
    Row(
        Modifier
            .fillMaxWidth()
            .clip(continuousRect(16.dp))
            .background(c.sheetCard)
            .padding(horizontal = 14.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        AfieldSymbol(symbol, size = 15.dp, tint = c.secondaryLabel)
        AfieldText(text, font = AfieldFonts.footnote, color = c.secondaryLabel, modifier = Modifier.weight(1f))
    }
}

@Composable
private fun RestorePillButton(enabled: Boolean, onClick: () -> Unit) {
    val c = Afield.colors
    Box(
        Modifier
            .clip(RoundedCornerShape(50))
            .background(c.groupedFill)
            .pressable(Press.Dim, enabled = enabled, onClick = onClick)
            .padding(horizontal = 12.dp, vertical = 6.dp),
    ) {
        AfieldText(
            "恢复显示",
            font = AfieldFonts.footnote,
            weight = 500,
            color = if (enabled) c.label else c.tertiaryLabel,
        )
    }
}

private fun formatDevicePlatform(raw: String): String = when (raw.lowercase()) {
    "macos", "darwin" -> "macOS"
    "windows", "win32" -> "Windows"
    "linux" -> "Linux"
    else -> raw
}

private fun formatShortDate(iso: String): String? = runCatching {
    Instant.parse(iso).atZone(ZoneId.systemDefault())
        .format(DateTimeFormatter.ofPattern("yyyy/MM/dd", Locale.getDefault()))
}.getOrNull()

private fun formatShortDateTime(iso: String): String? = runCatching {
    Instant.parse(iso).atZone(ZoneId.systemDefault())
        .format(DateTimeFormatter.ofPattern("MM/dd HH:mm", Locale.getDefault()))
}.getOrNull()
