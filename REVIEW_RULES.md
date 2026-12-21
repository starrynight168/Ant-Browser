# Ant Browser 项目级代码审查与维护规则

> 适用仓库：`E:\app\Ant-Browser-git`（`origin`: `starrynight168/Ant-Browser`，`upstream`: `black-ant/Ant-Browser`）
> 本规则综合既有文档（`AGENTS.md`、`AI_UPSTREAM_SYNC.md`、`UPSTREAM_PORT_RECORD.md`、`frontend_flutter/analysis_options.yaml`）、通用工程原则与本项目领域不变量制定。

---

## 1. 项目画像与边界

- **仓库模式（混合模式）**：
  - **Go 后端核心（`backend/`）**：**Fork 维护模式**——以 `upstream`（当前基点 v1.9.9 `d4a84df`）为上游，最小侵入定制与按需移植，避免无故重构上游文件布局或重命名既有导出 RPC。
  - **Flutter 前端与原生宿主（`frontend_flutter/lib/`、`cmd/nativehost/`、`internal/`）**：**自研模式**——可按职责清晰、适度合并、清理死代码与旧兼容原则自主整理。
- **目录职责与禁区**：
  - **宿主与进程入口**：`main.go`（Wails 宿主）、`cmd/nativehost/`（Windows 原生宿主）、`internal/`（`lifecycle`、`singleinstance`、`windowsizing`）。
  - **Go 后端**：`backend/`（`App` 导出 RPC、实例/代理/指纹/扩展/书签/备份/快照/更新业务编排）与 `backend/internal/`（底层实现与公共模块：`apppath`、`automation`、`backup`、`browser`、`config`、`database`、`fsutil`、`launchcode`、`logger`、`proxy`、`snapshot`、`tray`）。
  - **Flutter 前端**：`frontend_flutter/lib/`（`app_bridge*.dart` 双宿主桥接、各业务页与弹窗、Prism 公共组件）。
  - **构建与版本配置**：`frontend_flutter/pubspec.yaml`（唯一版本号来源 `major.minor.patch`）、`wails.json`、`bat/`、`.github/workflows/`、`publish/`。
  - **冻结 / 禁改 / 排除区**：
    - 用户本机运行与产物目录：**严禁覆盖、清理或提交** `config.yaml`（保留用户未提交修改）、`build/`、`data/`、`chrome/`、`bin/`、`frontend_flutter/build/`、`frontend_flutter/windows/`、`frontend_flutter/web/`。
    - 内部 UI 包测试与生成物：`frontend_flutter/packages/prism_ui/test/**`（已由 `analysis_options.yaml` 排除）。
    - **有意跳过项（不得擅自恢复或重做）**：旧 React 前端与 React/Flutter 一次性对照；上游预览更新通道、最近两个新版本下拉与红点重构；按 tag 覆写 `wails.json` 及上游 changelog。
- **推荐查询与检查方式**：
  - 代码搜索与只读分析：优先使用 `fastsh`（`rg`、`fd`、`outline`、`slice`）批量查询。
  - 工具链路径：Go `E:/app/.toolchains/go/bin/go.exe`；Flutter `E:/app/.toolchains/flutter/flutter/bin/flutter.bat`（若已在 `PATH` 中可直接调用 `go` / `flutter`）。

---

## 2. 三层全覆盖与双轨道审查机制

执行具体审查或维护任务前，**先从本规则提炼 6–8 条「本次任务专属守则」**，再按 **「目录/模块 → 源码文件（`.go`/`.dart`）→ 函数/类」** 三层自顶向下覆盖（目录查职责与跨包依赖、文件查导入/合并/残留、函数查状态/分支/资源/复用）。**必须先只读列证据再修改**，每条证据须包含：`文件:行号` + `调用链/不变量依据` + `触发条件` + `实际结果 vs 预期结果`。

**轨道 A 与轨道 B 严格分离，禁止在同一次修改中混改：**

