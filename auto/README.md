# nvauto — MateBook MX250 开发/测试自动化

本目录把「改代码 → 编译 → 签名 → 安装 → 重建 AuxKC → 重启（U 盘 EFI 默认启动项）→ 自动登录 → 等 NVAccel 无头检查就绪 → Wi-Fi 自愈 → 运行 `mtlprobe` + 采集日志 → 保存结果 → 进入下一轮或调用 Claude 自动迭代」串成无人值守闭环。

前提（本机已具备）：
- 系统自动登录到 `tomheaven` 图形会话；
- 重启时 OpenCore 默认从 U 盘 EFI 启动；
- 运行一次本目录的 root helper 安装脚本（见下）。

说明（2026-12-26）：内部磁盘 EFI 已由用户要求手动替换为 U 盘 EFI 的 OpenCore-Mod 1.0.7 多系统配置（保留 Windows/Deepin 与 EnableForAll=false）；**自动化脚本仍不得修改内部 EFI**，只在 job 明确设置 `JOB_SYNC_USB_EFI=1` 时经受限 helper 同步 USB EFI（`/Volumes/EFI`，先备份 config）。自动化只通过受限 helper 操作：
- `/Library/Extensions/{NVRMLegacy,NVAccel,NVDAStartupWeb,NVDAResmanWeb,NVDAGP100HalWeb,NVDAGM100HalWeb}.kext`
- `/Library/KernelCollections/AuxiliaryKernelExtensions.kc`
- `/Library/GPUBundles/{NVMTLDriver.bundle,nvmtl/,nvmtl-allow.txt}`
- 仅在 job 明确设置 `JOB_SYNC_USB_EFI=1` 时同步 `/Volumes/EFI/EFI/OC/{config.plist,Kexts}`（先备份 config）。

---

## 1. 一次性安装

### 1.1 安装受限 root helper（需要输入一次密码）

```bash
sudo bash ~/sys/Nvidia驱动/auto/install_root_helper.sh
```

它会：
- 安装 `/usr/local/sbin/nvauto-root`（root:wheel 0755，只接受固定子命令，不接受任意 shell）；
- 写入 `/etc/sudoers.d/nvauto`：只允许 `tomheaven` 免密运行 `/usr/local/sbin/nvauto-root *`，并用 `visudo -cf` 校验。

验证（不需要密码）：

```bash
sudo -n /usr/local/sbin/nvauto-root check      # 输出 OK
```

### 1.2 安装开机后 LaunchAgent（用户级，不需要 sudo）

```bash
bash ~/sys/Nvidia驱动/auto/install_launchagent.sh
```

它会安装 `~/Library/LaunchAgents/com.tomheaven.nvauto.plist`、`com.tomheaven.nvauto.status.plist` 与 `com.tomheaven.nvauto.display.plist` 并 `launchctl bootstrap gui/$(id -u)`。每次自动登录后 LaunchAgent 运行 `auto/bin/postboot.sh`；若没有待完成 job（`state/phase` 为空/idle），脚本立即退出。`com.tomheaven.nvauto.display` 常驻运行 `caffeinate -d -i -u`（KeepAlive），在自动化启用期间保持屏幕唤醒：本机空闲约 5 分钟后显示器会自动熄灭（即使 `displaysleep=0`），而唤醒后偶发面板保持黑屏只能强制重启（2026-12-24 07:38 / 13:22，见 TODO §24b）；`postboot.sh` 若发现 caffeinate 未运行会启动同参数的兜底进程，并在结果目录写 `display.txt`（断言/锁屏/显示电源状态）。回归脚本 `scripts/display_guard_test.sh`。

### 1.3 初始化上次 Wi-Fi

`auto/state/last_wifi` 第一行为上次成功连接的 SSID（已初始化为 `YABG`）。每次开机有网络时会尝试用 `networksetup -getairportnetwork` 更新（该查询在本机 AirportItlwm 上可能返回空，此时保留旧值）。可用 `auto/config.env` 覆盖设备/SSID（见 §6）。

---

## 2. 目录结构

