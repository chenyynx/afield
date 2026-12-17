# Afield iOS / iPadOS 客户端架构设计方案

> 状态：**设计提案（待评审确认）** · 2026-12-10
> 目标目录：仓库根目录新建独立 `ios-v1/`（与 `connector-v1/`、`server-v1/`、`web-v1/`、`desktop-v1/` 对齐，保留 `ios/` 供 v2 维护）。
> 上游基线：`connector-v1`（AAP v0.1 + 7 业务服务 + SAS）、`server-v1`（Control + Push + Drive + Previews）、`web-v1`、`meshcall-swift` v0.5.1。

---

## 1. 设计目标与核心原则

1. **保留 v2 标志性的原生质感外壳，复杂页面尽量复用 `web-v1` 省事**：
   - **完整保留 v2 / `v1poc` 的标志性体验**：`ShellViewController` 的卡片式左侧滑抽屉（手机端主卡片带圆角与阴影滑开露出后方侧栏，iPad 自动分栏；仅 20pt 左边缘兄弟条响应手势，零触摸冲突）以及系统级 **Liquid Glass 液态玻璃组件**（`AppGlassButton`、悬浮胶囊、顶栏 `setContentScrollView` 玻璃滚动穿透效果）。
   - **所有页面统一使用原生顶部液态玻璃导航栏**：无论是对话页、对话侧栏 Sheet，还是直接用 WebView 承载的**设备页、云盘页、端口预览页**，顶部的菜单钮、返回钮、标题、右上角操作按钮**一律由原生 `UINavigationBar` / Liquid Glass 按钮渲染**，WebView 内容平滑滚过玻璃顶栏下方。
   - **高频交互与简洁/安全页全原生，重内容与长尾功能页复用 WebView**：输入框（Composer）、审批区（Approval Dock）、终端扩展键栏、左侧滑菜单、设置、登录、SAS 配对、新建对话均用原生组件；对话消息流、右侧栏/对话 Sheet、设备页、云盘页直接复用本地打包的 `web-v1` 组件。
2. **与 `web-v1` 视觉与信息架构严格一致**：
   - 原生左侧滑菜单与控件严格映射 `web-v1`（afield-ui）的语义色板、设备色标圆点、绿锁标识、两级圆角、字号层级、`设备 → 项目 (cwd) → 对话` 结构、置顶与 `recent`/`manual` 排序、中英双语，让原生壳与内嵌 WebView 浑然一体。
3. **安全底座 100% 锁定在原生 Swift + Keychain（真绿锁 `verified_app`）**：
   - 账号 Refresh Token、设备 X25519 私钥、TrustStore 公钥钉扎全部存于 iOS Keychain（`AfterFirstUnlockThisDeviceOnly`，不同步 iCloud），**私钥与敏感凭证绝不进入 JS / `WKWebView`**。
   - 所有端到端加密（`Noise_IK`）握手、防降级守卫和 Commit-Reveal SAS 核对码计算均由原生 `AfieldClientCore` 执行。
4. **单连接复用、零重复胶水**：
   - 原生 `AfieldClientCore` 持有唯一一份控制面连接与设备隧道池；原生控件与内嵌 WebView 共享同一条隧道与认证态，通过「高频推流 + 通用 RPC/HTTP 代理」双通道桥接，新增 Connector / Web 功能时 iOS 侧几乎零胶水改动即可直接复用。
5. **本期范围边界**：
   - **包含**：完整远程操控闭环（Local/OIDC 登录、侧滑菜单/设备/项目/会话、Commit-Reveal SAS 配对、对话+审批+附件、终端）、原生推送（M1 直连 APNs + JPush iOS + 本地后台兜底）、设备页（Agent 开关/设置/日志/端口预览）、对话侧栏 Sheet（文件浏览/代码与 PDF 预览/Git Diff/终端/Slot）、云盘（WebView 复用）。
   - **本期不包含**：Orches 编排工作区（保持路由和侧栏入口隐藏，架构上天然预留）。

---

## 2. 总体分层架构

```mermaid
flowchart TB
  subgraph NativeUI["原生表现层 (SwiftUI + UIKit, iOS 18+ / iOS 26 Liquid Glass)"]
    Shell["ShellViewController<br/>手机左边缘抽屉 / iPad NavigationSplitView"]
    Sidebar["原生左侧滑菜单 SidebarView<br/>搜索 / 置顶 / 最近 / 设备色标 / 项目→对话 / 设置与云盘入口"]
    Chrome["原生高频控件层 (叠在 WebView 上方的兄弟视图)<br/>顶栏 / Composer (UITextView+胶囊+附件) / ApprovalDock / 终端扩展键栏"]
    NativePages["原生页面 & Sheet<br/>登录 (Local+OIDC) / SAS 8位配对 / 新建对话 / 设置 / QuickLook"]
  end

  subgraph WebPool["双常驻 WKWebView 池 (本地签名静态包 afield-app://app/)"]
    MainWV["主 WebView (常驻复用)<br/>路由切换零白屏: 对话流 / 设备页 / 云盘页"]
    SheetWV["辅助 Sheet WebView (懒加载常驻)<br/>右侧栏: 文件树 / 代码预览 / Git Diff / xterm 终端 / Slot"]
    SafariVC["SFSafariViewController<br/>端口预览公网隔离页 (__Host-afield_preview)"]
  end

  subgraph Bridge["NativeWebBridge (afield.native/3)"]
    StreamCh["高频推流通道 (16ms 合批)<br/>AAP watch 原始帧 / Terminal attach / Theme & Insets / Route"]
    ProxyCh["受控传输代理通道 (白名单校验)<br/>rpc.unary / rpc.stream / http.request / file.pick & quicklook"]
    Scheme["StaticBundleSchemeHandler<br/>仅托管本地签名静态资源 (严格 CSP)"]
  end

  subgraph Core["Packages/AfieldClientCore (独立 Swift Package, 可 swift test)"]
    Auth["AuthManager<br/>Local / OIDC / 单飞 Refresh / Control HTTP"]
    Gen["Generated Swift Clients<br/>meshcall generate --language swift"]
    Control["ControlPlaneClient (afield.v1.Control)<br/>watch_devices / list_sessions / open_tunnel / SAS 中转"]
    Pool["DeviceTunnelPool (meshcall-swift v0.5.1)<br/>普通隧道 + Noise_IK E2E 隧道 + 防降级"]
    AAPMeta["轻量 AAP v0.1 元数据模型<br/>Session / Interaction / Selection / Queued / Load"]
    Sec["Security<br/>Keychain SecretStore / TrustStore / Commit-Reveal SAS"]
    Cache["LocalCache<br/>设备/会话列表 + 最近对话原始 AAP 快照 (离线只读)"]
    Push["PushCoordinator<br/>APNs 直连 / JPush（SDK adapter）+ 本地通知投影兜底"]
  end

  subgraph Cloud["Afield 后端与工作设备"]
    Server["server-v1 (HTTP + afield.v1.Control + Push + Drive)"]
    Router["云端边缘 Router (自动故障转移)"]
    Conn["connector-v1 (7 业务服务: AAP + Agents/Device/Terminals/Logs/Previews)"]
  end

  Shell --- Sidebar
  Shell --- Chrome
  Shell --- MainWV
  Chrome -.->|"打开右侧栏"| SheetWV
  Chrome -.->|"打开端口预览"| SafariVC
  NativePages --> Core
  Sidebar --> Core
  Chrome --> Core

  MainWV <--> Bridge
  SheetWV <--> Bridge
  Bridge <--> Core

  Auth <--> Server
  Push <--> Server
  Control <--> Router
  Pool <--> Router
  Router <--> Server
  Router <-->|"普通 / Noise_IK E2E"| Conn
```

---

## 3. 三层页面形态与视觉对齐规范