### 轨道 A：逻辑与领域正确性（不顺手重构）
按以下**本项目领域不变量**逐文件、逐函数核查逻辑错误、静默失败、崩溃、竞态、资源泄漏与安全边界：
1. **双代理连接栈隔离**：`xray`（Xray + sing-box 组合栈）与 `mihomo`（独立栈）在实例启动、测速、真实连通性、IP 健康、预热、代理下载中必须严格按当前栈执行，**严禁自动混用**或误判 sing-box 协议；代理失效时绝不静默切直连；代理自愈禁止跨订阅来源按纯名称误绑。
2. **安全与路径边界**：更新包、扩展手动包、备份导入导出路径必须限制在目标数据目录内（防路径穿越，如 `safeUpdatePackagePath`）；开启 SHA256 校验时缺失校验值必须拒绝放行；`nativehost` 本地 HTTP/SSE 仅绑本机且强制 Bearer token 校验。
3. **IPC / 进程生命周期与资源回收**：长生命周期请求（更新下载、插件下载、订阅拉取、页面探测）必须使用 pinned proxy client 并 `defer release()`，防中途被空闲回收或滞留僵尸桥接进程；Chrome 137+ CDP 扩展加载与退出后更新等待脚本（失败回滚 PID、Windows 等待超时退出）不得泄露进程或覆盖运行中文件。
4. **并发状态机与锁边界**：维护锁（`maintenanceMu`）不得包裹阻塞式原生文件/目录选择框；并发下载防重复写同一 `.part`（`updateDownloading`）；启动就绪（`startupReady`）与粘性事件清理须保持有序一致。
5. **双宿主与前后端契约一致**：Windows（`cmd/nativehost` + Flutter Desktop）与 Linux/macOS（Wails v2 + Flutter Web）两条路径的 `RuntimeHost` 对话框、RPC 方法名、入参/JSON 字段、状态枚举（如指纹能力表 `unsupported_measured`/`unsupported_documented`/`unsupported_policy`/`unknown`）必须严格对齐；默认更新仓库保持 `starrynight168/Ant-Browser`（仅迁移旧默认值 `black-ant/Ant-Browser`）。
6. **独立验证原则**：能编译、单测通过不足以证明正确；关键链路须经真实构造输入或真机端到端验证。

### 轨道 B：工程整洁与结构收敛（逐目录、逐文件、逐函数核查实际调用关系）
1. **职责归属与适度合并**：自研区（`frontend_flutter/lib/`、`cmd/nativehost/`、`internal/`）按功能归属组织，同职责、同依赖的小文件适度合并；Fork 后端区保持与上游结构兼容，不做无收益拆分/重命名。
2. **冗余与残留**：删除无调用方死代码、废弃脚本/配置、无用导入、失效文档引用与临时产物。
3. **合理复用**：多模块真正复用的逻辑（≥2 处）收敛到 `backend/internal/*` 或 `frontend_flutter/lib/prism_widgets.dart` 等公共模块，保持单一实现。
4. **旧兼容与过度防御**：移除已废弃历史兼容层（允许例外除外）；不为极低概率假设堆砌 `try/except`、冗余锁、重复校验或破坏旧数据兼容的新持久化字段；入口或最终边界已有兜底时不在中间链路重复校验。
5. **依赖单向**：保持 `cmd/nativehost` / `main.go` → `backend` → `backend/internal/*` 单向依赖，杜绝循环依赖与跨层反向引用。

---

## 3. 多进程并行审查规范

- **何时开启**：全仓审查、上游大版本同步，或同时排查多业务域/多维度风险时，按**互不重叠的目录或业务域**拆分并行只读子进程（如：① 宿主与 RPC 桥接 `main.go`+`cmd/nativehost`+`internal`；② 实例/指纹/扩展/书签；③ 代理连接栈/池/虚拟组/测速；④ 备份/快照/更新/自动化；⑤ Flutter 页面与契约），确保写审分离、每个文件归属唯一、无遗漏无重叠。
- **汇总纪律**：主进程统一去重、核验真伪与冲突，仅采纳有直接代码证据的 P0/P1；**禁止多进程同时修改同一文件**；最多跑 1–2 轮交叉核验即收敛。

---

## 4. 三道验证门禁与 Git 规范

每批改动必须依次通过以下门禁，**红灯禁止叠加下一批改动**：

1. **静态检查门禁（本地）**：
   - Go：`E:/app/.toolchains/go/bin/go.exe vet ./backend/... ./cmd/... ./internal/...`
   - Flutter（`cwd: frontend_flutter`）：`E:/app/.toolchains/flutter/flutter/bin/flutter.bat analyze`
   - 空白与补丁格式：`git diff --check -- backend/ cmd/ internal/ frontend_flutter/`