```
auto/
  bin/lib.sh                 公共函数、job 默认值、helper 封装
  bin/nvauto                 CLI（submit/run-next/status/pause/resume/disable/results）
  bin/run_preboot.sh         预启动阶段：构建→校验→备份→安装→AuxKC→重启（或直接内联测试）
  bin/postboot.sh            开机后阶段：等待就绪→Wi-Fi 自愈→采集→测试→summary→下一步动作
  root/nvauto-root           受限 root helper 源文件（安装到 /usr/local/sbin/nvauto-root）
  install_root_helper.sh     一次性 root helper + sudoers 安装（需 sudo）
  install_launchagent.sh     安装/重载 LaunchAgent（无需 sudo）
  com.tomheaven.nvauto.plist LaunchAgent 模板
  com.tomheaven.nvauto.status.plist 状态面板刷新 LaunchAgent 模板
  com.tomheaven.nvauto.display.plist 屏幕保持唤醒（caffeinate -d -i -u）LaunchAgent 模板
  bin/status_snapshot.py / status_watch.sh 状态面板快照生成/定时刷新
  disable_auto.sh            取消自动化（保留驱动，移除 LaunchAgent + helper + sudoers）
  restore_system.sh          取消自动化 + 恢复测试前系统状态（移除驱动/恢复原 AuxKC）
  prompts/iterate.md         headless Claude 自动迭代提示词
  jobs/pending/*.job         待执行任务（bash 键值文件）
  jobs/done/*.job            已完成任务副本
  state/                     运行状态（current、phase、pending_reboot、PAUSE、last_wifi、heartbeat、attempts_*）
  results/<job_id>/          每次测试结果（summary.json/md、mtlprobe.txt、nvmtl-probe.log、kernel.log 等）
  staging/                   预启动阶段构建产物（每次 run_preboot 开始时清空重建）
  known-good/                安装前快照（latest/previous：kexts、AuxKC、NVK、插件、allow-list）
  logs/                      LaunchAgent stdout/stderr
```

---

## 3. Job 格式与常用命令

Job 是可直接 `source` 的 bash 键值文件（示例 `auto/jobs/pending/example.job`）：

```bash
JOB_ID="test16"                         # 必须唯一，仅字母数字._-
JOB_MODE="kext"                         # kext | userland | custom（说明用）
JOB_BUILD='bash scripts/build_nvrmlegacy_auto.sh'   # 构建命令，工作目录=~/sys/Nvidia驱动，环境含 ROOT/AUTO/STAGE
JOB_KEXT="NVRMLegacy"                   # 空格分隔，仅允许 NVRMLegacy / NVAccel，从 $STAGE/kexts/<name>.kext 安装
JOB_NVK=0                               # 1 = 从 $STAGE/nvmtl/libvulkan_nouveau.dylib 安装 legacy NVK
JOB_PLUGIN=0                            # 1 = 从 $STAGE/plugin/NVMTLDriver.bundle 安装 Metal 插件
JOB_REBUILD_AUXKC=1                     # 1 = 调用 scripts/rebuild_auxkc.sh
JOB_SYNC_USB_EFI=0                      # 1 = 同步 $STAGE/usb-efi/EFI/OC 到 /Volumes/EFI（需已挂载）
JOB_REBOOT=1                            # 1 = 重启并由 LaunchAgent 测；0 = 不重启直接内联测试
JOB_TEST="mtlprobe"                     # mtlprobe | custom | none
JOB_TEST_CMD=""                         # JOB_TEST=custom 时执行
JOB_PASS_REGEX="RESULT OK"              # 输出匹配此正则则 PASS
JOB_WAIT_NVACCEL=1                      # 1 = 等待 debug.nvaccel_headless=1
JOB_READY_TIMEOUT=120
JOB_ENSURE_WIFI=1                       # 1 = 开机后检查网络并必要时命令重连 Wi-Fi
JOB_WIFI_SSID=""                        # 可选：额外候选 SSID（优先于 preferred 列表）
JOB_ACTION="stop"                       # stop | next | agent
JOB_AGENT_PROMPT="iterate"              # prompts/<name>.md
JOB_MAX_BOOTS=2                         # 同一 job 最多允许的预启动次数（防重启风暴）
JOB_NOTES="..."
```

注意：`run_preboot.sh` 开始时会清空 `auto/staging/`，所以 `JOB_BUILD` 必须自己重新生成它需要的 staging 产物（脚本里用 `$STAGE` 环境变量）。

常用命令：