整个 App 的界面清晰划分为 **三层形态**，所有页面都挂在标志性的 `ShellViewController`（卡片式左侧滑抽屉 + `UINavigationController` 液态玻璃顶栏）之内：

### 3.1 页面与控件归属矩阵

| 层级 | 模块 / 页面 | 原生部分（SwiftUI / UIKit + Liquid Glass） | WebView 部分（本地打包 `web-v1`） |
| --- | --- | --- | --- |
| **一层：全原生简洁/安全/入口页** | **左侧滑抽屉菜单**（`SidebarView`） | 完整保留 v2/`v1poc` 视觉与手势（卡片推开、底部悬浮液态玻璃「新会话」主胶囊 + 圆形头像按钮）；数据对齐 `web-v1`：搜索、设备列表（色标圆点+绿锁）、置顶、项目→对话、`recent`/`manual` 排序、云盘入口 | 无 |
| | **设置 / 登录 / SAS 配对 / 新建对话** | 全原生 Sheet/页面：Local + OIDC `ASWebAuthenticationSession`、大号 `XXXX-XXXX` SAS 核对码配对、选设备/Agent/项目新建对话、账号/外观/语言/推送/已配对设备/缓存清理设置 | 无 |
| **二层：原生交互壳 + WebView 桥接页** | **对话页**（`ConversationViewController`） | 顶部液态玻璃导航栏（左：侧滑菜单钮；中：标题与状态/绿锁；右：侧栏 Sheet 钮 + 更多菜单）；底部 `ChromeLayerView` 兄弟层叠加原生 **审批 Dock**、原生 `UITextView` **输入框**（附件/相册、模型/推理/权限胶囊、排队/长按插话、停止）、**回到底部玻璃胶囊**，随 `keyboardLayoutGuide` 联动 | 全屏铺满的主 `WKWebView`（`setContentScrollView` 绑定顶栏穿透），渲染对话流式线程（AAP v0.1 → `timeline-adapter` → Markdown/Shiki/思考/工具/Diff/附件卡片/Slot 入口） |
| | **对话侧栏 / 对话 Sheet**（`ConversationPanelSheet`） | 原生 Liquid Glass Sheet 外壳 + 原生顶部导航栏（标题、标签切换、关闭钮）+ **终端原生扩展键栏**（Esc/Tab/Ctrl 锁存/方向键/控制权胶囊）；PDF/Office 点开转原生 **`QLPreviewController`** | 辅助常驻 `WKWebView`（不销毁底层对话滚动位），直接渲染 `web-v1` 右侧栏组件（文件树、代码/Markdown/HTML/图片预览、Git Status & Diff、xterm.js 终端、子 Agent/计划/清单 Slot） |
| **三层：通用 WebView 功能页 + 原生液态玻璃顶栏** | **设备详情页**（`EmbeddedWebPageViewController`） | 原生顶部液态玻璃导航栏（左：侧滑菜单或返回钮；中：设备名 + 在线色点/绿锁；右：原生玻璃操作按钮如刷新/配对/更多），`setContentScrollView` 玻璃穿透 | 复用主 `WKWebView` 直接加载 `web-v1` 设备页主体（隐藏 Web 顶栏与左抽屉）：概览、Agent 开关与全部 11 个 Agent 本地设置/Provider/用量、端口预览列表、日志流、安全管理 |
| | **云盘页 / 其他长尾功能页**（同 `EmbeddedWebPageViewController`） | 原生顶部液态玻璃导航栏（左：菜单/返回钮；中：页面标题/路径；右：原生玻璃操作钮，如「新建文件夹」「上传」——通过 `chrome.actions` 桥接动态声明或按路由绑定）；上传/下载调用原生文件选择器与 `URLSession` | 复用主 `WKWebView` 直接加载 `web-v1` `/drive` 等页面主体；端口预览点击外部打开时使用原生 **`SFSafariViewController`**（保障 `__Host-afield_preview` Cookie 隔离与 HMR） |

> [!TIP]
> **为什么把第三层抽象成通用的 `EmbeddedWebPageViewController`？**
> 它与 `ConversationViewController` 共享同一套 `UINavigationController` 顶栏穿透机制（`setContentScrollView(webView.scrollView, for: .top)`）和顶部安全区 `insets` 同步协议。以后 `web-v1` 新增任何功能页（如端口预览总览、账号 Provider 库等），iOS 端只需在侧栏加一个入口并配好原生顶栏标题/按钮，页面主体直接零成本复用 `web-v1`，同时保持 100% 统一的原生液态玻璃导航体验！

### 3.2 原生与 Web 视觉一致性约束

- **单一语义 Token 映射**：`AppTheme.swift` 严格对照 `web-v1/app/globals.css` 与 `afield-ui` 的浅/深语义变量（背景、表面、浮层、边框、主次文字、成功/警告/错误状态色、设备 8 色语义色板），不使用硬编码杂色。
- **材质与圆角**：iOS 26 使用系统 `glassEffect` 悬浮顶栏、底部输入框和审批区；iOS 18–25 降级为 `.ultraThinMaterial`；「减弱透明度」时自动退回不透明语义背景，「增强对比度」时加 0.5pt 语义描边并向 WebView 同步 `high_contrast: true`。
- **内容穿透与安全区**：主 WebView 铺满全屏（Edge-to-Edge），原生顶栏、审批区、输入框叠在其上方；原生层实时测量顶/底遮挡高度 + 键盘高度，通过 `chrome.theme.insets` 同步为 CSS `--afield-inset-top` / `--afield-inset-bottom`，保证消息流平滑穿过玻璃下方且滚到底部时精准停在输入框上方。
- **图标与双语**：复用 `web-v1` 同一套 Agent SVG 图标（已在 `v1poc/ios` 有资产沉淀），文案使用 `Localizable.xcstrings`（保持 `zh-CN` 与 `en` 键 100% 对齐，注意不 `sort_keys`），并同步遵循 `apple-ux-writing` 规范。

### 3.3 消除「网页套壳感」的 8 项原生化精修铁律

要让用户第一眼完全看不出是 WebView 混合实现，必须在 UIKit、WebKit、CSS 与交互浮层四个层面做手术级接缝消除：

1. **零白屏、零闪底、零首帧闪烁**：
   - `WKWebView` 配置 `isOpaque = false`、`backgroundColor = .clear`、`scrollView.backgroundColor = .clear`、`underPageBackgroundColor = .systemBackground`；
   - 在 `.atDocumentStart` 注入初始 `WKUserScript`，在首帧绘制前就把亮/暗类名与 `--afield-inset-*` 写入 `<html>`，杜绝浅/深色切换或冷启动闪白；
   - 切对话/切设备页/切云盘页全部走单页 SPA 内部 `chrome.route` 切换，绝不重新 `load` 网页，杜绝浏览器加载白屏。
2. **原生级 120Hz 滚动与液态玻璃顶栏穿透**：
   - 嵌入态 WebView 严禁再嵌套全屏 `overflow-y: auto` 滚动盒，统一走文档主滚动器，让 UIKit `webView.scrollView` 接管 ProMotion 弹性阻尼与点击状态栏回顶；
   - 每一个 WebView 页面（对话页、设备页、云盘页、侧栏 Sheet）都绑定 `setContentScrollView(webView.scrollView, for: .top)`，让顶部液态玻璃导航栏的 Scroll Edge Effect 真正随着 Web 内容滚动自然浮现；内容靠 `padding-top/bottom` 避让，绝不缩小 WebView 视口裁切玻璃穿透。
