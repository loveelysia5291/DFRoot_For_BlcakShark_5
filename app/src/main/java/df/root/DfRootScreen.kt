package df.root

import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupProperties
import kotlinx.coroutines.launch
import top.yukonga.miuix.kmp.basic.BasicComponent
import top.yukonga.miuix.kmp.basic.Button
import top.yukonga.miuix.kmp.basic.ButtonDefaults
import top.yukonga.miuix.kmp.basic.Card
import top.yukonga.miuix.kmp.basic.Icon
import top.yukonga.miuix.kmp.basic.LinearProgressIndicator
import top.yukonga.miuix.kmp.basic.NavigationBar
import top.yukonga.miuix.kmp.basic.NavigationBarItem
import top.yukonga.miuix.kmp.basic.ProgressIndicatorDefaults
import top.yukonga.miuix.kmp.basic.Scaffold
import top.yukonga.miuix.kmp.basic.SmallTopAppBar
import top.yukonga.miuix.kmp.basic.Text
import top.yukonga.miuix.kmp.basic.TextButton
import top.yukonga.miuix.kmp.overlay.OverlayDialog
import top.yukonga.miuix.kmp.theme.MiuixTheme
import top.yukonga.miuix.kmp.theme.darkColorScheme
import top.yukonga.miuix.kmp.theme.lightColorScheme
import kotlin.math.roundToInt

@Immutable
data class SuManagerItem(
    val packageName: String,
    val label: String,
)

@Immutable
data class OffsetVariantSpec(
    val id: String,
    val romVersion: String,
    val kernel: String,
)

@Immutable
data class OffsetModelSpec(
    val model: String,
    val label: String,
    val variants: List<OffsetVariantSpec>,
)

object OffsetCatalog {
    // 4.19 自訂機型名單（依使用者提供）：
    // 1. PAR-H0 | PTRT2206200OS00MP1 | 4.19.113-perf-g957c7e270183
    // 2. PRS-A0 | PROS2210210CN00AS1 | 4.19.113-perf-g1ed58dd8e3ec
    // 3. PAR-A0 | PTRT2210251CN00MP7 | 4.19.113-perf-g35d66f37c1f3 (最新)
    // 4. PAR-A0 | PTRT2210251CN00MP7 | 4.19.113-perf-gfd92aff73417
    val models: List<OffsetModelSpec> = listOf(
        OffsetModelSpec(
            model = "PAR-H0",
            label = "黑5 國際版",
            variants = listOf(
                OffsetVariantSpec(
                    id = "PTRT2206200OS00MP1@4.19.113-perf-g957c7e270183",
                    romVersion = "PTRT2206200OS00MP1",
                    kernel = "4.19.113-perf-g957c7e270183",
                ),
            ),
        ),
        OffsetModelSpec(
            model = "PRS-A0",
            label = "黑4 陸版",
            variants = listOf(
                OffsetVariantSpec(
                    id = "PROS2210210CN00AS1@4.19.113-perf-g1ed58dd8e3ec",
                    romVersion = "PROS2210210CN00AS1",
                    kernel = "4.19.113-perf-g1ed58dd8e3ec",
                ),
            ),
        ),
        OffsetModelSpec(
            model = "PAR-A0",
            label = "黑5 陸版",
            variants = listOf(
                OffsetVariantSpec(
                    id = "PTRT2210251CN00MP7@4.19.113-perf-g35d66f37c1f3",
                    romVersion = "PTRT2210251CN00MP7",
                    kernel = "4.19.113-perf-g35d66f37c1f3",
                ),
                OffsetVariantSpec(
                    id = "PTRT2210251CN00MP7@4.19.113-perf-gfd92aff73417",
                    romVersion = "PTRT2210251CN00MP7",
                    kernel = "4.19.113-perf-gfd92aff73417",
                ),
            ),
        ),
    )

    fun variantsFor(model: String): List<OffsetVariantSpec> =
        models.firstOrNull { it.model == model }?.variants ?: emptyList()

    fun variantIdsFor(model: String): List<String> =
        variantsFor(model).map { it.id }

    fun findVariant(model: String, id: String): OffsetVariantSpec? =
        variantsFor(model).firstOrNull { it.id == id }

