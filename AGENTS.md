# Afield — Agent 工作指南

本文件写给在本仓库中工作的编码 Agent（Claude Code、Codex 等），只保留做出正确修改所需的事实与硬规则。

## 项目是什么

Afield 是面向 iOS 的多 Agent 远程工作台。工作设备上的 **Connector**（`connector-v1/`）驱动 Claude Code、Codex、DeepSeek Harness、Antigravity、WorkBuddy 及 ACP 长尾 Agent；**控制面**（`server-v1/`）负责账号、设备、隧道签发、推送、云盘与预览，不存储对话正文；**iOS App**（`ios-v1/Afield/`）是原生 SwiftUI 客户端；`web-v1/` 仅作内部管理与调试。

架构要点：Local-First、MeshCall 隧道（标准模式 / E2EE）、**AAP（Afield Agent Protocol）** 快照 + 整项幂等更新、能力位驱动 UI。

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

不维护：`_deprecated/`、`_reference/`、v2 遗留目录（`android/`、`ios/`、`connector/`、`server/`、`web-next/`、`desktop-workbench/`、`desktop-next/`、`dsh-bridge/`、`dsh-bridge-next/`）不参与构建；不要从中导入。`android-v1/`、`desktop-v1/`、`orches-cli/` 不在首发范围（是否保留待定，不要新增依赖它们的功能）。

## 硬规则

### UI（iOS）

- **Views 冻结**：已调教的时间线/页脚/composer/Code 页等不重写，只换数据源；`Views/` 以外新增数据层。
- **不得使用上游 UI**：产品面任何界面（官方壳/WebView 页/web 组件/桌面界面）不得直接使用；新功能页面一律用我们的原生 SwiftUI 与视觉重写。
- **禁止按 Agent 硬编码**：不得出现 `if agent == "claude"` 之类分支；一律读 caps / `AuthMethod` / `Selection` / `AgentDescriptor`。静态显示名与图标用集中表驱动。
- UI 冻结允许的四类改动：数据绑定换源、v3 新功能页面、登录入口/品牌、能力位驱动的显隐/置灰。

### 命名标准化（零 AA 残留）

全仓库不得残留 `afield` / `agents-anywhere` / `Agents Anywhere` 命名（grep 验收白名单仅 `aap` / `AAP`，含义为 **Afield Agent Protocol**）。映射：

| 类别 | 改为 |
| --- | --- |
| 控制面服务名 | `afield.v1.*`（`aa.v3.*` 全部改） |
| 协议服务名/符号 | `aap.v1.*`、`AapClient`/`AapHandler`/`AAP_METHODS` **保持**（AAP = Afield Agent Protocol） |
| 协议包 scope | `@afield/aap`、`@afield/aap-adapter-*` |
| Python 包 | `afield_control`（原 `aa_control`） |
| 环境变量 | `AFIELD_*`（原 `AA_*`） |
| 镜像 / 二进制 | `afield-control`、`afield-web`、`afield-router`、`afield-connector` |
| Swift 包 | `AfieldClientCore` |
| 桥接/URL scheme | `afield.native/3`、`afield-app://`、`afield://` |
| 数据目录 | `~/.afield/...`、`<cwd>/.afield/attachments` |
| bundle id | `com.afield.app`（及 `com.afield.*`） |
| AAP 扩展键 | `afield/pinned`、`afield/sort_key`、`afield/unread`、`afield/archived`、`afield/hidden` 等（原 `aa/*`） |
| 权益键 | `afield.max_devices`、`afield.drive_quota_mb` 等（原 `aa.*`） |
| 契约/fixtures 路径 | `contracts/afield-v1/`、`generated/afield-v1-*.meshcall.json` |
| 工程/目录名 | `ios-v1/Afield/`、`Afield.xcodeproj`、`AfieldApp.swift` |
| 文案/文档/注释 | `Afield` |

### 版本与构建号