3. **一切浮层归原生（绝不在 WebView 里弹网页弹窗/菜单/Toast）**：
   - 嵌入式 `web-v1` 检测到 `window.afieldNative` 时，把所有浮层能力桥接给原生组件：
     - 确认弹窗/危险操作 → 原生 `UIAlertController` / SwiftUI `.confirmationDialog`（`ui.confirm`）；
     - 三点菜单/上下文菜单 → 原生 `UIMenu` / ActionSheet（`ui.menu`）；
     - 轻量文本输入（重命名、新建文件夹）→ 原生输入框弹窗（`ui.prompt`）；
     - 状态提示 → 原生悬浮玻璃胶囊 Toast + 触感反馈（`ui.toast`）；
     - 图片大图 → 原生全屏图片查看器（捏合缩放、下拉关闭、存相册/分享，`ui.image_viewer`）；
   - 同时通过 `WKUIDelegate` 兜底拦截任何意外的 `alert`/`confirm`/`prompt`，绝不出现带 `afield-app://` 标题的丑陋系统 JS 框。
4. **字体、色阶与亮暗主题像素级接缝对齐**：
   - 嵌入态强制使用 `-apple-system, "SF Pro Text", "PingFang SC"` 与 `ui-monospace, "SF Mono"`，和原生 SwiftUI 共用同一套系统字形与渲染抗锯齿；
   - Web 底色与卡片色阶严格对齐 iOS `UIColor.systemBackground` / `secondarySystemBackground`，确保原生顶栏、原生输入框与 Web 内容区之间无色差接缝；
   - 实时同步 iOS Dynamic Type（`font_scale`）、「减弱透明度」和「增强对比度」。
5. **清除一切 Web 触摸「露馅痕迹」**：
   - 全局注入 `-webkit-tap-highlight-color: transparent`、`-webkit-touch-callout: none`；
   - 非文本区域（按钮、标签、卡片头、列表行）严格 `user-select: none`，仅对话正文、代码块、日志允许选择复制；
   - 屏蔽触摸设备上的 `:hover` 粘滞态，仅保留贴合 iOS 的 `:active` 按压反馈；关闭页面双指缩放与 `allowsBackForwardNavigationGestures`。
6. **手势所有权隔离 + 全链路原生触感**：
   - 完整继承 `v1poc/ios` 压测通过的 `ShellViewController` 20pt 左边缘兄弟条手势，确保 WebView 内代码块/表格横向滚动与左侧滑抽屉 100% 零打架；
   - 关键操作（开关切换、审批、复制、折叠展开、报错）均经 `haptic` 触发对应 iOS 震动反馈（selection / light / success / warning）。
7. **表单键盘防放大与原生化**：
   - 聊天主输入 100% 用原生 `NativeComposerEditor`（`UITextView`）；
   - WebView 功能页（如设备页 Agent 配置）里所有 `<input>` / `<textarea>` 强制 `font-size >= 16px` 杜绝 WebKit 自动放大视口，简单输入优先走原生 `ui.prompt`。
8. **媒体、文档与外链走系统级原生容器**：
   - PDF / Office 文档下载到沙箱后调原生 `QLPreviewController`（QuickLook）；
   - 端口预览和外部网页一律用原生 `SFSafariViewController` 弹出，App 内部 WebView 永远不跳转到不可控外部站点。

---

## 4. 关键架构创新：`web-v1` 嵌入式模式 + `afield.native/3` 双向桥接

> [!IMPORTANT]
> 为什么不沿用旧版 `web-v1/embed` 的 `afield.render/2`？
> 1. 旧 `afield.render/2` 消费的是已过时的 UI `WatchEvent` / `Message[]` 模型，而 `connector-v1` 现已输出第一方 AAP v0.1（`Snapshot` / `Turn` / `TimelineItem` / `Interaction` / `Slot`）；
> 2. 本次希望把**设备页、右侧边栏、云盘**也交给 WebView 省事——如果按旧模式为 50+ 个 RPC 方法和 HTTP 端点手写专用 Bridge 消息，胶水层会比原生重写还重。

### 4.1 纯 Next.js 移动端静态导出：`AFIELD_MOBILE_EMBED=1` + `/embed`（零 Vite，iOS & Android 共用）

旧版 Vite `web-v1/embed/` 停留在 v1 重写前的 `afield.render/2` 旧模型且只含简化版对话与终端，**直接淘汰**（后续移入 `_deprecated/`）。**不再引入或维护第二套 Vite 构建体系**，统一复用 `web-v1` 现有的 Next.js 16 静态导出流水线：

1. **在 `web-v1/next.config.ts` 新增 `AFIELD_MOBILE_EMBED=1`**（与现有 `AFIELD_DESKTOP_EXPORT=1` 完全并列）：
   - `output: "export"`、`distDir: ".next-mobile"`、`images: { unoptimized: true }`、`env: { NEXT_PUBLIC_AFIELD_MOBILE_EMBED: "1" }`；
   - 保持同一套 Next.js 16、Tailwind v4、`tsconfig` 与 `@/` 路径解析，零配置漂移。
2. **编译期 Tree-Shaking 保持单状态主脑**：
   - 在 `components/providers.tsx` 中通过 `process.env.NEXT_PUBLIC_AFIELD_MOBILE_EMBED === "1"` 切换到轻量的 `<MobileEmbedProviders>`（通过 `afield.native/3` 复用原生 `AfieldClientCore` / Android `:core` 的隧道与 HTTP 代理，JS 中不持真 Token、不碰 IndexedDB 私钥）；
   - 编译期直接剪掉桌面 `WorkbenchProvider`、`AssistantProvider`（Orches + QuickJS-WASM + Pi-Agent-Core）、网页 `Toaster` 与 `WebContextMenuHost`。
3. **单静态入口 `app/embed/page.tsx` + `next/dynamic` 按视图拆 chunk**：
   - 响应原生 `chrome.route` 在 `chat` / `device` / `drive` / `panel` 四个视图间 SPA 零白屏切换；
   - 四个视图用 `next/dynamic(..., { ssr: false })` 懒加载，直接 `import` 最新主线组件：`components/conversation/*`、`timeline-adapter.ts`、`SidePanel`、`DeviceAgents`、`DeviceLogsPanel`、`DevicePreviewsPanel`、`FileBrowser`、`TerminalsPanel`、`DriveBrowser`；
   - 打包脚本按 Next.js manifest 仅拷贝 `/embed` 与其引用的 `_next/static/` 进 App Bundle（不携带 `/admin`、`/orches` 等无关页面），由原生 `StaticBundleSchemeHandler`（`afield-app://app/`）与 Android `WebViewAssetLoader` 本地按需托管。
4. **3 个极薄桥接适配收口**：
   - `MobileTunnelAdapter`（实现 `DeviceTunnelManager` → `rpc.unary` / `rpc.stream`）；
   - `MobileControlHttpAdapter`（`control-http` 相对路径 → `http.request`）；
   - `MobileNativeUiAdapter`（`toast` / `ConfirmDialog` / `openContextMenu` → 原生 `ui.toast` / `ui.confirm` / `ui.menu`；复杂配置表单走原生全高液态玻璃 Sheet）。

### 4.2 `afield.native/3` 双通道桥接协议

通道沿用 `WKScriptMessageHandler`（`window.webkit.messageHandlers.afield.postMessage(obj)`）与 `evaluateJavaScript("window.afield.receive(<json>)")`，所有消息带 `v: 3`、16ms 按帧合批（`batch`），`ready` 握手前排队。

#### 通道一：高频推流与原生外壳同步（零重复订阅）

