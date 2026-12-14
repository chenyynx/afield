# Afield 文档

> 仓库入口与规则见 [README](../README.md)、[AGENTS.md](../AGENTS.md)、[CONTRIBUTING.md](../CONTRIBUTING.md)。
> 当前产品版本 0.1.0；命名空间 `afield.v1.*` / `aap.v1.*`。

## 当前架构（v1）

| 文档 | 内容 |
| --- | --- |
| [next-architecture-proposal.md](v1/next-architecture-proposal.md) | 全景架构：Local-First、MeshCall 隧道、控制面边界、安全模型、数据与协议 |
| [ios-v1-architecture.md](v1/ios-v1-architecture.md) | iOS 原生壳、AfieldClientCore、桥接与构建 |
| [android-v1-architecture.md](v1/android-v1-architecture.md) | Android v1 客户端架构 |
| [mobile-bridge-v1.md](v1/mobile-bridge-v1.md) | 移动端 WebView 桥（`afield.native/3`） |
| [assistant-and-files-proposal.md](v1/assistant-and-files-proposal.md) | 助手与云盘文件系统 |
| [client-experience-proposal.md](v1/client-experience-proposal.md) | 客户端体验设计 |
| [terminal-proposal.md](v1/terminal-proposal.md) | 终端 |
| [desktop-install.md](v1/desktop-install.md) | Desktop 安装与发现记录 |
| [release-cicd.md](v1/release-cicd.md) | 发布与 CI/CD |

## 组件文档

| 组件 | 文档 |
| --- | --- |
| Connector | [connector-v1/README.md](../connector-v1/README.md) |
| 控制面 Server | [server-v1/README.md](../server-v1/README.md) |
| Web 工作台 | [web-v1/README.md](../web-v1/README.md) |
| iOS | [ios-v1/README.md](../ios-v1/README.md) |
| Desktop | [desktop-v1/README.md](../desktop-v1/README.md) |
| Android | [android-v1/README.md](../android-v1/README.md) |
| 部署 | [docker/README.md](../docker/README.md) |
| 协议包 | [vendor/aap/README.md](../vendor/aap/README.md) |
| iOS AAP fixtures | [ios-v1/Fixtures/AAP/README.md](../ios-v1/Fixtures/AAP/README.md) |

## 版本与变更

- [CHANGELOG.md](../CHANGELOG.md)
- [changelog/0.1.0/changelog.md](../changelog/0.1.0/changelog.md)

## 注意

`docs/` 下其余未在上表列出的文件来自上游 v2 时期的旧文档（例如 `development.md`、`api/`、`runtime-protocol/`、`migrations/`），描述的是已移除的 v2 结构，**不是当前 Afield v1 的权威说明**；与当前代码冲突时，以 [AGENTS.md](../AGENTS.md)、组件 README 和 `docs/v1/` 为准。