```bash
NV=~/sys/Nvidia驱动/auto/bin/nvauto

$NV submit <job-file> --run     # 提交并立即开始预启动阶段（可能重启）
$NV submit <job-file>           # 只入队
$NV run-next                    # 启动队列中第一个 job
$NV status                      # 当前状态 / helper 是否就绪 / pending 数
$NV list                        # 待执行 job
$NV results [job_id]            # 最近结果列表或某个 job 的 summary.json
$NV pause / resume              # 暂停/恢复自动动作（PAUSE 文件）
$NV retry                       # 手动清除卡住的 pending_reboot 标记
$NV disable                     # 取消自动化（保留驱动）
```

---

## 4. 一次完整流程

1. **run_preboot.sh**（用户会话）：
   - 检查 `PAUSE`、上轮 `pending_reboot`（上轮若未在开机后完成会被拦下，避免重启风暴）；
   - 记录尝试次数（超过 `JOB_MAX_BOOTS` 停止，防止反复重启）；
   - 清空 staging，执行 `JOB_BUILD`；
   - 校验 staged kext 签名 / NVK x86_64 + legacy marker / 插件 bundle 签名 / USB EFI 目录；
   - `nvauto-root backup-known-good` 保存当前可用安装（kexts、AuxKC、NVK、插件、allow-list；保留 `latest` + `previous`）；
   - 依次 `install-kext` / `install-nvk` / `install-plugin` / `apply-auxkc` / `sync-usb-efi`；
   - 写 `state/current`、`state/current.job`、结果目录 `preboot.txt`、`pending_reboot`；
   - `JOB_REBOOT=1`：同步磁盘后 `shutdown -r now`；`JOB_REBOOT=0`：直接执行 `postboot.sh --inline`。
   - **何时重启**：只有改了 kext / NVK / 插件 / USB EFI，或必须验证重启后的 LaunchAgent 上下文、或上一轮把 RM 状态卡死需要清状态时才设 `JOB_REBOOT=1`；只改探针/测试脚本/文档（没有驱动改动）的测试设 `JOB_REBOOT=0`，不重启直接内联执行。

2. **自动登录后 LaunchAgent 运行 postboot.sh**：
   - 读 `state/phase=post` 与 `state/current.job`（有互斥锁 `state/postboot.lock`）；
   - 等待系统稳定 + `debug.nvaccel_headless=1`（最多 `JOB_READY_TIMEOUT` 秒；boot-args 无 `nvaccel=1` 时只等 5 秒）；
   - **Wi-Fi 自愈**：见 §6；
   - 采集 `meta.txt`、`sysctl-pmset.txt`（含 `debug.nvaccel*` 与 `pmset -g`）、`showloaded.txt`、`ioreg.txt`、`kernel.log`、`userland-nv.log`；
   - 执行测试：默认 `tmp/mtlprobe`，环境 `NVMTL_PROCESS_ENV=1 NVRM_XNU_TRACE=1 NVMTL_LOG_PATH=<结果目录>/nvmtl-probe.log`，输出 `mtlprobe.txt`；通过 `auto/bin/run_timeout.py` 限制 `JOB_TEST_TIMEOUT`（默认 90s），避免旧 387 RM 下 mtlprobe 退出卡在内核时阻塞后续流程（退出码 124）；`JOB_PASS_REGEX` 匹配则 PASS；
   - 生成 `summary.json`（含 `pass`、`test_exit`、`key_kernel_lines` 等）和 `summary.md`；
   - 清 `pending_reboot`、写 `phase=idle`、`last_result`、`heartbeat`；
   - 按 `JOB_ACTION`：`stop` 留机会话；`next` 启动下一 pending job；`agent` 调用 headless Claude。