| 方向 | 消息类型 | 用途 |
| --- | --- | --- |
| 原生 → Web | `chrome.theme` / `chrome.locale` | 亮暗模式、安全区 `insets`（含键盘与原生栏高度）、`font_scale`、`reduce_motion`、`high_contrast`、语言 |
| 原生 → Web | `chrome.route` | 无白屏切换内嵌视图（`chat` / `device` / `drive` / `panel`）及参数（`device_id`、`session_id`、`tab`、`path`、`slot_id` 等） |
| 原生 → Web | `aap.snapshot` / `aap.event` / `aap.older` / `aap.cached` | **直接透传 `aap.v1.Sessions/watch` 原始 JSON 帧**！`web-v1` 内直接复用 `timeline-adapter.ts` 归约渲染；原生侧同步解码轻量字段驱动审批 Dock 与 Composer，共用同一条订阅流 |
| 原生 → Web | `term.snapshot` / `term.output` / `term.control` / `term.rejected` / `term.exit` / `term.closed` / `term.key` | 终端双向流与原生扩展键栏事件 |
| 原生 → Web | `scroll` | 原生「回到底部」按钮触发滚动 |
| Web → 原生 | `ready` / `scroll_state` / `haptic` / `copy` | 握手、滚动位置回传（控制回到底部胶囊显隐）、触感反馈、剪贴板 |
| Web → 原生 | `aap.load_older` / `aap.interact` / `aap.open_slot` | 向上翻页、消息流内审批点击（与原生审批 Dock 等价）、打开子 Agent/计划 Slot Sheet |
| Web → 原生 | `chrome.actions` | 功能页（如设备页、云盘页）声明当前子 Tab 所需的顶部右上角按钮（图标、文案、action_id），由原生液态玻璃顶栏渲染；点击后原生回发 `chrome.action_trigger` |
| 原生 → Web | `chrome.action_trigger` | 用户点击原生顶栏操作按钮时通知 WebView 执行对应页面动作（如新建文件夹、刷新扫描、切换子视图） |
| Web → 原生 | `nav.open_file` / `nav.open_panel` / `nav.open_preview` / `nav.open_link` / `nav.open_drive` | 打开文件预览（代码进 Sheet、PDF/Office 走 QuickLook）、唤起端口预览 `SFSafariViewController`、外部链接、定位云盘 `drive:/…` |

#### 通道二：受控通用传输代理（赋能设备页 / 右侧栏 / 云盘，免手写 50 个桥接接口）

| 方向 | 消息类型 | 原生层执行与安全校验 |
| --- | --- | --- |
| 双向 | `rpc.unary` / `rpc.unary.result` | 按 `device_id` 复用 `DeviceTunnelPool` 调用白名单内的 7 个业务服务（`aap.v1.*`、`afield.v1.Agents` / `Device` / `Terminals` / `Logs` / `Previews`） |
| 双向 | `rpc.stream.open` / `rpc.stream.frame` / `rpc.stream.close` / `rpc.stream.cancel` | 复用隧道打开/取消服务端流（日志流、预览状态流、Agent 状态流、Slot 订阅流） |
| 双向 | `http.request` / `http.response` | **仅接受相对路径**（如 `/drive/list`、`/previews`），由 Swift `ControlHTTPClient` 拼接当前 `controlUrl` 并注入 Keychain Access Token，自动处理 401 单飞刷新，彻底绕开 `WKURLSchemeHandler` 的 POST body / CORS / Cookie 坑 |
| 双向 | `ui.confirm` / `ui.menu` / `ui.prompt` / `ui.toast` / `ui.image_viewer` | **原生浮层接管**：WebView 内的确认弹窗、三点菜单、简单文本输入、Toast 提示、图片大图查看统一交给原生 iOS 控件渲染并回传用户选择结果 |
| 双向 | `file.pick` / `file.upload_drive` / `file.download` | 唤起 iOS 原生文件/相册选择器，大文件由 Swift `URLSession` 直传 S3/R2 预签名地址（支持进度回传与加密文件一次性密钥加密） |

> [!CAUTION]
> **安全边界硬约束**：
> - `rpc.*` 严格白名单放行 7 个设备业务服务，拒绝任意未注册服务调用；
> - `http.request` 严禁传入绝对 URL，防止 Token 被引导发送到非当前 Control Server 的域名；
> - WebView 开启严格 CSP（静态资源仅允许 `afield-app:`，媒体仅 `data:` / `blob:`），禁止加载任意外域脚本。

---

## 5. `AfieldClientCore` 核心模块与关键协议设计

### 5.1 契约驱动的 Swift 代码生成

- 依赖同级目录 `meshcall/meshcall-swift`（v0.5.1，Swift 6，零三方依赖，仅 Foundation + CryptoKit，自带 `Endpoints/list` 边缘故障转移与 `Noise_IK`）。
- 契约生成链（与 `web-v1` / `desktop-v1` 一致，禁止手改生成物）：
  - `server-v1/generated/afield-v1-control.meshcall.json` → `meshcall generate --language swift` → `AfieldClientCore/Sources/AfieldClientCore/Generated/ControlClient.swift`
  - `connector-v1/generated/afield-v1-connector.meshcall.json` → `meshcall generate --language swift` → `DeviceClient.swift`、`AgentsClient.swift`、`TerminalsClient.swift`、`LogsClient.swift`、`PreviewsClient.swift`
  - `aap.v1.Agents` & `aap.v1.Sessions`：基于 `@afield/aap` 的 `spec/v0.1/schema.json` 提供精简强类型 Swift 客户端 + 轻量元数据解码（`AapSession`、`AapInteraction`、`AapSelection`、`AapQueuedItem`、`AapLoadState`），消息正文与完整 `TimelineItem` 保持 `RawJSON` 透传给 WebView，既保证类型安全又零冗余反序列化开销。
- 新增 `ios-v1/scripts/sync-contracts.sh`（支持 `--check` 供 CI 校验漂移）。

### 5.2 认证与多服务器管理

