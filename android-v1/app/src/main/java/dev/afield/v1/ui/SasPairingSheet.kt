package dev.afield.v1.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import dev.afield.v1.AppState
import dev.afield.v1.SasPairingUiState
import dev.afield.v1.design.Afield
import dev.afield.v1.design.AfieldFont
import dev.afield.v1.design.AfieldFonts
import dev.afield.v1.design.AfieldMetrics
import dev.afield.v1.design.AfieldSheet
import dev.afield.v1.design.AfieldSpinner
import dev.afield.v1.design.AfieldSymbol
import dev.afield.v1.design.AfieldText
import dev.afield.v1.design.GlassButton
import dev.afield.v1.design.SheetHeader
import dev.afield.v1.design.continuousRect

/**
 * 1:1 Android counterpart to iOS `SASPairingView.swift`:
 * Commit-Reveal 8-character Crockford Base32 SAS pairing (`XXXX-XXXX`) with 44dp green ShieldCheck
 * hero, Liquid Glass 36sp monospace code container, public-key fingerprint, handshake verification,
 * and `Paired` completion state with direct `进入设备` CTA.
 */
@Composable
fun SasPairingSheet(state: AppState, pairing: SasPairingUiState?) {
    AfieldSheet(visible = pairing != null, onDismiss = { state.dismissSasPairing() }, allowsLarge = true) {
        val current = pairing ?: return@AfieldSheet
        val c = Afield.colors

        val deviceName = when (current) {
            is SasPairingUiState.Ready -> current.deviceName
            is SasPairingUiState.WaitingAllow -> current.deviceName
            is SasPairingUiState.ConfirmCode -> current.deviceName
            is SasPairingUiState.Paired -> current.deviceName
            is SasPairingUiState.Failed -> current.deviceName
        }

        SheetHeader(title = "端到端加密配对") { state.dismissSasPairing() }

        Column(
            Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 24.dp, vertical = 8.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            // Persistent hero block matching `SASPairingView.swift:141-156`
            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                AfieldSymbol("ShieldCheck", size = 38.dp, tint = c.green)
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    AfieldText(
                        "与「$deviceName」建立端到端加密",
                        font = AfieldFonts.title3,
                        weight = 700,
                        color = c.label,
                        align = TextAlign.Center,
                    )
                    AfieldText(
                        "核对两台屏幕上的 8 位安全校验码，确认一致后再锁定设备公钥。本机私钥始终保存在系统安全硬件中。",
                        font = AfieldFonts.subheadline,
                        color = c.secondaryLabel,
                        align = TextAlign.Center,
                    )
                }
            }

            when (current) {
                is SasPairingUiState.Ready -> {
                    current.notice?.takeIf { it.isNotBlank() }?.let { noticeText ->
                        Row(
                            Modifier
                                .fillMaxWidth()
                                .clip(continuousRect(14.dp))
                                .background(c.orange.copy(alpha = 0.14f))
                                .border(0.75.dp, c.orange.copy(alpha = 0.35f), continuousRect(14.dp))
                                .padding(horizontal = 14.dp, vertical = 10.dp),
                            verticalAlignment = Alignment.Top,
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            AfieldSymbol("ShieldAlert", size = 16.dp, tint = c.orange, modifier = Modifier.padding(top = 2.dp))
                            AfieldText(noticeText, font = AfieldFonts.footnote, color = c.label, modifier = Modifier.weight(1f))
                        }
                    }
                    GlassButton(
                        title = "发起配对请求",
                        symbol = "KeyRound",
                        prominent = true,
                        modifier = Modifier.fillMaxWidth(),
                        onClick = { state.startSasPairing(current.deviceId, current.deviceName) },
                    )
                }

                is SasPairingUiState.WaitingAllow -> {
                    Column(
                        Modifier.padding(vertical = 10.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(14.dp),
                    ) {
                        AfieldSpinner(20.dp)
                        AfieldText(
                            "已向「${current.deviceName}」发起配对请求，请在电脑桌面端或终端确认响应…",
                            font = AfieldFonts.subheadline,
                            color = c.secondaryLabel,
                            align = TextAlign.Center,
                        )
                    }
                }

                is SasPairingUiState.ConfirmCode -> {
                    val formatted = formatSasCode(current.challenge.sasCode)
                    if (current.confirming) {
                        Column(
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(14.dp),
                        ) {
                            AfieldText(
                                formatted,
                                font = AfieldFont(size = 28f, lineHeight = 34f, weight = 600),
                                color = c.secondaryLabel,
                                mono = true,
                            )
                            AfieldSpinner(20.dp)
                            AfieldText(
                                if (current.remoteStatus == "approved") {
                                    "双方已确认，正在验证 Noise_IK 端到端加密握手…"
                                } else {
                                    "你已确认安全码，正在等待「${current.deviceName}」点击确认…"
                                },
                                font = AfieldFonts.subheadline,
                                color = c.secondaryLabel,
                                align = TextAlign.Center,
                            )
                        }
                    } else {
                        Column(
                            Modifier.fillMaxWidth(),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            AfieldText(
                                if (current.remoteStatus == "approved") {
                                    "目标设备已确认，核对一致后点击下方按钮即可完成连接"
                                } else {
                                    "请确认电脑与手机显示的 8 位安全码完全一致"
                                },
                                font = AfieldFonts.subheadline,
                                color = if (current.remoteStatus == "approved") c.green else c.secondaryLabel,
                                align = TextAlign.Center,
                            )
                            Box(
                                Modifier
                                    .fillMaxWidth()
                                    .clip(continuousRect(AfieldMetrics.sheetCardCornerRadius))
                                    .background(c.sheetCard)
                                    .border(0.75.dp, c.separator, continuousRect(AfieldMetrics.sheetCardCornerRadius))
                                    .padding(vertical = 18.dp, horizontal = 16.dp),
                                contentAlignment = Alignment.Center,
                            ) {
                                AfieldText(
                                    formatted,
                                    font = AfieldFont(size = 36f, lineHeight = 42f, weight = 700),
                                    color = c.label,
                                    mono = true,
                                )
                            }
                            AfieldText(
                                "公钥指纹：${current.challenge.fingerprint}",
                                font = AfieldFonts.caption2,
                                color = c.secondaryLabel,
                                mono = true,
                                align = TextAlign.Center,
                            )
                            GlassButton(
                                title = "安全码一致，确认配对",
                                symbol = "ShieldCheck",
                                prominent = true,
                                modifier = Modifier.fillMaxWidth(),
                                onClick = { state.confirmSasCodeMatch() },
                            )
                        }
                    }
                }

                is SasPairingUiState.Paired -> {
                    Column(
                        Modifier.fillMaxWidth(),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(16.dp),
                    ) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            AfieldSymbol("CheckCircle2", size = 20.dp, tint = c.green)
                            AfieldText("端到端加密隧道已验证", font = AfieldFonts.headline, color = c.green)
                        }
                        GlassButton(
                            title = "进入设备",
                            symbol = "ArrowRight",
                            prominent = true,
                            modifier = Modifier.fillMaxWidth(),
                            onClick = {
                                val devId = current.deviceId
                                state.dismissSasPairing()
                                state.openDevice(devId)
                            },
                        )
                    }
                }

                is SasPairingUiState.Failed -> {
                    Column(
                        Modifier.fillMaxWidth(),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(16.dp),
                    ) {
                        AfieldText(
                            current.message,
                            font = AfieldFonts.subheadline,
                            color = c.red,
                            align = TextAlign.Center,
                        )
                        GlassButton(
                            title = "重新发起配对",
                            symbol = "RefreshCw",
                            prominent = true,
                            modifier = Modifier.fillMaxWidth(),
                            onClick = { state.startSasPairing(current.deviceId, current.deviceName) },
                        )
                    }
                }
            }
            Spacer(Modifier.height(10.dp))
        }
    }
}

private fun formatSasCode(raw: String): String {
    val clean = raw.replace("-", "")
    return if (clean.length == 8) "${clean.substring(0, 4)}-${clean.substring(4)}" else raw
}