3. **自动迭代（`JOB_ACTION=agent`）——重启后自动继续 Claude 开发的关键**：
   - 只有 job 明确设置 `JOB_ACTION="agent"` 时，postboot 完成后才会自动启动 headless Claude；`JOB_ACTION="stop"` 会停在那里（例如 `test16` 就是 stop）。
   - 执行入口是 `auto/bin/claude_run.sh -p --dangerously-skip-permissions <prompt>`：
     - LaunchAgent 不加载 `~/.zshrc`，`claude_run.sh` 会只读取 `~/.zshrc` 里的 `export ANTHROPIC_*` / `export CLAUDE_*` 行（或 `auto/claude.env`，权限 600）来恢复当前登录/API 配置，并设置 PATH（包含 `/usr/local/bin/node`、`~/.npm-global/bin`）；
     - 已用干净环境验证：`claude --version` 正常，`-p "Reply..."` 返回 `CLAUDE_AUTH_OK`。
   - 提示词为 `auto/prompts/iterate.md`（附 `CURRENT_JOB_ID`、`RESULT_DIR`、`AUTO_DIR`、`ROOT_DIR`）；agent 读取 `results/<id>/` → 修改源码 → 在 `jobs/pending/` 生成下一轮 job → 调 `bash auto/bin/nvauto submit <job> --run` → 安装/重启 → 开机后 LaunchAgent 再测再调 Claude，形成闭环。
   - 迭代上限：`AUTO_MAX_AGENT_ITERATIONS`（默认 5，可写在 `auto/config.env`）；计数在 `state/agent_iterations`；到达后停止。重置：`bash auto/bin/nvauto reset-agent`。
   - 若 Wi-Fi 不可用，agent 动作会 `touch state/PAUSE` 并停止，避免无网络时盲目调用 Claude。
   - 安全说明：`--dangerously-skip-permissions` 会让无人值守 Claude 直接执行文件编辑和 Bash（包括通过 sudo helper 安装/重启）；仅在开发机自动化时使用，结束时用 `nvauto disable` / `restore_system.sh` 关闭并清理。如不希望跳过权限，可改用 `--permission-mode`/`--allowedTools` 的受限配置（需要另配允许列表）。

---

## 4.5 状态面板（HTML）

实时状态面板：`auto/status_panel.html`（浏览器打开）：

```bash
open ~/sys/Nvidia驱动/auto/status_panel.html
```

- 布局（2026-12-22 重设计）：顶部状态行 + 一行低对比度元信息（helper / Wi-Fi / NVAccel headless / 待重启 / 测试阶段）；首屏 4 张主卡——**当前测试**、**已执行时间**（总耗时/测试阶段/Claude 进程）、**自动化剩余重启**（剩余次数 + 进度条 + 已用轮数）、**后台 Claude**（运行中/空闲）；下一行左侧 **当前问题**（一句话阻塞摘要 + 折叠的 nvk-reason/RM/内核细节）、右侧 **下一步计划**（含待执行 job）；随后三个默认折叠区：**开发目标与完整路线图**（摘要行显示当前阶段与总进度，展开看完整目标 + 8 阶段卡片）、**测试历史**（摘要行显示最近 3 次结果）、**运行详情与日志**（当前 job 说明、Claude 进程详情、待执行队列、AGENT_NOTES.md、LaunchAgent 日志）。折叠状态保存在 localStorage。
- 刷新频率：页面每 **30 秒** 自动刷新一次 `status-data.js`（右上角“立即刷新”可手动重载）；数据由 LaunchAgent `com.tomheaven.nvauto.status` 运行 `auto/bin/status_watch.sh` 每 30 秒调用 `auto/bin/status_snapshot.py` 生成 `auto/status-data.js`（不含 Wi-Fi 密码等敏感信息；wifi.env 不会被面板读取展示）。
- 数据源：`auto/state/*`、`auto/results/*`、`auto/jobs/pending/*`、`auto/roadmap.json`、`ps`（定位 `claude -p --dangerously-skip-permissions` 进程）、`auto/logs/launchagent.out.log`。
- 路线图：`auto/roadmap.json`（可编辑）包含当前开发目标和 6 个优化阶段（`status`: done / in_progress / pending，`detail`/`evidence`；当前 2026-12-26 路线图为 s1–s6，已移出 PowerPoint/HDMI 剩余优化与设置 App/真实应用覆盖），面板顶部展示目标、总进度条、当前阶段与每个阶段状态；当前阶段会附加实时信息（当前 test、自动测试/Claude 状态、最近结果）。无人值守 Claude 的提示词要求每轮同步更新路由图证据与状态。
- 停止/更新面板：可在“立即刷新”前手动运行 `python3 auto/bin/status_snapshot.py`；取消自动化（`auto/disable_auto.sh`）会同时卸载状态 LaunchAgent 并删除其 plist；保留 HTML 文件与 `status-data.js` 最近快照可离线查看。
- 状态判定细节：
  - 测试进行中（`state/phase` 为 `post`/`inline` 且结果目录尚无 `summary.json`）时，“当前问题”显示“测试进行中”而不是误报失败，“下一步计划”显示当前自动测试阶段；历史表中对应 test 显示“进行中”；
  - 当前问题优先级：`nvmtl-probe.log` 的 `nvk-reason:` → 内核日志里 NVAccel/NVRMLegacy 失败行（如 `headless check ... MetalPluginName stays withheld`）→ mtlprobe 的 `FAIL/RESULT FAIL`；`debug.nvaccel_headless=0` 会额外提示；
  - 顶部状态胶囊显示自动化是否暂停、helper、Wi-Fi 上次 SSID、`debug.nvaccel_headless`、待重启 job、测试是否进行中；
  - 当前任务耗时从 `results/<id>/preboot.txt` 的 started 计算；测试阶段耗时单独显示；Claude 进程时间/PID/CPU 来自 `ps`。

