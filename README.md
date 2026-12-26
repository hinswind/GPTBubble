# GPTBubble · Codex 页面额度条

**继续用原来的 Codex 图标或 Windows 登录自启动。** GPTBubble 在后台识别商店版 ChatGPT（Codex）的一次普通冷启动，请求新进程正常退出，确认结束后带本机调试参数重开一次。窗口可能短暂闪现。无需改动原快捷方式、Codex 自启动项或客户端文件。

- 日常启动使用 6 秒的接管期限。首次登录时，如果助手和 Codex 都在登录后 90 秒内启动，首个普通实例最多可等待 45 秒。Codex 比助手先启动或启动超过 6 秒时，必须确认期间没有用户输入。保护已在工作的会话和带文件或链接的启动。
- 原图标、自启动和增强重开共用商店应用 ID。重开前连续检查主进程和托盘。若其他启动已接手，助手会让位。仅对确认刚启动、没有交互的重复实例请求正常退出，不强制结束 Codex。
- 助手会检查 Codex 自有的托盘图标。连续两次确认图标缺失且只有一个匹配的主进程时，通知该实例重新登记图标，保留窗口和会话。
- 商店更新自动重启后也优先尝试内嵌。仅限助手运行期间新启动、6 秒内未发生输入且窗口和托盘已就绪的更新实例。正常退出后用原应用 ID 重开一次，不重放更新参数，窗口可能短暂闪现。
- 普通启动或更新重启无法接管时，使用独立的 Bubble 浮层，紧贴同一窗口的标题栏居中显示。内嵌模式等待标题栏满 5 秒仍不可用时，先显示 Bubble。标题栏和额度数据就绪后，自动关闭 Bubble 并切回内嵌条。不会为了兜底再启动 Codex。右键退出只影响本次打开。
- 仅在可信设备使用。增强版开启随机本机调试端口，同机其他程序也可能访问。右键退出额度条后，完全退出客户端才会关闭端口。

### 额度进度与会话统计

额度条上的细线表示本周期剩余时间占比。色条越过细线时，剩余额度高于均匀使用的参考值。悬停可查看具体比例。双击内嵌条，在“上下文压缩”一行展开本会话每次压缩前后的占比、释放量和最近一次压缩后的净变化。