2. **冒烟与回归测试门禁**：
   - **本地单元测试**：`E:/app/.toolchains/go/bin/go.exe test -count=1 ./backend/... ./cmd/... ./internal/...`
   - **本地最小构建冒烟（Windows）**：`E:/app/.toolchains/go/bin/go.exe build -o NUL ./cmd/nativehost`（或全量调试构建 `powershell -NoProfile -ExecutionPolicy Bypass -File bat/build-native.ps1 -Mode debug`）
   - **远程 CI 门禁（Linux/macOS/Windows 打包）**：由 `.github/workflows/publish-*.yml` 覆盖（推送或手动触发）。
   - **回归纪律**：能自动复现的 P0/P1 修复同步补 1 条直击根因的最小回归测试；同一核心链路连续多轮出 Bug 时，停止静态找茬，优先补齐该链路关键流程测试。
3. **独立结果验证（真机端到端）**：
   - 运行 `build\native\debug\ant-chrome.exe`（或 `start-dev.ps1`），按改动范围实测关键交互与真实行为（实例启动/CDP 扩展、代理栈测速与切换、书签保存与离开拦截、指纹能力提示、更新检查与定位），不只以“启动成功”作结。
- **Git 分批提交与收尾**：
  - 每次大改动或累计 5–8 个文件且三道门禁全绿即做一次语义清晰提交；推送前确认目标分支为 `origin/main` 且已获用户同意。
  - 收尾清理本次产生的临时二进制/脚本/日志（如根目录误生成的 `nativehost.exe`），确认不误提交 `config.yaml`、`build/`、`data/` 等本机配置与产物，保持 `git status` 仅余用户既有本地文件。

---

## 5. 缺陷分级与硬停手线

- **P0 / P1（必修，须有代码证据）**：
  - **P0**：编译/静态检查/冒烟失败、必现崩溃、数据损坏或丢失、核心链路完全失效（实例无法启动、代理栈失效、退出更新不安装）。
  - **P1**：合理切换配置后出错、违反领域不变量（跨栈混用、跨订阅误绑、路径穿越、SHA256 漏检、状态未回滚）、前后端 RPC/JSON/枚举不匹配导致功能静默失效、明确可达的竞态/资源泄漏。
- **P2（默认忽略，只记录不改）**：纯静态推测的极端边界、未复现猜测、个人风格偏好——不为此堆砌防御代码和边界测试。（仅在轨道 B 明确获准时，清理确凿的死代码与废弃旧兼容。）
- **硬停手标准**：三道门禁全绿 + P0/P1 清零 + 工作区干净，即**冻结基线并结束本轮审查**，不再无限全仓找茬。

---

## 规则来源说明

- **继承自既有文档**（`AGENTS.md`、`AI_UPSTREAM_SYNC.md`、`UPSTREAM_PORT_RECORD.md`、`frontend_flutter/analysis_options.yaml`）：
  - Fork/上游边界（`upstream` 基点 `d4a84df`）、默认更新仓库 `starrynight168/Ant-Browser`、版本来源 `frontend_flutter/pubspec.yaml`；
  - 双宿主架构（Windows `cmd/nativehost` + Flutter Desktop / Linux & macOS Wails + Flutter Web）与 `RuntimeHost` 抽象；
  - 双代理连接栈隔离规则（`xray`+`sing-box` vs `mihomo`）；
  - 有意跳过项（旧 React、预览更新通道与红点重构、tag 覆写 `wails.json`）、本地 `config.yaml` / `build/` 保护、`analysis_options.yaml` 排除项。
- **按本项目用途补充归纳**：
  - 混合仓库模式划分（Go 后端 Fork 维护 + Flutter/nativehost 自研）；
  - 5 条系统/桌面应用领域不变量（含路径安全、pinned proxy 桥接引用计数、维护锁不包文件框、并发下载锁与 PID 回滚、前后端枚举对齐）；
  - 本地工具链具体门禁命令（`go vet` / `go test -count=1` / `flutter analyze` / `bat/build-native.ps1 -Mode debug`）与多进程按业务域并行划分方案。