---

### 4.6 回归分层与性能基准

`scripts/regression_tiers_test.sh` 把回归套件分成可组合的层级（每步经 `auto/bin/run_timeout.py` 限时，汇总 PASS/FAIL 与耗时并输出 `RESULT OK`/`RESULT FAIL`；步骤汇总 tsv 写到 `tmp/regression_tiers/` 并复制到 `$RES/`）：

| tier | 内容 | 约耗时 |
|---|---|---|
| `fast` | `status_docs` 文档/面板/known-good 一致性 + `core_regression`（会话安全探针/表泄漏）+ `face_detection`（valid=1）+ `msaa_sysmem_fault` | ~1 min |
| `compat` | `metal3_features`（binary archive/dynamic library/visible function）+ `indirect_compute` + `mps_corpus`（42 例） | ~1 min |
| `stress` | `pool_idle` + `pressure_reclaim` + `xproc_reclaim` + `core_stress` + `lifecycle_stress`（并发/异常退出） | ~2–3 min |
| `power` | `powercheck.py` 只读空闲/负载后 GPU 温度（NVAccel TSENS `Temperature(C)`，无需 root）+ PreventSystemSleep/PM 钩子/内核故障快照（不触发 S3） | ~45 s |
| `perf` | `metal_perf_bench --devices 1 --repeat 3 --settle 10` + 断言 8 项 valid=1、median≥27000、elapsed 中位数≤80 s、`gpu_temp_c` 15–95°C、无 fault | ~3–6 min |
| `full` | `power` + `fast` + `compat` + `stress` + `perf`（power 先跑以在负载测试前记录真实空闲温度） | ~8–10 min |

常规每轮：`bash scripts/regression_tiers_test.sh --tier fast` 与 `--tier perf`（或 `--tier full` 做里程碑回归）；双设备里程碑用 `--tier full --devices 1,0`（结论看 repeat3 中位数/方差，不看单次噪声）。`--list` 打印各层命令；`metal_perf_bench.sh` 的每次运行环境快照现在还会记录 NVAccel 发布的 GPU 温度 `gpu_temp_c`（`ioreg` 可读，无需 root）。known-good 回滚仍通过 `sudo -n /usr/local/sbin/nvauto-root rollback-known-good`。

---

## 5. 结果、日志与关键状态

- `results/<id>/summary.json`：最终判定 PASS/FAIL、测试退出码、关键内核行等；
- `results/<id>/mtlprobe.txt` / `nvmtl-probe.log`：Metal 测试输出 / NVMTL 插件+NVK 日志（`NVRM_XNU_TRACE=1` 时含每条 RM escape）；
- `results/<id>/kernel.log`：本轮启动的完整内核日志；`userland-nv.log`：NVMTL/NVRMLegacy/NVAccel/mtlprobe 用户态日志；
- `state/`：`current`、`phase`、`pending_reboot`、`PAUSE`、`last_wifi`、`heartbeat`、`agent_iterations`、`attempts_<id>`；
- `known-good/latest` 与 `known-good/previous`：每次安装前的自动备份（含 `manifest.sha256`）。回滚：
  ```bash
  sudo -n /usr/local/sbin/nvauto-root rollback-known-good
  ```
  回滚后需要重启或至少重新运行测试。

