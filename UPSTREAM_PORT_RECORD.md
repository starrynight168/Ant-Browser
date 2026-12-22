# Ant Browser 上游移植记录

更新日期：2026-12-21

上游：[black-ant/Ant-Browser](https://github.com/black-ant/Ant-Browser)

当前核对基点：上游 v1.9.9（`d4a84df`），覆盖自 v1.9.7（`e7232f7`）以来的全部 19 个上游提交。

## 当前代码状态

- 本项目通过 `9f61f55` 合并了上游 v1.9.7（第二父提交为 `e7232f7`）。
- Windows 使用 `cmd/nativehost` + Flutter 桌面界面，Linux/macOS 使用 Wails 宿主 + Flutter Web 界面。上游 React 界面不直接覆盖本项目界面。
- 本项目版本号以 `frontend_flutter/pubspec.yaml` 为准，更新仓库默认为 `starrynight168/Ant-Browser`；维护规范见 [AI_UPSTREAM_SYNC.md](AI_UPSTREAM_SYNC.md)。

## 已完成移植（`e7232f7..d4a84df`）

### 后端移植
- **Chrome 137+ 启动扩展设置页自动清理**（`7db5af7`）：移植 `backend/app_instance_start_extension_cdp.go` 与单测，在通过 CDP `Extensions.loadUnpacked` 加载扩展后自动关闭触发 `onInstalled` 弹出的设置页。
- **扩展商店下载修复与维护锁优化**（`79815ea`）：
  - `backend/internal/browser/extension_manager.go`、`extension_manager_helpers.go`、`extension_manager_test.go`：改用本地内核真实 Chrome 版本请求 CRX（不再写死 `120.0.0.0`，回退 `140.0.0.0`），对 HTTP 204 / 空包返回明确原因且不重试。
  - `backend/app_extension_api.go`、`backend/app_backup_remote_test.go`：保留本项目 `RuntimeHost` 对话框抽象，合入 `lockExtensionMaintenance()` 并将文件/目录选择框移至维护锁之外，避免阻塞其他维护任务。
- **代理桥接固定占用与启动就绪等待**（`79815ea`）：
  - `backend/app.go`、`backend/app_startup.go`：新增 `startupReady` 原子标记，并在 `backend/app_update.go` 提供 `waitForStartupReady()`。
  - `backend/internal/proxy/http_client.go`、`page_probe.go`、`bridge_reclaim_test.go`、`backend/app_proxy_core_download_client.go`、`backend/app_proxy_import.go`：保留本地 `direct://` 修复，合入 `BuildPinnedProxyHTTPClient` 供更新下载、订阅拉取、插件下载和页面探测期间固定占用桥接，防止下载途中被空闲回收。
- **代理引用自愈增强**（`79815ea`）：移植 `backend/app_proxy_reference_heal.go` 与单测，实例绑定被清理后重新导入同名代理可按 `ProxyBindName` 自动恢复绑定并清除失效错误态。
- **更新下载断点续传、定位安装包与 Windows 静默安装修复**（`96dc70d`、`17f70da`、`1f618c4`、`300007c`、`79815ea`）：
  - `backend/app_update_install.go`：保留本地 `safeUpdatePackagePath` 路径校验与 `SetUpdateAutoCheck`，合入 HTTP Range 断点续传（最多重试 8 次）、pinned proxy 下载，以及 `OpenUpdatePackageLocation`（使用 `safeUpdatePackagePath`）和 `app_update_reveal_*.go`。
  - `backend/app_update_launcher_windows.go`、`app_update_launcher_other.go`：修复 Windows 下 `DETACHED_PROCESS` 导致 PowerShell 等待脚本立即退出的问题；接入 NSIS `/S` 静默安装、180s 超时保护、失败自动回退交互安装向导及安装完成后自动重启。

### Flutter 前端适配
- **关于页更新区域**（`frontend_flutter/lib/about_page.dart`）：已下载更新横幅新增「打开位置」按钮（调用 `OpenUpdatePackageLocation`）；检查更新失败时提供「重新检查」按钮。
- **默认书签管理**（`frontend_flutter/lib/bookmarks_page.dart`）：新增未保存修改状态提醒与刷新弃改确认；保存与手动同步后在页面顶部展示同步结果明细（已同步数量、运行中跳过的实例名、同步失败的实例名）。
- **代理导入预览**（`frontend_flutter/lib/proxy_pages.dart`）：新增「覆盖同名代理」开关（默认关闭），按名称覆盖时保留原 `proxyId` 与实例绑定，并防止批量导入生成重复 `proxyId`。
- **图形化指纹设置**（`frontend_flutter/lib/fingerprint_settings_dialog.dart`、`frontend_flutter/lib/main.dart`）：接入 `BrowserProfileFingerprintCapabilityTable`，按当前内核版本实时提示已配置但不支持或未验证的指纹参数及原因。

## 评估后跳过（不移植）

| 上游提交 | 内容 | 跳过原因 |
| --- | --- | --- |
| `c10f64c`、`79815ea`、`d4a84df`（版本/发布流程部分） | 按 tag 覆写 `wails.json`、上游版本号与 changelog | 本项目以 `frontend_flutter/pubspec.yaml` 为版本来源，且已有独立发布工作流 |
| `96dc70d`、`2ad8d8b`、`3a82c05`、`1d108bd`、`5cae73c`、`1cd7993` | 预览更新通道、最近两个新版本下拉、红点逻辑重构 | fork 仅发布正式版，引入双通道与多版本下拉复杂度高、收益低 |
| `2c7cd2d`、`a12571c`、`2dbc1f9` 等 React 样式改动 | 上游 React 页面与样式调整 | 本项目使用 Flutter Prism UI，不恢复旧 React 代码 |

### 迁移缺口修复

- 手动导入排除内置及订阅节点，忽略名称大小写并限制已有节点只匹配一次。订阅导入支持覆盖同名手动节点，保留节点 ID。
- 代理配置变化时清除原内核偏好，避免协议变更后使用不兼容内核。
- 书签加载失败时禁用保存，退出时确认未保存修改，内置书签身份按加载时的值固定。
- 手动导入扩展时锁定导入按钮，防止重复提交。
- 内核推荐通过 Go 获取发布信息与系统架构，外部链接通过宿主桥打开。
- 指纹字段显示对应能力提示，区分实测无效并映射 WebRTC 禁用 UDP 参数。

## 验证记录

- 本次缺口修复已通过 `go test ./backend`、`go test . ./cmd/nativehost`、`flutter analyze --no-pub` 和 `flutter build web --no-pub`。

- `go test ./backend/... ./cmd/...`：全部通过（11 个测试包）。
- `flutter analyze`（`frontend_flutter`）：无错误、无警告（`No issues found!`）。

## 后续同步说明

- 下次同步上游时，直接以 `d4a84df` 为起点检查 `d4a84df..upstream/master` 新增提交。
- 只移植适用于当前架构（Go 后端 + Flutter UI + nativehost/Wails）的改动，保留本地定制与用户未提交配置文件。