    fun latestVersionFor(model: String): String =
        variantsFor(model).firstOrNull()?.id ?: ExploitRunner.DEFAULT_OFFSET_VERSION

    fun labelFor(model: String): String =
        models.firstOrNull { it.model == model }?.label ?: model

    fun kernelSummaryFor(model: String): String =
        variantsFor(model).joinToString(" / ") { it.kernel.substringAfter("perf-", it.kernel) }
}

/** Everything the Compose tree renders; owned by [MainActivity]. */
@Immutable
data class DfRootUiState(
    val status: String = "",
    val progress: Float = 0f,
    val running: Boolean = false,
    val rooted: Boolean = false,
    val hooked: Boolean = false,
    val managerAvailable: Boolean = false,
    val selectedSuManager: String? = null,
    val suManagerList: List<SuManagerItem> = emptyList(),
    /** ExploitRunner.MGR_* status for the pinned official manager build. */
    val managerStatus: Int = ExploitRunner.MGR_OK,
    /** Human-readable actual manager version, shown when mismatched. */
    val managerVersion: String = "",
    val output: String = "",
    val testOffsetEnabled: Boolean = false,
    val selectedOffsetModel: String = ExploitRunner.DEFAULT_OFFSET_MODEL,
    val selectedOffsetVersion: String = ExploitRunner.DEFAULT_OFFSET_VERSION,
    val deviceSupported: Boolean = true,
)

@Composable
fun DfRootApp(
    state: DfRootUiState,
    onLaunchRoot: () -> Unit,
    onOpenManager: () -> Unit,
    onSelectSuManager: (String) -> Unit,
    onToggleTestOffset: (Boolean) -> Unit,
    onSelectOffsetModel: (String) -> Unit,
    onSelectOffsetVersion: (String) -> Unit,
    onClearLog: () -> Unit,
) {
    val dark = isSystemInDarkTheme()
    val content: @Composable () -> Unit = {
        DfRootContent(
            state = state,
            onLaunchRoot = onLaunchRoot,
            onOpenManager = onOpenManager,
            onSelectSuManager = onSelectSuManager,
            onToggleTestOffset = onToggleTestOffset,
            onSelectOffsetModel = onSelectOffsetModel,
            onSelectOffsetVersion = onSelectOffsetVersion,
            onClearLog = onClearLog,
        )
    }
    MiuixTheme(colors = if (dark) darkColorScheme() else lightColorScheme(), content = content)
}

@Composable
private fun DfRootContent(
    state: DfRootUiState,
    onLaunchRoot: () -> Unit,
    onOpenManager: () -> Unit,
    onSelectSuManager: (String) -> Unit,
    onToggleTestOffset: (Boolean) -> Unit,
    onSelectOffsetModel: (String) -> Unit,
    onSelectOffsetVersion: (String) -> Unit,
    onClearLog: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    val pager = rememberPagerState(pageCount = { 2 })
    val tab = pager.currentPage
    val isBetaBuild = BuildConfig.VERSION_NAME.contains("beta", ignoreCase = true)

    fun go(page: Int) = scope.launch { pager.animateScrollToPage(page) }

    // Back from 設定 returns to 首頁 instead of leaving the app.
    BackHandler(enabled = pager.currentPage != 0) {
        scope.launch { pager.animateScrollToPage(0) }
    }

    Scaffold(
        topBar = {
            SmallTopAppBar(
                title = when (tab) {
                    0 -> "DFRoot"
                    else -> "設定"
                },
                subtitle = if (tab == 0) "@diabl0w github/xda" else "",
                actions = {
                    if (isBetaBuild) {
                        Box(
                            modifier = Modifier
                                .padding(end = 14.dp)
                                .background(
                                    color = Color(0x22FF9800),
                                    shape = RoundedCornerShape(8.dp),
                                )
                                .border(
                                    width = 1.dp,
                                    color = Color(0x66FF9800),
                                    shape = RoundedCornerShape(8.dp),
                                )
                                .padding(horizontal = 8.dp, vertical = 3.dp),
                        ) {
                            Text(
                                text = "測試版",
                                style = MiuixTheme.textStyles.footnote2.copy(fontWeight = FontWeight.SemiBold),
                                color = Color(0xFFFF9800),
                            )
                        }
                    }
                },
            )
        },
        bottomBar = {
            NavigationBar {
                NavigationBarItem(
                    selected = tab == 0,
                    onClick = { go(0) },
                    icon = DfIcons.Home,
                    label = "首頁",
                )
                NavigationBarItem(
                    selected = tab == 1,
                    onClick = { go(1) },
                    icon = DfIcons.Settings,
                    label = "設定",
                )
            }
        },
    ) { innerPadding ->
        HorizontalPager(
            state = pager,
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding),
        ) { page ->
            when (page) {
                0 -> HomeScreen(
                    state = state,
                    onLaunchRoot = onLaunchRoot,
                    onOpenManager = onOpenManager,
                    onSelectSuManager = onSelectSuManager,
                    onSelectOffsetModel = onSelectOffsetModel,
                    onSelectOffsetVersion = onSelectOffsetVersion,
                    onClearLog = onClearLog,
                )

                else -> SettingsScreen(
                    testOffsetEnabled = state.testOffsetEnabled,
                    onToggleTestOffset = onToggleTestOffset,
                )
            }
        }
    }
}