故障处理：
- **build 失败**：不安装、不重启，job 仍在 `jobs/pending/`；
- **上一轮启动未到 postboot**（重启前写了 `pending_reboot`，下次成功开机仍存在）：`run_preboot` 会拒绝继续；先看 `results/<id>/`，再 `nvauto retry` 清除，或回滚 known-good；
- **panic/卡死在登录前**：软件无法自动恢复，需物理重启一次；再次进系统后 LaunchAgent 仍会看到 `pending_reboot` 并进入 `phase=post` 试图处理当前 job（如需停止先 `nvauto pause` / 清标记 / 回滚）；
- **Wi-Fi 重连失败**：测试照常进行；`agent`/需要网络的动作会暂停并 touch `PAUSE`。

---

## 6. WiFi 自动重连（开机后）

macOS 自动加入已知网络（尤其隐藏 SSID `YABG`）有时失败，因此 `postboot.sh` 在测试前执行 `ensure_wifi`：

1. 取 Wi-Fi 设备（`networksetup -listallhardwareports` → 通常 `en0`）；
2. 判断在线：有 `ipconfig getifaddr <dev>`、有默认路由，且能 ping 网关或 `223.5.5.5`；
3. 在线则记录当前 SSID 到 `state/last_wifi`（若 `networksetup -getairportnetwork` 返回可解析值）；
4. 离线时按候选顺序重连：
   - `state/last_wifi`（初始化值 `YABG`）；
   - `JOB_WIFI_SSID`；
   - `networksetup -listpreferredwirelessnetworks <dev>` 前几个（去重，最多 4 个候选）；
5. 密码来源：
   - 优先读取 `auto/wifi.env`（权限 600、仅当前用户可读；`WIFI_SSID` + `WIFI_PASSWORD_B64`）。自动登录后登录钥匙串可能是锁定状态，LaunchAgent 里直接运行 `security find-generic-password -w` 会弹出"需要输入用户名和密码"的系统钥匙串授权框；因此本机把 `YABG` 的 Wi-Fi 密码以 base64 保存在该文件里用于无人值守重连。**开发完成后请删除该文件**：`rm -f ~/sys/Nvidia驱动/auto/wifi.env`；
   - 若 `wifi.env` 不存在或不匹配该 SSID，才回退到 `security find-generic-password -D "AirPort network password" -a "<SSID>" -w`（可能弹钥匙串授权框）；
6. 调用 `networksetup -setairportnetwork <dev> <SSID> [password]`；若用户态返回非 0，则改走受限 root helper `nvauto-root wifi-connect <dev> <SSID> <0600临时密码文件>`（文件位于 staging，读取后删除）；每轮重试前会 `setairportpower off/on` 一次；
7. 成功则更新 `state/last_wifi`；最多 3 轮 × 候选，失败只告警不阻塞本地测试，但 `JOB_ACTION=agent` 会暂停。

手动触发：

```bash
# 查看当前网络
ipconfig getifaddr en0; route -n get default | grep gateway
# 手动命令连接（示例）
pw=$(security find-generic-password -D 'AirPort network password' -a YABG -w)
networksetup -setairportnetwork en0 YABG "$pw"
# 或失败时：
sudo -n /usr/local/sbin/nvauto-root wifi-connect en0 YABG
```

可选 `auto/config.env`（存在则被 `lib.sh` source，可覆盖默认值/常量），例如：

```bash
WIFI_LAST_SSID=YABG       # 若 state/last_wifi 不存在可由 postboot 参考（目前以 state/last_wifi 为准）
AUTO_MAX_AGENT_ITERATIONS=5
```

---

## 7. 取消自动化（软停 / 彻底停）

### 7.1 临时暂停（保留全部安装）

```bash
touch ~/sys/Nvidia驱动/auto/state/PAUSE
# 或：bash ~/sys/Nvidia驱动/auto/bin/nvauto pause
# 恢复：bash ~/sys/Nvidia驱动/auto/bin/nvauto resume
```

`PAUSE` 存在时：LaunchAgent postboot 直接退出；`run_preboot.sh` 拒绝自动开始（除非 `FORCE=1` 手动执行）；agent 不启动。

### 7.2 彻底取消自动化（保留驱动，机器可继续用当前驱动）

```bash
bash ~/sys/Nvidia驱动/auto/disable_auto.sh
```

