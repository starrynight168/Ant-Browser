# Ant Browser：迁移与上游同步说明

## 维护约定

`v1.9.7` 的 React UI 与当前 Flutter UI 对照属于一次性迁移审查，基准为 `v1.9.7`（`e7232f7`）。迁移审查已经完成。后续 AI 不要重复制作 React/Flutter 功能差异清单，也不要把旧 React 页面恢复进来；常规维护以同步 `upstream` 新提交为主。

如果上游提交涉及 Go 后端、数据库、代理内核、更新链路、API 或事件，再针对该提交审查并移植所需变更。上游前端的 React 实现不是当前 UI 的来源；需要对应能力时，将业务行为接入 Flutter 页面和现有 RPC，不复制旧 UI。

## 当前架构

- `upstream`：原作者 `black-ant/Ant-Browser`；`origin`：fork `starrynight168/Ant-Browser`。
- Go 后端共享业务能力、数据库和代理/浏览器管理。
- Windows 使用 `cmd/nativehost` 启动后端和 Flutter 桌面 UI，通过本地随机端口、Bearer token、RPC 与 SSE 通信。
- Linux/macOS 使用 Wails v2 宿主承载 Flutter Web UI；Wails 前端目录为 `frontend_flutter`。不要将 Wails 前端改回旧 React 目录。
- 桌面文件/目录/消息对话框经 `RuntimeHost` 抽象接入；修改宿主时保持 Wails 与 nativehost 两条路径可用。

## 一次性迁移审查记录

2026-11-29 对比 `v1.9.7` 与 `main`（`e873ef8`）：

- 旧版 222 个公开后端 `App` 方法均保留；当时当前版共 224 个，新增 `HandleWindowCloseRequest`、`SetUpdateAutoCheck`。
- Flutter 的直接 RPC 调用和固定枚举产生的动态调用均能映射到 Go 方法；未发现因 RPC 名称或事件桥接导致的旧后端功能遗漏。
- 实例、代理、指纹、内核、扩展、备份、自动化等后端能力未发现确认的功能删减。
- 已发布版本检查发现的后端/发布问题在本次代码变更中修复：Wails 平台版本注入、旧默认更新仓库迁移及平台构建版本回退来源。
- 以上是静态代码审查记录，不表示每个操作和平台都经过实机端到端验收。
- 已发布的 `v1.9.8` 安装包不会随源代码修复自动变化；修复要对用户生效，仍需用新代码重建并替换/重新发布对应附件。

## 上游同步步骤

1. 获取 `upstream` 更新，审查从上次同步提交到新上游提交的 Go、配置、数据库迁移、脚本和发布流程差异。
2. 只移植仍适用于 fork 的后端修复和功能。保留 Flutter UI、nativehost/RPC 架构和 fork 的更新仓库配置；不要直接覆盖这些本地定制。
3. 如新增或变更 Go 导出方法，确认 Flutter RPC 调用、参数 JSON 形状和错误返回；如新增或变更事件，确认宿主转发和 Flutter 订阅。
4. 检查上游数据库 schema/migration 是否需要接入，且不覆盖既有用户数据和本地配置。
5. 维护发布版本时，以 `frontend_flutter/pubspec.yaml` 的 `major.minor.patch` 为版本来源。Windows linker、Linux/macOS Wails linker 和包元数据必须使用同一个解析版本；当前项目基准版本同时记录在 `wails.json` 与 `cmd/nativehost/main.go`。
6. 默认更新仓库为 `starrynight168/Ant-Browser`。配置迁移只将历史默认值 `black-ant/Ant-Browser` 改为 fork 地址；其他自定义仓库值应保留。

## 当前关键维护点

- Wails 二进制通过 `main.appVersion` linker 注入后端运行版本；`wails.json` 保存当前项目版本，供本地构建与打包元数据使用。
- Linux/macOS 构建脚本和独立工作流在未显式传入版本时，从 `frontend_flutter/pubspec.yaml` 读取版本，并把它传入 Wails。
- 配置加载会把历史默认更新仓库迁到 fork。其他非空用户仓库配置不变。
- 审查或构建前先看 `git status`；保留用户已有的 `config.yaml`、`build/` 产物和其他未提交文件。
