# Afield — Agent 工作指南

本文件写给在本仓库中工作的编码 Agent（Claude Code、Codex 等），只保留做出正确修改所需的事实与硬规则。

## 项目是什么

Afield 是面向 iOS 的多 Agent 远程工作台。工作设备上的 **Connector**（`connector-v1/`）驱动 Claude Code、Codex、DeepSeek Harness、Antigravity、WorkBuddy 及 ACP 长尾 Agent；**控制面**（`server-v1/`）负责账号、设备、隧道签发、推送、云盘与预览，不存储对话正文；**iOS App**（`ios-v1/Afield/`）是原生 SwiftUI 客户端；`web-v1/` 仅作内部管理与调试。

架构要点：Local-First、MeshCall 隧道（标准模式 / E2EE）、**AAP（Afield Agent Protocol）** 快照 + 整项幂等更新、能力位驱动 UI。

## 当前状态（M1）

- Connector（`connector-v1/`）、控制面（`server-v1/`）、Web（`web-v1/`）、iOS 核心包（`ios-v1/Packages/AfieldClientCore/`）已按 v1 命名与契约跑通。
- iOS App（`ios-v1/Afield/`）目前导入的是我们的 v2 SwiftUI UI 与现有 `V2*` 模型/仓储；**数据层切换到 AfieldClientCore + AAP 的 M1 工作还在进行中**。现有 `V2*` 是 UI/模型层历史命名，不要为此做全仓改名；新代码统一用 AfieldClientCore/AAP。
- `docs/v1/` 是当前架构文档；`docs/` 其余未列在 `docs/README.md` 的文件是上游 v2 旧文档，不是当前权威说明。
- `android-v1/`、`desktop-v1/`、`orches-cli/` 不在首发范围。

## 目录地图

| 目录 | 内容 | 技术栈 / 检查 |
| --- | --- | --- |
| `ios-v1/Afield/` | 我们的 iOS App（UI 冻结区，见下） | Swift 6 / SwiftUI / Xcode |
| `ios-v1/Packages/AfieldClientCore/` | 客户端核心（认证/隧道/AAP/缓存/安全/推送/共享） | `cd ios-v1/Packages/AfieldClientCore && swift test` |
| `connector-v1/` | 工作设备侧 Connector（`afield.v1.*` 服务、AAP `aap.v1.*`） | `cd connector-v1 && corepack yarn check` |
| `server-v1/` | 控制面（`afield_control` 包） | `uv run ruff check afield_control tests && uv run pytest -q`（需 `AFIELD_CONTROL_TEST_DB_URL`、`AFIELD_CONTROL_TEST_REDIS_URL`） |
| `web-v1/` | Web 工作台（内部用） | `cd web-v1 && corepack yarn test && corepack yarn typecheck && corepack yarn contracts:check` |
| `vendor/aap/` | Afield Agent Protocol 与适配器 tgz（源码在 `afield-agent-protocol` 仓库） | 修改流程见 `vendor/aap/README.md` |
| `contracts/` | 跨端契约与 fixtures | JSON Schema / 文档 |
| `docker/` | 自托管部署配置 | Docker Compose |
| `docs/` | 使用与开发文档 | — |

扩展隔离：我们的新 connector 模块只放 `connector-v1/src/afield/`，server 扩展只放 `server-v1/afield_control/afield/`，数据库新表用 `afield_*` 前缀、新增 Alembic 迁移，不改官方表/服务语义。

`android-v1/`、`desktop-v1/`、`orches-cli/` 不在首发范围（是否保留待定，不要新增依赖它们的功能）。

## 硬规则

### UI（iOS）

- **Views 冻结**：已调教的时间线/页脚/composer/Code 页等不重写，只换数据源；`Views/` 以外新增数据层。
- **不得复用第三方客户端界面**：产品面任何界面（外部客户端壳/WebView 页/web 组件/桌面界面）不得直接使用；新功能页面一律用我们的原生 SwiftUI 与视觉重写。
- **禁止按 Agent 硬编码**：不得出现 `if agent == "claude"` 之类分支；一律读 caps / `AuthMethod` / `Selection` / `AgentDescriptor`。静态显示名与图标用集中表驱动。
- UI 冻结允许的四类改动：数据绑定换源、v1 新功能页面、登录入口/品牌、能力位驱动的显隐/置灰。
- **冻结线界定**：冻结的是 Views（视觉与手感），不是数据语义。冻结线以下——`Repositories/`、`Stores/`、`Business/`、`Data/`、`Domain/` 模型，以及合并 / 投影 / 权威快照 / unread / 队列等语义——是我们自己的代码，按 v1 数据层语义自由改写或重写，不为保留 v2 遗留语义而留。
- **验收门槛**：CI 绿 + 云端 E2E 不等于完成。App 层逻辑（dashboard 合并、通知、队列、投影等）要么抽进 Swift 包做单测 / 加 App 测试 target，要么给出可复现的真机或模拟器验证步骤；每个 PR 后跑关键路径再报完成，未验证就写「未验证」。

### 数据层（iOS v1）

