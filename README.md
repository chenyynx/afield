# Afield

Afield 是面向 iOS 的多 Agent 远程工作台。工作设备上运行 Connector，手机、平板与 Web 端通过我们的云接入，查看会话、回复审批与提问、管理文件与终端。Agent 在工作设备上执行任务，云端控制面只负责账号、设备接入、隧道、推送与云盘，不存储对话正文。

## 核心特性

- **多 Agent**：Claude Code、Codex、DeepSeek Harness、Antigravity、WorkBuddy，以及 ACP 长尾 Agent
- **原生 iOS 体验**：SwiftUI 时间线、工具与子代理视图、审批/提问交互、终端与文件预览
- **Local-First**：会话与执行留在工作设备；通过 MeshCall 隧道直连，支持端到端加密（E2EE）与标准模式
- **Afield Agent Protocol（AAP）**：统一会话生命周期、能力位、选择项与快照/幂等更新模型
- **自托管控制面**：账号、设备、隧道签发、推送、云盘、预览与管理后台

## 仓库结构

| 目录 | 内容 |
| --- | --- |
| `ios-v1/Afield/` | Afield iOS App（SwiftUI） |
| `ios-v1/Packages/AfieldClientCore/` | iOS 客户端核心：认证、隧道、AAP 客户端、缓存、安全、推送、共享 |
| `connector-v1/` | 工作设备侧 Connector（Node.js / TypeScript） |
| `server-v1/` | 控制面服务端（Python / FastAPI / PostgreSQL / Redis） |
| `web-v1/` | Web 工作台（内部管理与调试用） |
| `vendor/aap/` | Afield Agent Protocol 与适配器包（源码在 `afield-agent-protocol` 仓库） |
| `contracts/` | 跨端契约与 fixtures |
| `docker/` | 自托管部署配置 |
| `docs/` | 使用与开发文档 |

## 快速开始

```bash
# Connector
cd connector-v1
corepack yarn install
corepack yarn build

# 控制面（PostgreSQL + Redis）
cd server-v1
uv sync
uv run python -m afield_control.main
```

iOS App 使用 Xcode 打开 `ios-v1/Afield.xcodeproj` 构建。

## 许可

Afield 为专有软件，详见 [LICENSE](LICENSE)。第三方组件及其许可证见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