/* ------------------------------------------------------------------ home -- */

@Composable
private fun HomeScreen(
    state: DfRootUiState,
    onLaunchRoot: () -> Unit,
    onOpenManager: () -> Unit,
    onSelectSuManager: (String) -> Unit,
    onSelectOffsetModel: (String) -> Unit,
    onSelectOffsetVersion: (String) -> Unit,
    onClearLog: () -> Unit,
) {
    val colors = MiuixTheme.colorScheme

    val k419 = ExploitRunner.isKernel419()
    val unsupported419 = k419 && !state.deviceSupported && !state.testOffsetEnabled

    val isSuccess = state.rooted
    val isFailed = !state.running && !state.hooked && !state.rooted &&
            (state.status.contains("失敗") || state.status.contains("failed") || state.status.contains("錯誤"))

    val targetProgress = when {
        isSuccess -> 1f
        isFailed -> state.progress.coerceAtLeast(0.05f)
        else -> state.progress
    }

    val progress by animateFloatAsState(
        targetValue = targetProgress,
        animationSpec = tween(durationMillis = 280),
        label = "deploy-progress",
    )

    val headlineText = when {
        isSuccess -> "注入成功"
        isFailed -> "注入失敗"
        state.hooked -> "部署進行中"
        state.running -> "部署中"
        unsupported419 -> "暫不支持此設備"
        else -> "尚未部署"
    }

    val statusColor = when {
        isSuccess -> Color(0xFF4CAF50)
        isFailed || unsupported419 -> Color(0xFFE53935)
        state.running || state.hooked -> colors.primary
        else -> colors.onSurface
    }

    val progressColors = when {
        isSuccess -> ProgressIndicatorDefaults.progressIndicatorColors(
            foregroundColor = Color(0xFF4CAF50),
        )
        isFailed -> ProgressIndicatorDefaults.progressIndicatorColors(
            foregroundColor = Color(0xFFE53935),
        )
        else -> ProgressIndicatorDefaults.progressIndicatorColors(
            foregroundColor = colors.primary,
        )
    }

    val managerOk = !k419 || state.managerStatus == ExploitRunner.MGR_OK
    val managerBlockedReason = when {
        unsupported419 -> "暫不支持此設備"
        !k419 -> null
        state.managerStatus == ExploitRunner.MGR_MISSING -> "未安裝官方管理器"
        else -> null
    }
    val rootButtonEnabled = !state.running && !state.hooked && !state.rooted &&
            !unsupported419 && state.selectedSuManager != null && managerOk

    BoxWithConstraints(
        modifier = Modifier.fillMaxSize(),
    ) {
        val availableHeight = maxHeight

        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(horizontal = 14.dp, vertical = 6.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            // Status row & percentage
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                modifier = Modifier.fillMaxWidth(),
            ) {
                if (isSuccess) {
                    Icon(
                        imageVector = DfIcons.Check,
                        contentDescription = "成功",
                        modifier = Modifier.size(24.dp),
                        tint = Color(0xFF4CAF50),
                    )
                } else if (isFailed) {
                    Icon(
                        imageVector = DfIcons.Close,
                        contentDescription = "失敗",
                        modifier = Modifier.size(24.dp),
                        tint = Color(0xFFE53935),
                    )
                }
                AnimatedContent(
                    targetState = headlineText,
                    transitionSpec = { fadeIn(tween(200)) togetherWith fadeOut(tween(150)) },
                    label = "headline",
                ) { text ->
                    Text(
                        text = text,
                        style = MiuixTheme.textStyles.title3,
                        color = statusColor,
                    )
                }
                Spacer(Modifier.weight(1f))
                Text(
                    text = "${(progress * 100f).roundToInt()}%",
                    style = MiuixTheme.textStyles.body2,
                    color = statusColor,
                )
            }

            // Progress bar
            LinearProgressIndicator(
                progress = progress,
                colors = progressColors,
                modifier = Modifier
                    .fillMaxWidth()
                    .height(6.dp),
            )

            // Status text
            Text(
                text = state.status,
                style = MiuixTheme.textStyles.footnote1,
                color = colors.onSurfaceVariantSummary,
                maxLines = 1,
            )

            // KernelSU Manager Selection (all kernels)
            run {
                var showManagerDialog by remember { mutableStateOf(false) }
                val selectedItem = state.suManagerList.find { it.packageName == state.selectedSuManager }
                val displayName = selectedItem?.label ?: state.selectedSuManager ?: "未選擇管理器"
                val displaySummary = when {
                    k419 && state.managerStatus == ExploitRunner.MGR_MISSING ->
                        "未安裝官方 KernelSU 管理器，請先安裝官方客戶端"
                    state.selectedSuManager != null -> state.selectedSuManager
                    else -> "請點擊選擇支援 KernelSU 的管理器 (libksud.so)"
                }

                Card(
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    BasicComponent(
                        title = "SU 管理器：$displayName",
                        summary = displaySummary,
                        modifier = Modifier.clickable(enabled = !state.running) {
                            showManagerDialog = true
                        },
                    )
                }

                if (showManagerDialog) {
                    OverlayDialog(
                        show = true,
                        title = "選擇 SU 管理器",
                        summary = if (state.suManagerList.isEmpty()) "未偵測到已安裝且支援 KernelSU 的管理器（需包含 libksud.so）。" else "",
                        onDismissRequest = { showManagerDialog = false },
                    ) {
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(vertical = 4.dp),
                        ) {
                            state.suManagerList.forEach { item ->
                                val isSelected = item.packageName == state.selectedSuManager
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clickable {
                                            onSelectSuManager(item.packageName)
                                            showManagerDialog = false
                                        }
                                        .padding(horizontal = 8.dp, vertical = 10.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text(
                                            text = item.label,
                                            style = MiuixTheme.textStyles.title4,
                                            color = if (isSelected) colors.primary else colors.onSurface,
                                        )
                                        Text(
                                            text = item.packageName,
                                            style = MiuixTheme.textStyles.footnote1,
                                            color = colors.onSurfaceVariantSummary,
                                        )
                                    }
                                    if (isSelected) {
                                        Icon(
                                            imageVector = DfIcons.Check,
                                            contentDescription = "已選擇",
                                            tint = colors.primary,
                                            modifier = Modifier.size(20.dp),
                                        )
                                    }
                                }
                            }
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(top = 8.dp),
                                horizontalArrangement = Arrangement.End,
                            ) {
                                TextButton(
                                    text = "取消",
                                    onClick = { showManagerDialog = false },
                                )
                            }
                        }
                    }
                }
            }

            // Offset selection (when test offset toggle is enabled in Settings)
            if (state.testOffsetEnabled) {
                Card(
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 12.dp, vertical = 10.dp),
                        verticalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Text(
                            text = "選擇偏移（測試）",
                            style = MiuixTheme.textStyles.footnote1,
                            color = colors.onSurfaceVariantSummary,
                        )
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            OffsetDropdown(
                                label = "型號",
                                selected = state.selectedOffsetModel,
                                options = OffsetCatalog.models.map { it.model },
                                enabled = !state.running,
                                onSelect = onSelectOffsetModel,
                                modifier = Modifier.weight(1f),
                                display = { m -> "${OffsetCatalog.labelFor(m)} ($m)" },
                                subDisplay = { m -> "核心：${OffsetCatalog.kernelSummaryFor(m)}" },
                            )
                            OffsetDropdown(
                                label = "版本",
                                selected = state.selectedOffsetVersion,
                                options = OffsetCatalog.variantIdsFor(state.selectedOffsetModel),
                                enabled = !state.running,
                                onSelect = onSelectOffsetVersion,
                                modifier = Modifier.weight(1f),
                                display = { id ->
                                    val v = OffsetCatalog.findVariant(state.selectedOffsetModel, id)
                                    if (v != null) {
                                        val tag = v.kernel.substringAfter("perf-", v.kernel)
                                        "${v.romVersion} · ${tag.take(6)}"
                                    } else id
                                },
                                subDisplay = { id ->
                                    OffsetCatalog.findVariant(state.selectedOffsetModel, id)?.kernel ?: ""
                                },
                            )
                        }
                    }
                }
            }

            // Primary action buttons: 啟動 Root & 開啟管理器
            if (state.managerAvailable) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Button(
                        onClick = onLaunchRoot,
                        enabled = rootButtonEnabled,
                        modifier = Modifier
                            .weight(1f)
                            .height(46.dp),
                        insideMargin = PaddingValues(horizontal = 10.dp, vertical = 6.dp),
                        colors = ButtonDefaults.buttonColorsPrimary(),
                    ) {
                        Text(
                            text = when {
                                state.running -> "部署中…"
                                state.rooted -> "已 Root"
                                managerBlockedReason != null -> managerBlockedReason
                                else -> "啟動 Root"
                            },
                            style = MiuixTheme.textStyles.button,
                            maxLines = 1,
                        )
                    }
                    Button(
                        onClick = onOpenManager,
                        modifier = Modifier
                            .weight(1f)
                            .height(46.dp),
                        insideMargin = PaddingValues(horizontal = 10.dp, vertical = 6.dp),
                    ) {
                        Text("開啟管理器", style = MiuixTheme.textStyles.button, maxLines = 1)
                    }
                }
            } else {
                Button(
                    onClick = onLaunchRoot,
                    enabled = rootButtonEnabled,
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(46.dp),
                    insideMargin = PaddingValues(horizontal = 10.dp, vertical = 6.dp),
                    colors = ButtonDefaults.buttonColorsPrimary(),
                ) {
                    Text(
                        text = when {
                            state.running -> "部署中…"
                            state.rooted -> "已於本次開機 Root"
                            state.selectedSuManager == null -> "請先選擇 SU 管理器"
                            managerBlockedReason != null -> managerBlockedReason
                            else -> "啟動 Root"
                        },
                        style = MiuixTheme.textStyles.button,
                        maxLines = 1,
                    )
                }
            }

            // Realtime log Card - 約佔畫面的一半 (~48%，開啟測試偏移時略縮減以保留空間)
            Card(
                modifier = Modifier
                    .fillMaxWidth()
                    .height((availableHeight * if (state.testOffsetEnabled) 0.38f else 0.48f).coerceAtLeast(160.dp)),
            ) {
                Column(
                    modifier = Modifier
                        .fillMaxSize()
                        .padding(horizontal = 12.dp, vertical = 8.dp),
                ) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Text(
                            text = "即時執行日誌",
                            style = MiuixTheme.textStyles.title4,
                        )
                        Row(
                            horizontalArrangement = Arrangement.spacedBy(2.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            TextButton(
                                text = "清空",
                                onClick = onClearLog,
                                enabled = state.output.isNotEmpty(),
                            )
                        }
                    }
                    Spacer(Modifier.height(4.dp))
                    val logScroll = rememberScrollState()
                    LaunchedEffect(state.output.length) {
                        if (state.output.isNotEmpty()) {
                            withFrameNanos { }
                            logScroll.scrollTo(logScroll.maxValue)
                        }
                    }
                    Box(
                        modifier = Modifier
                            .fillMaxSize()
                            .background(
                                color = if (isSystemInDarkTheme()) Color(0xFF1E1E1E) else Color(0xFFF5F5F5),
                                shape = RoundedCornerShape(8.dp),
                            )
                            .padding(8.dp)
                            .verticalScroll(logScroll),
                    ) {
                        SelectionContainer {
                            Text(
                                text = state.output.ifBlank { "尚未有執行日誌…" },
                                style = MiuixTheme.textStyles.body2.copy(
                                    fontFamily = FontFamily.Monospace,
                                    fontSize = 11.sp,
                                    lineHeight = 16.sp,
                                ),
                                color = if (state.output.isBlank()) colors.onSurfaceVariantSummary else colors.onSurface,
                            )
                        }
                    }
                }
            }

            Spacer(Modifier.weight(1f))

            val isBetaBuild = BuildConfig.VERSION_NAME.contains("beta", ignoreCase = true)
            Text(
                text = "DFRoot ${BuildConfig.VERSION_NAME}" +
                    (if (isBetaBuild) "（測試版）" else "") +
                    " · 核心 " + System.getProperty("os.version", "?"),
                style = MiuixTheme.textStyles.footnote2,
                color = colors.onSurfaceVariantSummary,
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(top = 2.dp, bottom = 4.dp),
                textAlign = TextAlign.Center,
            )
        }
    }
}