- **Afield v1 改名自上游 v3，不是 v2**：`server-v1`←`server-v3`、`connector-v1`←`connector-v3`、`web-v1`←`web-v3`、`ios-v1`←`ios-v3`+v2 Views；`AfieldClientCore` 与 `ios-v3/Packages/AAClientCore` 同源。上游 v3 在 `Agents-Anywhere` 仓库分支 `upstream/feat/ios+be/ios-v3-foundation` / `upstream/feat/v3/next`；`upstream/main` 的 `server/`、`ios/` 是 v2（服务端存内容 + 服务端驱动），**不是参照**。
- **语义以 v3 客户端为规格**：改 `Data/`、`AfieldData`、`Repositories` 改造前先读 v3 对应实现——`web-v3/lib/aap/*`、`lib/mesh/session-merge.ts`、`workbench-provider.tsx`（`refreshSessionsOnce`）、`ios-v3/.../AppModel.swift`、`AAClientCore`。v3 控制面只存 Redis 摘要（never PG, never encrypted）；列表是客户端 per-device merge state（`ok` 替换该设备 slice；`offline`/`timeout`/`error` 保留 stale；`encrypted` 不清；watch snapshot/upsert/delete；全局排序 pinned→updated_at desc→device_id→id）。不要自造「权威集合 / 空读守卫」类语义。

### 命名标准化

全仓库统一使用 Afield 命名（grep 白名单仅 `aap` / `AAP`，含义为 **Afield Agent Protocol**）：

| 类别 | 命名 |
| --- | --- |
| 控制面服务名 | `afield.v1.*` |
| 协议服务名/符号 | `aap.v1.*`、`AapClient`/`AapHandler`/`AAP_METHODS`（AAP = Afield Agent Protocol） |
| 协议包 scope | `@afield/aap`、`@afield/aap-adapter-*` |
| Python 包 | `afield_control` |
| 环境变量 | `AFIELD_*` |
| 镜像 / 二进制 | `afield-control`、`afield-web`、`afield-router`、`afield-connector` |
| Swift 包 | `AfieldClientCore` |
| 桥接/URL scheme | `afield.native/3`、`afield-app://`、`afield://` |
| 数据目录 | `~/.afield/...`、`<cwd>/.afield/attachments` |
| bundle id | `com.afield.app`（及 `com.afield.*`） |
| AAP 扩展键 | `afield/pinned`、`afield/sort_key`、`afield/unread`、`afield/archived`、`afield/hidden` 等 |
| 权益键 | `afield.max_devices`、`afield.drive_quota_mb` 等 |
| 契约/fixtures 路径 | `contracts/afield-v1/`、`generated/afield-v1-*.meshcall.json` |
| 工程/目录名 | `ios-v1/Afield/`、`Afield.xcodeproj`、`AfieldApp.swift` |
| 文案/文档/注释 | `Afield` |

### 版本与构建号

- 产品版本 SemVer：开发期 `0.x`（`0.1.0` 起）→ 首发 `1.0.0` → 之后 `1.x.y`。
- 构建号：全局自增纯数字，不带字母前缀；iOS `CFBundleShortVersionString` = 产品版本，`CFBundleVersion` = 构建号。
- 组件同版本同 tag（`vX.Y.Z`）。

### 提交、分支与 PR

- Conventional Commits：`<type>(<scope>): <祈使句摘要>`；type ∈ `feat fix perf refactor docs test build ci chore revert`；scope ∈ `ios server connector web protocol cloud docs repo deps`。
- 正文写「为什么」（除 docs 外必填，≥20 字符）；不加 `[cc]` 之类前缀；破坏性变更写 `BREAKING CHANGE:`。
- 提交前先确认（遵守团队流程）；一个提交只做一件事；不改写已推送历史、不 force push。
- `main` 受保护，只走 PR + CI；分支 `feat/<topic>` / `fix/<topic>` / `chore/<topic>`；PR squash 合入。

### 依赖与契约

- **lockfile 进 git**：`yarn.lock`、`uv.lock`、`Package.resolved` 等提交。
- 生成物不手改：改服务签名后重新生成契约客户端与 `generated/` 快照并一起提交：
  - connector：`corepack yarn contracts:generate` → `contracts:check`
  - server：`uv run python scripts/export_contracts.py` → `--check`
  - iOS：`ios-v1/scripts/sync-contracts.sh` → `--check`
  - Web：`corepack yarn contracts:sync` → `contracts:check`
- 跨端改动先定契约（`contracts/`），再改所有消费端；旧字段先加后删，解码宽容未知字段。

### 许可与对外表述

- 对外（README/官网/App/商店）只讲 Afield；不使用第三方名称/logo/商标。
- 合规材料保留：`LICENSE`（Afield 专有）、`NOTICE`、`THIRD_PARTY_NOTICES.md`、`licenses/`；App「设置 → 关于 → 开源许可」展示第三方许可。
- 修改过的第三方文件在文件头注明 `Afield modification`（修改说明见提交信息）。
- 不提交密钥、证书、`.env`、构建产物；日志不落密钥与用户内容。

## 验证命令（headless 通过 ≠ 真机通过，汇报写明未验证项）

- Connector：`cd connector-v1 && corepack yarn check`
- Server：`cd server-v1 && uv run ruff check afield_control tests && uv run pytest -q`（测试库必须是名字含 `test` 的一次性库）
- Web：`cd web-v1 && corepack yarn test && corepack yarn typecheck && corepack yarn contracts:check`
- iOS 核心：`cd ios-v1/Packages/AfieldClientCore && swift test`；iOS App 构建在 Xcode 完成
- 契约一致性：`connector-v1` / `web-v1` / `server-v1` / `ios-v1` 的 `--check` 脚本

## 文档与知识

- 仓库只放产品/开发/合规文档；内部 Bug 库、决策记录、个人偏好不进仓库。
- 注释解释 why，不复述 what；对外文案与代码注释不使用第三方产品名称。