1. 登录前先调 `GET /auth/config` 探测 `auth_mode`（`local` | `oidc`）、`oauth_enabled` 与 `oidc` 配置；控制面地址保留部署路径（云默认 `https://afield.pipicore.cn/api/control`）；
2. `local` 模式：`POST /auth/login`（账密，带 `client_id` 与 `client_platform: "ios"`）；服务端配置了 OAuth provider 时走 `GET /auth/oauth/start?redirect_uri=afield://auth/callback` → `ASWebAuthenticationSession` → `POST /auth/oauth/callback` 换双 Token；未配置 provider 时走 RFC 8628 设备流（`POST /auth/device/start` → 浏览器打开 `<web_origin>/claim` 确认 → 轮询 `POST /auth/device/poll`）；`ManualLoginView` 的 Cloud 与自托管入口默认走浏览器流（按 config 选 OIDC/OAuth/设备流），邮箱密码表单只通过显式的「Sign in with email and password」入口进入，OIDC 模式拒绝该入口；
3. `oidc` 模式：App 直接对 OIDC Provider 走 PKCE（`GET /auth/config` 的 `oidc.authorization_endpoint` / `token_endpoint`，回调 `afield://auth/oidc/callback`），再用 IdP access token 调 `GET /auth/me`；刷新直接打 IdP `token_endpoint` 并持久化轮转后的 refresh token；设备流与扫码登录在 `oidc` 模式下同样可用（上游登录由 web 端完成）；
4. 扫码登录使用 v3 二维码（`serverUrl`/`userId`/`loginToken`）：`POST /auth/mobile-login/request` 返回 `request_secret`，后续 `status` 与 `exchange` 必须携带；
5. `access_token` 仅存内存；`refresh_token`、`auth_mode` 与（直连 OIDC 会话的）`oidc_token_endpoint`/`oidc_client_id` 连同本机持久化 `client_id` 存入 Keychain（`dev.afield.v1`，按 `server_url` 隔离）；
6. 全局 `actor AuthSession` 维护单飞（single-flight）刷新队列：合并并发刷新请求，只有明确收到刷新端点 401/吊销才清空本地并通过 `.authCleared` 事件退回登录页，网络抖动绝不误踢下线；
7. 旧 v2 安装的 Keychain 只有 access token、没有 refresh token：升级后清除旧 token 并强制重新登录（不做透明迁移）；
8. 设备目录与在线状态：`afield.v1.Control/list_devices` + `watch_devices` 驱动 `ControlDeviceDirectory`（快照/增量/移除、断线退避重连，`ControlPlaneDeviceSource` 桥接 MeshCall 流）；App 将 `ListDevicesResponseDeviceRecord` 映射为 `V2Connector`（保留 ownership/share/mode_hint/color/e2e 字段），同步 `DeviceTunnelPool.updateModeHints` 与 `TrustStore.syncDeviceNameHints`，按 `DeviceSync.classifyDeviceUpsertTransition` 处理离线/模式切换，设备移除时清理会话、仪表盘行、名称备忘、隧道与本地缓存切片；共享设备只读；`V2ConnectorCapabilities` 按 v1 数据源接通情况驱动入口显隐（owner 的 Agent/项目/会话入口已打开，workspace 文件预览仍按 `readsWorkspaceFiles` 隐藏至 v1 文件切片）；
9. 设备管理写操作：重命名/删除/颜色走 `afield.v1.Control` RPC；v1 无 connector-token 轮换，删除设备即吊销凭证并清除本地信任钉扎；CLI/桌面登录配对使用 `POST /auth/device/start` 生成的 8 位 Crockford 配对码，App 通过 `GET /auth/device/preview` + `POST /auth/device/claim` 预览并批准（`PairDeviceSheet` 显示 `afield-connector login --server <url>` 命令）。
10. 会话数据面（D/E）：`V2SessionRepository` 在 `V2SessionDetailService`/`V2RuntimeInteractionService` 边界注入 `AapSessionService`（旧 `/api/v2` 路径保留 `aap == nil` 构造回退）：读走 `AapSessionTransport` + `AapSessionLiveAdapter`（snapshot / watch / 更早历史 / 文档 slot / export），写走 `AapSessionActions`（send / steer / interrupt 含 slot 停止 / respond / runCommand / selection / queued cancel+promote / rename / fork / rewind / create）；附件上传经 `AttachmentTransferService`，以设备路径作为附件身份；
11. 会话列表与项目（F3，按上游 v3 模型）：`DashboardV1Service` 维护每设备一个 slice 的 `SessionMerger` 合并状态——普通设备走控制面 `afield.v1.Control/list_sessions` 流（失败退回 `list_sessions_once`），已激活加密设备直连隧道 `get_sessions` + `list_projects`，普通设备的项目记录走 `afield.v1.Device/list_projects`，`watch_sessions` 与 `Device.watch` 提供实时更新；`ok` 替换该设备 slice，`offline`/`timeout`/`error` 保留缓存 slice 标 stale，`encrypted` 不清空（五条规则见 `contracts/afield-v1/session-merge-vectors.json`）；冷启动从本地恢复的行以 offline + stale 起步；`V2DashboardRepository` 只做投影（连接器状态来自目录 presence 与 slice 状态，会话按 pinned → updated_at DESC → device_id → id 全局排序，cwd/worktree 归属项目、隐藏/归档过滤、计数与最近活动）；会话 pin/archive/read 与项目 CRUD 走 v1 Device RPC，`V2SessionReadCoordinator` 以 `afield/unread` 为权威；
12. 新会话准备与 Agent 管理（F3）：`afield.v1.Agents` list/settings/update_settings/enable/disable 驱动设备 Agent 列表与配置，`aap.v1.Agents/inspect_context` 提供新会话能力位/catalog/commands，`DeviceClient.ensure_project` 解析/创建项目，`DeviceClient.fs_list` 用于家目录解析与目录选择；owner 设备打开 `V2ConnectorCapabilities` 的 `managesAgentRuntimes`/`managesProjects`/`createsSessions`，workspace 文件预览仍按 `readsWorkspaceFiles` 隐藏至 v1 文件切片。
13. 离线快照缓存（G1）：原始 AAP 快照是唯一的离线会话内容载荷——`AapOfflineSnapshotCache` 把 `get_snapshot` 原始响应、watch `snapshot` 帧以及 watch 增量/历史合并后的桥接状态写入 `LocalCache.forScope(serverURL:accountID:)`（同 epoch 的后续有界快照保留已加载的更旧 turn，文档 slot 文本随快照缓存）；打开离线/冷启动会话时由 `AapSnapshotMapper` 映射为非持久化 restore seed 交给 `V2SessionRepository`（标记 stale，离线禁发消息与审批），首次在线连接用权威快照整体替换且不回 graft seed 行；`V2LocalStore`/GRDB 只保留本地状态（draft、pending/queued、通知、预览、SubAgent activity），不再写映射后的时间线行，一次性迁移清空旧行、旧内容字段与旧 JSON 内容；Settings 缓存页用量/上限/清理同时覆盖快照缓存（保留置顶会话），设备移除/模式切换与登出按 scope 清理快照。
14. v1 文件数据面：`afield.v1.Device` 新增 `fs_mkdir`/`fs_move`/`fs_trash`/`fs_delete`/`fs_upload`/`fs_walk` 与 `fs_write` 可选 `if_match`（create-only 或 sha256 乐观锁，冲突返回 `stale`）；iOS `DeviceFilesV1Service` 提供全部文件操作（read/write/download/walk/mkdir/move/trash/delete/upload），`V2WorkspaceFilesService` 在 v1 设备上全部优先走设备隧道，附件原文件下载经 `fs_read`，工作区文件预览升级为原生 v1 预览（文本/代码行定位、Markdown、图片缩放、PDF、SVG、QuickLook 兜底）；owner 设备重新打开 `readsWorkspaceFiles` 能力位（目录选择、文件浏览、预览、下载、写入、trash、上传与递归 walk 均走 v1）。
15. Claude adapter M2 批次映射（协议仓 `01e03e2`，`vendor/aap` 已 re-vendor）：问答工具 `output` 为对象 `{questions, answers}` / `{questions, declined}`（`QuestionAnsweredModel` 读 `output.answers`，拒答显示为无答案）；子代理 slot 顶层不再带 `parent_item_id`，派发调用以 `content.dispatchItemId` 关联；仅终态行按 `claude/parent_slot_id` 嵌套（`content.parentItemId`），运行中的卡片不挂父级（客户端 sidecar 只收顶层卡，挂父级会在运行期间消失），父级信息以 `content.parentSlotId` 携带；终态 slot 映射为时间线 settled `agent_call` 行并保留真实结局与摘要，放在派发它的那一回合的 band；派发调用与父回合都不在已加载窗口时不生成行（曾暂泊在窗口末尾，导致已结束的子代理出现在最新消息下方）；运行中 slot 行带 `content.agents[slotID] = {taskId, status: running}` 供逐任务停止控件读取；`ext["afield/line_stat"]` 三态：`counted` → `content.lineStat` 数字，`skipped` / `uncounted` → `content.lineStat = {skipped|uncounted: true}`（否则 Code 页会回退到对伪 diff 做前缀计数）；排序键 `afield/native_message_id` / `afield/content_block_index(_source)` 随 `source.ext` 原样携带、**不**提升到 `source`（`nativeMessageId` 是 Code 页消息分组键，写入会把同一 API 消息的行合并成一行，属未验收的 UI 变化，留待专门波次）；session `ext["afield/per_task_stop_affordance"]` → `session.subagent_control` 能力位；重载回合可为 `interrupted`、子代理回合可 `error` 且无 error 对象；M1 仍 `changesSupported=false`（Changes 数据面属 M2 #10）。
16. 会话层对上游 v3 对齐（P1）：watch `snapshot` 按 v3 `applySnapshot` 语义整窗替换——快照范围内的行以快照为准（范围内缺失即删除，不再只 upsert 留幽灵行），同 epoch 重连时保留早于快照首行的已加载旧行（`AapSnapshotOlderRows` / `preserveOlder`）；epoch 变化由快照整体替换，不再发客户端自造的 `session.refetch_required`。分页界限取 v3：首帧/watch `max_turns=12`、历史页 10（上限 25）、slot 10；v2 的 latest 页改按请求的页大小换算 turns 读取（不再忽略 limit）。运行状态按 v3 的错误形状：`load.state == "failed"` 优先判 error；非 running/waiting 且最后一个 turn `status == "error"` 也判 error。
17. 会话层对上游 v3 对齐（P2）：`respond` 不再以本地交互存在为前置——只发 `interact(interaction_id, action_id, input)`，桥里还有交互时用 schema 做 v2→AAP 转换，没有时按无 schema 规则展平 `answers` 包装（`AapInteractionInputCodec.encodeForInteract`），`interaction_closed` 由服务端原子门控返回并映射为同码 `V2RuntimeError`；子代理 slot 归属：wire `parent_item_id`（ACP/Antigravity）是派发工具调用的 item id，只写 `content.dispatchItemId`、不再当父级（仅 `claude/parent_slot_id` 嵌套）；`childrenPage` 的 id 是 slot id（卡片行 id = slot.id）；重命名走 `afield.v1.Device/rename_session(also_agent: true)`（`DashboardV1Service.setSessionTitle`）；补 AAP `sessions.delete` 动作（`AapSessionActions.delete` / `AapSessionService.deleteSession`，connector 目前返回 `unsupported_capability`）；去掉合成的 `session.subscribed` 事件，AAP watch 以首帧（快照）为订阅成功信号（仓库在第一个事件上置 connected 并 reconcile，legacy realtime 的 `session.subscribed` 仍兼容）；`DashboardMerge` 去掉 v2 的 `lastReadSeq`/`latestTurnEndSeq` 清 unread 规则——unread 以 connector 的 `afield/unread` 为准（`markSessionRead` 走 `afield.v1.Device`，乐观清仍是显式已读动作）。