原生内嵌条右侧的圆环显示当前会话的上下文占用。双击额度条或圆环可看累计 Token、缓存命中率、会话和本轮的预估点数与 API 等价值。仅在本地会话标识与记录匹配时显示，单独的 Bubble 浮层保持账户额度显示。计价口径见[使用手册](./使用手册.md#会话统计)。

## 启动

Windows x64 版的启动监视、页面连接、用量刷新和原生 Bubble 共用一个 `GPTBubble.exe`。原生助手复用 Codex 桌面端的用量查询，无需额外常驻 PowerShell、Node 或额度服务。桌面接口不可用或缺少重置次数到期日时，助手会短暂调用已登录的 Codex CLI，读取后退出。临时查询禁用插件和应用同步，不改用户配置。安装及兼容脚本使用 PowerShell 7，npm 安装的 CLI 需要 Node.js。

已有新版 GPTBubble 计划任务时无需再运行其他入口。首次安装可在固定目录运行 `Install.cmd`。只想手动启动后台监视时可双击 `start-overlay.cmd`。如希望直接冷启动增强版，保留了 [Open-Codex.vbs](./Open-Codex.vbs)，该入口不需要先启动普通实例。

启动结果见 `%LOCALAPPDATA%\GPTBubble\GPTBubble.log`，最近一次页面挂载状态见同目录的 `page-status.txt`。安装、退出和故障排查见[使用手册](./使用手册.md)。

### 从源码构建

使用稳定版 Rust 的 Windows MSVC 工具链、Visual C++ 构建工具及 Windows SDK。在项目根目录运行以下命令。离线构建使用本机 Cargo 缓存，首次构建且缓存缺失时可先用 `cargo fetch --manifest-path native\Cargo.toml --locked` 获取锁定的依赖。

```powershell
pwsh.exe -NoLogo -NoProfile -File .\Build-Native.ps1
cargo test --manifest-path .\native\Cargo.toml --offline --locked
.\GPTBubble.exe --check | Out-String
```

构建出不同的程序，或者页面脚本比监视器更新时，`Build-Native.ps1` 默认先检查运行环境，再单独重启由当前目录计划任务管理的原生助手。没有更新时保留现有进程。没有运行助手时只生成文件。使用 `-NoRestart` 可以跳过重启，运行中的 EXE 不会被覆盖，新文件保存在 `native\target\release`。启动入口仍为 `Launch-GPTBubble.vbs`，缺少 EXE 时使用原脚本路径。

`--check` 只检查商店组件、CLI、页面脚本、主进程、托盘和本机端口归属。`--watch` 进入后台监视，`--open` 仅用于手动冷启动。`fixture` 是独立的测试构建，禁用商店激活、退出请求、托盘修复和屏幕显示，仅连接指定测试浏览器的空白页。不要将该构建放到启动目录。

在已有 Chrome 和 Playwright 的机器上，可以运行隔离测试。测试用模拟数据验证页面查询、到期日缓存、自动和手动刷新、CLI 回退、Bubble 切换和退出，不访问真实账户。

```powershell
cargo build --manifest-path .\native\Cargo.toml --release --offline --locked --features fixture --target-dir .\native\target\fixture
node.exe .\tests\Test-Native.mjs
```

隔离测试还会交替加载两份本地模拟会话，验证历史用量、模型单价、错误文件头、后台追加和切换时清空旧数据。在测试命令末尾加 `--stress` 可连续手动刷新 24 次，检查是否重复补查，并每四次记录测试助手的句柄数和私有内存。

已配置 Playwright 时，可运行 `node.exe .\tests\page.test.mjs` 验证迟到结果和多输入框冲突。当前环境有 `CODEX_THREAD_ID` 且对应的本地会话已有用量记录时，可执行以下只读检查，它仅报告扫描耗时与估值是否可用。

```powershell
cargo test --manifest-path .\native\Cargo.toml --release --offline --locked session::tests::current_rollout -- --ignored --exact --nocapture
```

已有且仅有一个正在运行的增强版 Codex 时，可单独运行以下只读集成测试。测试从该实例读取两次用量，必要时调用本机 CLI 补查到期日，检查第二次是否复用缓存。只输出来源、耗时及字段是否存在。

```powershell
cargo test --manifest-path .\native\Cargo.toml --release --offline --locked feed::live_desktop_usage -- --ignored --exact --nocapture
```

## 单独重启助手

在项目目录运行以下命令。第一条只检查，第二条让助手正常退出，再经原计划任务启动。无需重新登录 Windows。Codex 已打开时，只有确认原窗口仍能连接且额度组件正在运行才会交接，期间额度条会短暂消失。无法确认身份、找到多个实例或助手未正常退出时会停止操作，不会强制关闭进程。

```powershell
pwsh.exe -NoProfile -File .\Restart-GPTBubble.ps1 -CheckOnly
pwsh.exe -NoProfile -File .\Restart-GPTBubble.ps1
```

## 原地重载额度条

当前窗口已经启用内嵌增强，且助手支持重载时，在项目目录运行以下命令。第一条只检查状态，第二条会重新加载页面组件和用量服务。额度条会短暂消失，Codex 窗口、助手启动器和计划任务保持运行。

```powershell
pwsh.exe -NoProfile -File .\Start-CodexPage.ps1 -Reload -CheckOnly
pwsh.exe -NoProfile -File .\Start-CodexPage.ps1 -Reload
```

普通窗口没有增强接口时，命令会保留现状。启动监视器自身的改动会在下次启动助手时生效。

## 只读检查

```powershell
pwsh.exe -NoLogo -NoProfile -File .\Start-CodexPage.ps1 -Watch -CheckOnly
pwsh.exe -NoLogo -NoProfile -File .\Get-CodexUsage.ps1
```

第一条只检查环境和当前进程，不执行接管。第二条通过本机已登录的 Codex CLI 读取额度。