- 产品版本 SemVer：开发期 `0.x`（`0.1.0` 起）→ 首发 `1.0.0` → 之后 `1.x.y`。
- 构建号：全局自增纯数字，不带字母前缀；iOS `CFBundleShortVersionString` = 产品版本，`CFBundleVersion` = 构建号。
- 组件同版本同 tag（`vX.Y.Z`）；`UPSTREAM_BASE` 记录上游基线，不混进版本号。

### 提交、分支与 PR

- Conventional Commits：`<type>(<scope>): <祈使句摘要>`；type ∈ `feat fix perf refactor docs test build ci chore revert`；scope ∈ `ios server connector web protocol cloud docs repo deps`。
- 正文写「为什么」（除 docs 外必填，≥20 字符）；不加 `[cc]` 之类前缀；破坏性变更写 `BREAKING CHANGE:`。
- 提交前先确认（遵守团队流程）；一个提交只做一件事；不改写已推送历史、不 force push。
- `main` 受保护，只走 PR + CI；分支 `feat/<topic>` / `fix/<topic>` / `chore/<topic>`；PR squash 合入。
- 上游同步单独提交：`chore(sync): upstream <sha> — <一句话>` 并更新 `UPSTREAM_BASE`。

### 依赖与契约

- **lockfile 进 git**：`yarn.lock`、`uv.lock`、`Package.resolved` 等提交；同步上游后重新生成再提交。
- 生成物不手改：改服务签名后重新生成契约客户端与 `generated/` 快照并一起提交：
  - connector：`corepack yarn contracts:generate` → `contracts:check`
  - server：`uv run python scripts/export_contracts.py` → `--check`
  - iOS：`ios-v1/scripts/sync-contracts.sh` → `--check`
  - Web：`corepack yarn contracts:sync` → `contracts:check`
- 跨端改动先定契约（`contracts/`），再改所有消费端；旧字段先加后删，解码宽容未知字段。

### 许可与对外表述

- 对外（README/官网/App/商店）只讲 Afield，不写血统叙事；不沿用上游名称/logo/商标。
- 合规材料保留：`LICENSE`（Afield 专有）、`NOTICE`、`THIRD_PARTY_NOTICES.md`、`licenses/`；App「设置 → 关于 → 开源许可」展示第三方许可。
- 修改过的上游文件在文件头注明 `Afield modification`（修改说明见提交信息）。
- 不提交密钥、证书、`.env`、构建产物；日志不落密钥与用户内容。

## 上游同步（内部操作事实）

- 本仓库由官方 v3 快照起步；`upstream` remote 指向上游官方仓库，`UPSTREAM_BASE` 记录当前基线 commit 与协议基线。
- 同步步骤：fetch upstream → 合并/快照 → 重跑改名脚本（服务名/包名/AA 残留）→ 重新生成 vendor AAP tgz 与契约 → 重新生成 lockfile → 全组件编译/测试 → 提交 `chore(sync): upstream <sha> — <摘要>`。
- 官方 adapter 更新频繁；AAP 协议仓库同样保留 `upstream` remote，改 scope/文档后重新打包 `vendor/aap/*.tgz`（`scripts/verify-vendor-aap.sh` 校验）。

## 验证命令（headless 通过 ≠ 真机通过，汇报写明未验证项）

- Connector：`cd connector-v1 && corepack yarn check`
- Server：`cd server-v1 && uv run ruff check afield_control tests && uv run pytest -q`（测试库必须是名字含 `test` 的一次性库）
- Web：`cd web-v1 && corepack yarn test && corepack yarn typecheck && corepack yarn contracts:check`
- iOS 核心：`cd ios-v1/Packages/AfieldClientCore && swift test`；iOS App 构建在 Xcode 完成
- 契约一致性：`connector-v1` / `web-v1` / `server-v1` / `ios-v1` 的 `--check` 脚本

## 文档与知识

- 仓库只放产品/开发/合规文档；内部 Bug 库、决策记录、个人偏好不进仓库。
- 注释解释 why，不复述 what；对外文案与代码注释不使用上游名称。