### 5.3 E2EE 绿锁与 Commit-Reveal 8 位 SAS 配对

彻底移除旧壳子的 `afield-pair://v1` 二维码与 `Noise_IKpsk2`，按 [next-architecture-proposal.md §1.9](file:///Users/t4wefan/code/github/Afield/docs/v1/next-architecture-proposal.md#L222-L246) 实现：

```mermaid
sequenceDiagram
  participant iOS as iOS App (AfieldClientCore + Keychain)
  participant Srv as server-v1 (不可信中转)
  participant Dev as 工作电脑 Connector (Desktop/CLI)

  Note over iOS: 生成 pairing_id(128b) + nonce_c(32B)<br/>commit = SHA256("afield-v1/sas/commit" || device_id || pairing_id || c_pub || nonce_c)
  iOS->>Srv: afield.v1.Control/pairing_start(device_id, pairing_id, c_pub, label, commit)
  Srv->>Dev: afield.v1.DeviceAdmin/pairing_start
  Note over Dev: 弹出「收到来自 iPhone 的配对请求」<br/>用户点击「允许配对」后生成 nonce_d(32B)
  iOS->>Srv: 轮询 pairing_status(device_id, pairing_id)
  Srv-->>iOS: status=pending_reveal, d_pub, nonce_d
  iOS->>Srv: pairing_reveal(device_id, pairing_id, nonce_c)
  Srv->>Dev: 校验 commit 一致 → status=awaiting_approval
  Note over iOS,Dev: 双方本地计算 40-bit SAS = SHA256("afield-v1/sas/code" || ...)<br/>编码为 8 位 Crockford Base32: XXXX-XXXX
  Note over iOS: 用户目视核对一致 → 点击「确认一致」<br/>写入 Keychain TrustStore(device_id → d_pub, requireE2EE=true)
  Note over Dev: 用户点击「确认配对」→ 写入 paired_clients
  iOS->>Dev: 发起 Noise_IK_25519_AESGCM_SHA256 加密隧道握手
  Note over iOS: 握手成功 → 展示绿锁 (verified_app)
```

- **防降级铁律**：本地 `TrustStore` 钉扎为加密或服务端 `mode_hint == "encrypted"` 的设备，未配对报 `e2e_not_paired`、服务端下发明文隧道报 `e2e_required_locally`、公钥变更报 `device_pub_mismatch`、握手失败报 `e2e_handshake_failed`，绝不静默降级明文。
- **跨语言测试向量**：用 `contracts/` 中的 SAS 承诺、长度前缀编码和 Crockford Base32 测试向量在 `AfieldClientCoreTests` 做 100% 字节级断言校验。

### 5.4 原生推送（M1：APNs 直连 + JPush iOS 双通道 + 本地后台兜底）

> 本轮目标：打通「设备事件 → 服务端通知投影 / 远端推送队列 → iOS 远端通知 + 本地通知」的完整链路。不阉割能力，但对未实现的部分明确标注。

**当前实现（M1）**：
1. **服务端通知投影（本地通知的真实来源）**：
   - 设备通过 MeshCall `afield.v1.Control/notify_push` 上报事件，`PushService.notify_from_device` 在去重之后写入 Redis 最近通知投影（`afield:v1:push:recent:<user_id>`）：约 10 分钟 TTL、最多 50 条、最新在前。**即使没有远端推送 token、没有 Live Activity、且 `ios_route == "disabled"` 也会写入**，因此本地兜底不依赖 APNs 凭据。
   - 新增已鉴权路由 `GET /push/notifications?wait=<0..25>&known=<逗号分隔 id>`，响应 `{ "notifications": [<最新在前>], "server_time": "<iso>" }`，字段为 snake_case（`id` / `type` / `device_id` / `encrypted` / `session_id` / `agent_id` / `title` / `preview` / `summary` / `created_at`）。
   - 长轮询语义：投影中存在任何不在 `known` 中的 id 时立即返回完整投影；否则最多挂起 `wait` 秒（钳制 0..25，约每 0.45 s 重读 Redis；每轮检查客户端断开谓词，断开即提前结束挂起），出现新记录立即返回；超时仍返回当前完整投影。`known` 忽略空项并最多取 128 个；鉴权走 `current_user`，每用户只能看到自己的记录。
   - 隐私不变量：加密设备的投影记录完全无内容——固定标题 `Afield`、固定通用提示文案、无 `session_id` / `agent_id` / 设备文本；记录只在 Redis 短暂存在，不入库。普通设备记录与远端推送使用同一事件字段。
2. **iOS 远端推送（APNs 直连 / JPush）**：
   - `ios-v1/Afield/Notifications/PushRegistrationController.swift` 持有 `PushCoordinator(registrar: AuthSessionPushRegistrar(auth:), fallbackRoute: .apns)`；APNs device token 转小写 hex 持久化到 UserDefaults（不落日志），重启或 token 变化后重新同步。
   - **JPush iOS（可选通道）**：通过 SPM 链接官方 `jpush/jpush-sdk` 6.3.0（product `JPush`）与 `jpush/jcore-sdk` 5.6.0（product `JCore`；两包均含 device 与 x86_64 模拟器 slice），App target 加 `-ObjC` 链接标志。`Notifications/JPushAdapter.swift` 读取 `Info.plist` 的 `AFIELDJPushAppKey` / `AFIELDJPushChannel`（默认 `AppStore`）；通知开启时在 `AppDelegate` 启动一次 `JPUSHService.setup`，`didRegisterForRemoteNotificationsWithDeviceToken` 把 APNs token 转发给 `JPUSHService.registerDeviceToken`，`registrationIDCompletionHandler` 回调经 `NotificationService.handleJPushRegistrationID` 持久化（UserDefaults，不落日志）并通知 `PushRegistrationController` 重新同步。`AFIELDJPushAppKey` 为空或 SDK 未链接时 adapter 为 no-op，仍走 APNs 直连 + 本地兜底。服务端需配置 `AFIELD_CONTROL_JPUSH_APP_KEY`/`AFIELD_CONTROL_JPUSH_MASTER_SECRET` 并把 `ios_route` 设为 `jpush`；极光控制台需绑定 Bundle ID `com.afield.app` 并上传 APNs Auth Key（.p8）。
   - 生命周期：登录/恢复会话成功与回到前台时，若通知开关开启则调用 `syncRegistration(clientID:)`；设置页开关切换时同步注册/注销；退出登录在 `AuthSession.signOut()` 之前调用 `DELETE /push/token?client_id=<id>`；账号变化 / `authCleared` 重置本地推送状态。
   - 动态路由（读 `GET /push/config`）：`ios_route == "apns"` → 上报 APNs hex token；`ios_route == "jpush"` → 有 `registrationID` 时上报该 id；SDK 已链接且配置了 AppKey 但尚未拿到 id 时为等待态（`routeUnsupported == false`，不上报占位 token；若此前上报的是 APNs hex token 先 `DELETE /push/token` 清除）；SDK 未链接/未配置 AppKey 且无 id 时 `PushSyncState.routeUnsupported` 置位，设置页显示「JPush not supported in this build」；`ios_route == "disabled"` 或 unsupported 时若内存中仍有已上报的旧 token，先 `DELETE /push/token` 清除陈旧 token 再返回；删除失败保留错误并在后续同步重试。诊断写入 `push.route` / `push.registered` / `push.unsupported` / `push.error` / `push.jpush`（均不含 token 或完整 registrationID）。
   - 注销/重试：设置关闭、前台复检或退出登录都会把待注销意图持久化到 UserDefaults（仅成功的 `DELETE` 或成功的 `PUT` 重新注册后清除），离线/失败/退出登录未成功的 `DELETE` 会在下一次前台或已登录同步时重试；同步与注销共用一条串行操作链，避免快速 off→on 切换时在途 `DELETE` 落在新 `PUT` 之后；注销完成后若通知仍开启会自动补跑一次同步。
   - `AppDelegate` 实现 `didRegisterForRemoteNotificationsWithDeviceToken`、`didFailToRegisterForRemoteNotificationsWithError`、`didReceiveRemoteNotification:fetchCompletionHandler:`（记录诊断并立即完成回调，不记录 token 与内容；相同 token 重复回调不重复写日志/触发同步）；`NotificationService` 在授权通过/回到前台时触发 `registerForRemoteNotifications()`。
   - `Info.plist` 的 `UIBackgroundModes` 增加 `remote-notification`；新增 `ios-v1/Afield.entitlements`（`aps-environment = development`，分发/App Store 签名 profile 会覆盖为 production）并由 App target 的 iOS 配置引用；`MacCatalyst.entitlements` 同样声明 `aps-environment = development`（Catalyst 沿用同一 APNs 注册路径，分发 profile 覆盖为 production）。`preflight-release.sh` 校验 `aps-environment` 与 `remote-notification` 是否存在。
3. **本地后台兜底与展示**：
   - App 后台长轮询改走 v1 `GET /push/notifications`（`V2NotificationAPI` 基于 `AuthSession.pushNotifications`，401 自动刷新重试；已移除不存在的 `/api/v2/dashboard/notifications`）；前台做 catch-up；失败按指数退避（1 s 起、上限 30 s），正常 hold 行为不变。
   - **远端优先、本地兜底（防重复通知）**：`PushRegistrationController` 在每次 `apply` / `resetLocalState` / 退出登录 / 路由变化时把注册状态同步给 `NotificationService`；当远端推送可用（`route == "apns"` 或 `"jpush"` 且已注册 token 且通知授权通过，`remotePushActive`）时，本地投影路径**不再排本地横幅**（前台由远端 `willPresent` 规则处理），但仍记录 known owner、消费可见会话记录、将其余记录标记为已 post，使后续降级兜底不会重复投递同一事件；仅当远端不可用（disabled / JPush 未配置或等待注册 / 未注册 token / 未授权）时由本地投影发横幅。
   - `NotificationService` 保留按 id 去重、已送达账本与撤回语义，并扩展 `V2DashboardNotification` 解码兼容 snake_case 与旧 camelCase 字段（`deviceId` / `encrypted` / 可选 `sessionId`，加密记录剥离 session）。仅 session 记录参与「当前可见会话消费」；设备/加密记录发布通用可读横幅，`userInfo` 携带 `sessionId` / `deviceId` / `encrypted`，thread id 为 session 或 device。
   - 后台进入时 `NotificationService` 记录切换时刻与仍在屏幕上的会话；后台处理投影时，该会话在切换时刻（+1 s 时钟偏差）之前创建的记录直接消费而不补横幅，切换之后的新动态仍正常提醒。
   - 前台 `willPresent`：当前可见会话永不横幅；其他会话、加密设备与设备记录仅在「前台通知」开启时展示。后台展示由系统决定。
   - **已知限制**：v1 投影没有服务端已读状态（只是约 10 分钟的最近窗口），跨设备已读不会提前撤回本机已展示的横幅；横幅会在记录老化出投影（约 10 分钟 TTL）、本机消费该会话或用户手动清除时移除。
4. **点击通知深链路由**：
   - `PushNotificationDestination.parse` 同时解析 APNs `afield.*` 与 JPush `afield_*` 结构，加密设备强制剥离 `session_id`；`route` 决策：普通设备且有非空 session → 会话；加密设备或缺 session → 设备页。
   - `NotificationService.didReceive` 同时处理远端 payload 与本地 `userInfo`：会话 → `openSessionNotification`，设备/加密 → `openDeviceNotification`；`AppState` 对两者做冷启动缓冲（`notificationTarget` + `NotificationLaunchBuffer`），`ChatShellView.loadPanes` 与 `syncPanesFromSelection` 分别应用会话与设备目标（设备目标调用 `panes.openDevice`）。热启动时 `AppState` 额外递增 `notificationNavigationRequest`，`ChatShellView` 据此应用一次 tap 缓冲并切回 Chat tab，因此即使 `chatSelection` 已是同一设备（或当前在别的 tab）也能可靠打开设备/加密通知目标；设备分支同样在目标已选中但不在 Chat tab 时调用 `requestChat()`。
   - 加密设备通知严格无正文，点击进入设备页后由本地加密隧道拉取真实快照与待审批交互。

**明确未做（本轮范围外）**：
- **`NotificationServiceExtension/` 与 `LiveActivityExtension/` 目录仅保留源码/plist 资产，不是 Xcode target**（当前工程只有单一 `Afield` App target）；本轮不新增扩展 target，也不删除这些资产。`scripts/preflight-release.sh` 已改为按真实工程校验（App `Info.plist`、`Afield.entitlements`、`Afield/Resources/PrivacyInfo.xcprivacy`、单 target 版本一致性），不再要求休眠扩展目录。
- 真机 APNs / JPush 送达与云端推送凭据配置（APNs .p8、JPush AppKey/MasterSecret、极光控制台上传 APNs 密钥）尚未端到端验证；JPush SDK 链接/编译由 CI/出包构建验证。

### 5.5 附件、文件预览与云盘联动

- **发送附件分流**（与 [client-experience-proposal.md §3.2](file:///Users/t4wefan/code/github/Afield/docs/v1/client-experience-proposal.md#L120-L131) 一致）：
  - ≤ 8 MiB：经设备隧道调 `afield.v1.Device/save_attachment({ session_id, name, mime, data_base64 })` 直接落到工作设备项目目录的 `.afield/attachments/<session_id>/`；
  - \> 8 MiB（最高按云盘配额）：原生向 `server-v1` 申请预签名直传地址 → `URLSession` 直传到 `/Transfers/` → 经隧道调 `afield.v1.Device/fetch_drive_file` 让设备拉取；若目标为**加密设备**，原生先用 `CryptoKit` 生成一次性 256-bit `file_key` 加密文件后再上传云盘，仅经 `Noise_IK` 隧道将 `file_key` 传给设备解密。
- **预览与下载**：
  - 文本、代码、Markdown、图片、Git Diff：在辅助 Sheet WebView 内渲染（≤ 8 MiB 经隧道 `read_file`，> 8 MiB 经云盘临时中转）；
  - PDF、Office 及其他二进制文件：下载到 App 临时沙箱缓存后调用原生 `QLPreviewController`（QuickLook），支持系统导出/分享。

### 5.6 生命周期、离线缓存与 `WKWebView` 韧性

1. **前后台切换**：退后台给予 10 秒短缓冲后主动取消活跃的 `watch` / `attach` 流以省电（**绝不发送 `interrupt`**，远端 Agent 继续执行）；进入后台时记录切换时刻与屏幕上会话并开启通知长轮询/保活，回到前台监听 `scenePhase` 与 `NWPathMonitor`，自动重连控制面与隧道并重订当前视图（AAP 首帧即完整快照，天然无丢帧对齐），同时刷新通知授权并在通知开启时重新同步远端推送注册（通知关闭时按需补注销）。注意通知投影没有服务端已读状态：跨设备已读不会提前撤回本机已展示横幅，详见 §5.4 已知限制。
2. **离线只读缓存（`LocalCache`）**：
   - 磁盘原子写入 + `NSFileProtectionCompleteUntilFirstUserAuthentication` + `isExcludedFromBackup = true`；
   - 缓存设备列表、每台设备的项目与会话摘要列表、以及最近打开的 N 个会话的原始 AAP 快照（带容量上限与设置页一键清空）；
   - 设备离线或手机断网时，左侧栏秒开，打开已缓存对话向 WebView 发送 `aap.cached` 显示只读横幅，禁用发送与审批。
3. **WebContent 崩溃自愈**：监听 `webViewWebContentProcessDidTerminate(_:)`，被 iOS Jetsam 回收后自动重建加载当前路由并由原生 `AfieldClientCore` 立刻重推最新状态，用户几乎无感。

---

## 6. 目录结构与旧分支资产复用计划

新建独立目录 `ios-v1/`：

```text
ios-v1/
├── Afield.xcodeproj/          # Xcode 工程（PBXFileSystemSynchronizedRootGroup，免维护文件列表）
├── Packages/
│   └── AfieldClientCore/                  # 纯 Swift 6 核心包（swift test 独立覆盖）
│       ├── Package.swift              # 依赖 Vendor/meshcall-swift
│       ├── Sources/AfieldClientCore/
│       │   ├── Generated/             # [新] meshcall generate --language swift 生成物（禁止手改）
│       │   ├── Auth/                  # [重写] ControlHTTPClient / OIDC / 单飞 Refresh
│       │   ├── AAP/                   # [新] AAP v0.1 客户端与轻量元数据模型
│       │   ├── Mesh/                  # [重写] ControlPlaneClient / DeviceTunnelPool / SessionMerge
│       │   ├── Security/              # [复用+重写] SecretStore(复用) / TrustStore / SAS Pairing(重写)
│       │   ├── Push/                  # [新] PushCoordinator + PushNotifications 模型（APNs 直连 / JPush 路由）
│       │   ├── Cache/                 # [复用+升级] LocalCache（存原始 AAP 快照）
│       │   └── Bridge/                # [新] afield.native/3 协议编解码、合批与安全白名单路由
│       └── Tests/AfieldClientCoreTests/   # 单测 + SAS 跨语言向量 + Live 联调测试
├── Afield/                    # App 宿主（SwiftUI + UIKit）
│   ├── App/                           # AfieldApp / AppModel / DebugLaunch(复用) / DeepLink
│   ├── Shell/                         # ShellViewController(迁移自 v1poc/ios 卡片侧滑) / SidebarView / EmbeddedWebPageViewController(通用顶栏+WebView页)
│   ├── Conversation/                  # ConversationViewController(迁移自 v1poc/ios) / ApprovalDock / Composer / ConversationPanelSheet
│   ├── Terminal/                      # TerminalExtraKeysBar
│   ├── Views/                         # SignInView / SASPairingView / NewConversationSheet / SettingsView
│   ├── Web/                           # WebViewPool / StaticBundleSchemeHandler / NativeWebBridgeHost
│   ├── Design/                        # AppTheme / AfieldTokens / AppGlassButton / AppSymbol(迁移自 v1poc/ios)
│   ├── Resources/                     # Assets.xcassets(复用 Agent SVG & 图标) / Localizable.xcstrings / WebBundle(构建产物,不提交)
│   └── Notifications/                 # AppDelegate 推送回调桥接 + PushRegistrationController + NotificationService + JPushAdapter
├── UITests/                           # 继承 v1poc/ios 的手势压测与关键路径 UI 测试
└── scripts/
    ├── bootstrap.sh                   # [复用] 链接 ../meshcall/meshcall-swift → Vendor/meshcall-swift
    ├── sync-contracts.sh              # [新] 从 connector-v1 & server-v1 契约生成 Swift 客户端
    └── build-web-bundle.sh            # [新] 拷入 web-v1 移动端静态包到 App Bundle
```

---

## 7. 分阶段落地路线图（5 个可实测里程碑）

| 阶段 | 核心交付 | 必须通过的真实闭环验证 |
| --- | --- | --- |
| **M0：底座与契约打通** | `ios-v1/` 工程骨架、`meshcall-swift v0.5.1` 接入、`sync-contracts.sh`、`server-v1` 补 `GET /push/config`、`AfieldClientCore`（Auth/OIDC + Control + Tunnel + AAP + Commit-Reveal SAS + LocalCache） | `swift test` 全绿（含 SAS 跨语言向量）；针对本地真实 `server-v1` + `connector-v1` 跑通 Live 集成测试（登录 → 列表 → SAS 配对 → `Noise_IK` 发消息收流） |
| **M1：核心对话与原生壳闭环** | `web-v1` 新增 `AFIELD_MOBILE_EMBED=1` 嵌入模式与 `NativeBridgeTransport`；`afield.native/3` 双向桥接；原生 `ShellViewController` 左滑抽屉 + 顶栏 + Composer + ApprovalDock + SAS 配对页 + 新建对话 Sheet | iOS 模拟器连真实本地 v1 栈：登录 → 侧栏选设备/项目/对话 → 真实流式对话 → 原生审批通过 → 加密设备 SAS 核对码配对拿绿锁 |
| **M2：右侧栏、设备页、终端与附件** | 双常驻 `WKWebView` 池（主视图 + 辅助 Sheet）；设备详情页（Agent 开关/设置/日志/预览）与右侧栏（文件树/预览/Git Diff/xterm 终端 + 原生扩展键栏）；≤8 MiB & >8 MiB 云盘附件 + QuickLook + `SFSafariViewController` 端口预览 | 实测打开设备页启停 Agent、看日志、开预览、在对话里弹右侧栏看 Diff 与敲终端命令、从相册/文件上传大小附件并被 Agent 真实读取 |
| **M3：云盘集成、推送收口与离线韧性** | 云盘页（WebView + 原生上传下载）；APNs 直连 + JPush iOS + 本地通知投影兜底与深链跳转已在 M1 完成（JPush 真机送达待凭据验证）；离线只读缓存、前后台重连、Jetsam 自动恢复 | 实测真机收到审批推送（普通与加密设备各测）点击直达会话；断网切离线读缓存再恢复在线无缝同步；模拟内存警告自动恢复 |
| **M4：视觉精修、双语与 TestFlight** | 逐屏对照 `web-v1` 校准亮暗色板、Liquid Glass 层次、iPad 分栏布局；中英 `Localizable.xcstrings` 100% 补齐；继承 `v1poc/ios` 手势压测；App 图标与 TestFlight 签名打包 | 亮/暗/大字号/减弱透明度多态截图核验、iPhone + iPad 双端真机手势压测、TestFlight 安装首开完整走通 |