它会：
1. 创建 `state/PAUSE`；删除 `state/pending_reboot` 与 `state/phase`（防止残留触发）；
2. `launchctl bootout` 并删除 `~/Library/LaunchAgents/com.tomheaven.nvauto{,.status,.display}.plist`（含屏幕保持唤醒的 caffeinate 兜底进程）；
3. 如果 root helper 仍可用，调用 `nvauto-root uninstall-auto` 删除 `/etc/sudoers.d/nvauto` 与 `/usr/local/sbin/nvauto-root`；若 helper 已不可用会提示你手动执行 `sudo rm -f /etc/sudoers.d/nvauto /usr/local/sbin/nvauto-root`；
4. **不删除**驱动的 kext/GPUBundles/AuxKC，也不删除 results/known-good/日志；
5. `auto/wifi.env` 含本地保存的 Wi-Fi 密码（权限 600）：取消自动化后请手动删除 `rm -f ~/sys/Nvidia驱动/auto/wifi.env`。

验证：

```bash
launchctl print gui/$(id -u)/com.tomheaven.nvauto 2>&1 | head -2   # 应显示 Could not find service
ls /etc/sudoers.d/nvauto /usr/local/sbin/nvauto-root 2>&1           # 应均不存在
```

---

## 8. 开发完成后恢复系统状态（卸载测试驱动）

> 范围说明：自动化只影响 `/Library/Extensions`、AuxKC、`/Library/GPUBundles` 以及（可选）U 盘 EFI。内部磁盘 EFI 从未修改。系统自动登录设置是用户之前已有的，不在自动化改动范围内，无需恢复。

### 8.1 一键恢复驱动 + 取消自动化

```bash
bash ~/sys/Nvidia驱动/auto/restore_system.sh --yes
```

脚本会：
1. 创建 `PAUSE`；
2. 通过 root helper 执行 `restore-system`：
   - 删除 `/Library/Extensions/{NVDAStartupWeb,NVDAResmanWeb,NVDAGP100HalWeb,NVDAGM100HalWeb,NVRMLegacy,NVAccel}.kext`；
   - 从 **`/Library/NullMoth/legacyrm/AuxiliaryKernelExtensions.kc.orig`** 恢复 `/Library/KernelCollections/AuxiliaryKernelExtensions.kc`（前提是该备份不含 `com.nvidia.*`/`com.nullmoth.*` 测试 kext；如果它已被污染或不存在，则自动用 `kmutil create --allow-missing-kdk` 按当前 AuxKC 中所有非测试 kext 重建一份干净的 AuxKC，并校验不含测试 kext 后才发布）；
   - 删除 `/Library/GPUBundles/{NVMTLDriver.bundle,nvmtl/,nvmtl-allow.txt}`（自动化添加的内容）；
3. 再执行 `disable_auto.sh` 移除 LaunchAgent、sudoers、root helper；
4. 提示重启。

如果 root helper 已经被移除但驱动还在，需要用一次 sudo 直接运行：

```bash
sudo bash ~/sys/Nvidia驱动/auto/root/nvauto-root restore-system
# 然后删除自动化残留：
rm -f /etc/sudoers.d/nvauto /usr/local/sbin/nvauto-root
launchctl bootout gui/$(id -u)/com.tomheaven.nvauto 2>/dev/null
launchctl bootout gui/$(id -u)/com.tomheaven.nvauto.display 2>/dev/null
rm -f ~/Library/LaunchAgents/com.tomheaven.nvauto.plist ~/Library/LaunchAgents/com.tomheaven.nvauto.display.plist
```

如果原始 AuxKC 备份 `/Library/NullMoth/legacyrm/AuxiliaryKernelExtensions.kc.orig` 内容可疑或不存在，`restore-system` 会自动走上面的干净重建路径。若手动操作需要重建，可参考 helper 中的逻辑：先移动/删除 `/Library/Extensions` 中的 NVIDIA 测试 kext，记录当前 AuxKC 中其它 kext 的 `-p` 路径，再 `kmutil create -n aux --volume-root / --allow-missing-kdk -B BootKernelExtensions.kc -S SystemKernelExtensions.kc --repository /Library/Extensions <各非测试 kext 的 -p 路径> -A AuxiliaryKernelExtensions.kc -z`，校验输出不含 `com.nvidia.*`/`com.nullmoth.*` 后替换 `/Library/KernelCollections/AuxiliaryKernelExtensions.kc`（权限 `root:wheel 744`）。