@Composable
private fun OffsetDropdown(
    label: String,
    selected: String,
    options: List<String>,
    enabled: Boolean,
    onSelect: (String) -> Unit,
    modifier: Modifier = Modifier,
    display: (String) -> String = { it },
    subDisplay: (String) -> String = { "" },
) {
    val colors = MiuixTheme.colorScheme
    val density = LocalDensity.current
    var expanded by remember { mutableStateOf(false) }
    val popupOffsetY = remember(density) { with(density) { 4.dp.roundToPx() } }

    Box(modifier = modifier) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(
                    color = colors.surfaceVariant.copy(alpha = 0.45f),
                    shape = RoundedCornerShape(10.dp),
                )
                .border(
                    width = 1.dp,
                    color = colors.outline.copy(alpha = 0.25f),
                    shape = RoundedCornerShape(10.dp),
                )
                .clickable(enabled = enabled && options.isNotEmpty()) {
                    expanded = true
                }
                .padding(horizontal = 10.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = label,
                    style = MiuixTheme.textStyles.footnote2,
                    color = colors.onSurfaceVariantSummary,
                    maxLines = 1,
                )
                Text(
                    text = display(selected).ifEmpty { "無" },
                    style = MiuixTheme.textStyles.body2,
                    color = colors.onSurface,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            Icon(
                imageVector = DfIcons.ArrowDown,
                contentDescription = null,
                modifier = Modifier.size(16.dp),
                tint = colors.onSurfaceVariantSummary,
            )
        }

        if (expanded) {
            Popup(
                alignment = Alignment.BottomStart,
                offset = IntOffset(0, popupOffsetY),
                onDismissRequest = { expanded = false },
                properties = PopupProperties(focusable = true),
            ) {
                Card(
                    modifier = Modifier
                        .widthIn(min = 180.dp, max = 320.dp)
                        .border(
                            width = 1.dp,
                            color = colors.outline.copy(alpha = 0.2f),
                            shape = RoundedCornerShape(12.dp),
                        ),
                ) {
                    Column(
                        modifier = Modifier.padding(vertical = 4.dp),
                    ) {
                        options.forEach { option ->
                            val isSelected = option == selected
                            val sub = subDisplay(option)
                            Row(
                                modifier = Modifier
                                    .clickable {
                                        onSelect(option)
                                        expanded = false
                                    }
                                    .padding(horizontal = 14.dp, vertical = 10.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                Column(modifier = Modifier.weight(1f, fill = false)) {
                                    Text(
                                        text = display(option),
                                        style = MiuixTheme.textStyles.body2,
                                        color = if (isSelected) colors.primary else colors.onSurface,
                                        maxLines = 1,
                                    )
                                    if (sub.isNotEmpty()) {
                                        Text(
                                            text = sub,
                                            style = MiuixTheme.textStyles.footnote2,
                                            color = colors.onSurfaceVariantSummary,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                }
                                if (isSelected) {
                                    Icon(
                                        imageVector = DfIcons.Check,
                                        contentDescription = "已選擇",
                                        tint = colors.primary,
                                        modifier = Modifier.size(16.dp),
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