另：自动化运行会修改 `/Library/NullMoth/legacyrm/` 下的备份目录与 KextPolicy 的 kext 批准记录（`rebuild_auxkc.sh` 更新 `kext_load_history_v3` 中对应测试 kext 的 CDHash）。恢复驱动后这些记录不会阻止启动，但如想彻底清除，可在确认卸载后删除 `/Library/NullMoth`（其中包含 Automations 创建的 known-good 之外的原始备份，删前请确认）并忽略旧的 KextPolicy 行；这属于可选清理，不影响系统正常运行。

### 8.2 USB EFI 恢复（如果改过 boot-args / Kexts）

当前测试 U 盘 EFI 相对你原先配置的改动：
- `config.plist` 的 boot-args 加了 `nvaccel=1 nvrmlchan=1`，`csr-active-config` 为 `0x0A43`；
- `OC/Kexts/AirportItlwm.kext` 换成了 `~/sys/WiFi驱动/AirportItlwm-patched-autojoin/AirportItlwm.kext`；
- 备份文件：
  - U 盘上 `/Volumes/EFI/EFI/OC/config.plist.bak_before_nvaccel`（我们第一次同步前的 config 备份），以及 `config.plist.bak_auto_<时间>`（自动化每次同步前的备份）；
  - 本地历史备份 `~/sys/Nvidia驱动/work/USB_EFI_backup_before_nvidia/` 和 `~/sys/Nvidia驱动/tmp/config_test12_backup.plist`。

恢复步骤（先挂载 U 盘 EFI）：

```bash
mkdir -p /Volumes/EFI 2>/dev/null
diskutil list   # 找到 U 盘 EFI 分区，如 disk5s1
sudo diskutil mount disk5s1
ls /Volumes/EFI/EFI/OC/config.plist.bak_*
# 选最早/需要的一份覆盖回去（示例）：
sudo cp -p /Volumes/EFI/EFI/OC/config.plist.bak_before_nvaccel /Volumes/EFI/EFI/OC/config.plist
# 如需恢复原版未打补丁的 AirportItlwm：
sudo rm -rf /Volumes/EFI/EFI/OC/Kexts/AirportItlwm.kext
sudo ditto ~/sys/WiFi驱动/AirportItlwm.kext /Volumes/EFI/EFI/OC/Kexts/AirportItlwm.kext
sudo diskutil unmount /Volumes/EFI
```

（若希望保留 WiFi 自动加入修复，可保留 patched AirportItlwm；它只是驱动补丁，不影响恢复系统状态。）

### 8.3 其他手动改动

开发期间手动设置过（不属于自动化）：
- `sudo pmset -a displaysleep 0`、`sudo pmset -b sleep 0`（防睡眠黑屏）。恢复默认：
  ```bash
  sudo pmset -a displaysleep 10
  sudo pmset -b sleep 10
  ```
- 曾经运行过的 `caffeinate` 进程：重启即消失；可确认 `pgrep caffeinate`。

### 8.4 恢复后验证

```bash
kmutil showloaded | grep -iE 'nvidia|nullmoth|nvaccel'      # 应无输出
ls /Library/Extensions | grep -iE 'NV|NullMoth'             # 应无测试 kext
ls /Library/GPUBundles 2>/dev/null                          # 应无 NVMTLDriver.bundle/nvmtl
launchctl print gui/$(id -u)/com.tomheaven.nvauto 2>&1 | head -2
ls /etc/sudoers.d/nvauto /usr/local/sbin/nvauto-root 2>&1   # 均不存在
```

重启一次，确认正常启动且没有 `NVRMLegacy/NVAccel` 加载日志。

---

## 9. 已知自动化限制

- 如果内核 panic 或启动卡死在登录前，macOS 用户态无法自动处理；需要物理重启一次。重启后在 `pending_reboot` 存在的情况下，`run_preboot` 会拒绝新 job，避免重启循环；可 `nvauto retry` 或 `rollback-known-good` 恢复。
- 旧 387 RM 的很多控制/类结构是 2018 年代的老布局，自动化只负责跑与收集，不替代根因分析；第一轮 `GPU_GET_NAME_STRING` 132 字节结构、`NV2080_CTRL_CMD_GR_GET_INFO` 桥接等修复就按此流程迭代。
- `security find-generic-password` 依赖登录钥匙串在自动登录后已解锁且 ACL 允许 `security` 访问；若开机后取不到密码，Wi-Fi 重连会失败并在日志里留下 `WARNING: Wi-Fi reconnect failed`，可将 SSID/密码手动预置到钥匙串或改用 `config.env`/helper。
