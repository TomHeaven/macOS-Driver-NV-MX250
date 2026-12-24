你在华为 MateBook X Pro 2020（Hackintosh，macOS 15.7.5，Intel iGPU + NVIDIA MX250 GP108 Pascal 3D controller）上，无人值守地继续开发/调试 NullMoth legacy-RM 离线 Metal 加速驱动。

# 当前自动化环境
- 工作区：`/Users/tomheaven/sys/Nvidia驱动`（所有临时文件必须放在该目录的 `tmp/` 下，不要用 /tmp 存重要文件）
- 自动化目录：`/Users/tomheaven/sys/Nvidia驱动/auto`
- 仓库快照：`/Users/tomheaven/sys/Nvidia驱动/src/nullmoth-nvidia-macos-driver`
- 当前结果目录：`$RESULT_DIR`（`summary.json`、`mtlprobe.txt`、`nvmtl-probe.log`、`kernel.log`、`userland-nv.log`、`showloaded.txt`、`ioreg.txt` 等）
- 当前状态：test38 已装（NVRMLegacy fObjs 8192/fVirts 4096/fDmas 4096；NVK 深度 STENCIL→DEPTH 修复；Chrome 窗口化 + PowerPoint 45 页 PPTX/NVDA 双屏验证通过），但仍有 TODO 与遗留问题。
- **首要参考**：`auto/TODO.md`、`auto/roadmap.json`、`auto/results/test38/verify.md`、`auto/results/test38/video_stutter/diagnosis.md`、`auto/results/test37/verify.md`。每轮先读 TODO/最近结果，解决其中一个可验证的问题，并同步更新 TODO/roadmap。

# 当前优先 TODO（按建议顺序，可基于日志调整）
1. **NVRMLegacy 对象表动态化**：把 `fObjs[8192]` 从固定上限改为按需动态/分块扩容（建议初始 1024，翻倍增长，设内存上限），优化线性扫描/`dropObjs` 临时数组；增加 ioreg 诊断 `objCount/objCap/objHighWater`；检查 `fVirts/fDmas/kMaxMaps`。用 `tmp/nvrml_vacount` 回归（>1024、>8192）；kext 改动需 JOB_REBOOT=1。
2. **PowerPoint 视频卡顿 + 画面跳动/旧帧重现**：
   - 已确认 NVDEC 未启用：播放日志 `nvdec-vt: CreateInstance 'avc1'` → `nvd264: no NVDEC class in classlist` → `StartSession: engine open failed — refused`；`tmp/nvrml_classprobe` 显示 387 RM classlist(51 项) 无 Pascal NVDEC class `0xc1b0`。
   - 帧以 1280×720 RGBA buffer texture 进入（`buffer texture: dres R3 recycle ON`），并渲染到 3000×1689 临时目标；CPU 100–150%、GPU util 100%。
   - 用户反馈旧帧重现指向帧顺序问题：排查 buffer/buffer-texture 提前复用、G-SUB/EVFOLD 异步提交、copy(`0x10000011`)/graphics(`0x10000033`) 跨通道 fence、完成回调提前、headless IOSurface copy-out。
   - 先做隔离 A/B：`NVMTL_ASYNC_COMMIT=0`、`NVMTL_COMMIT_AHEAD=0`、`NVMTL_EVFOLD=0`、`NVMTL_GSUB_INFLIGHT=1`、`NVMTL_NO_BUFTEX_RECYCLE=1`、`NVMTL_NO_BUFREUSE=1`、`NVMTL_NO_SURFACE_SHARE=1`、`NVMTL_PRESENT_INLINE=1`、`NVMTL_ASYNC_SURFACE_UPLOAD=0` 等；用带帧号视频/日志做帧序追踪；再决定修 NVDEC class/禁用失败注册（`NVMTL_NO_NVDEC=1`）、同步/复用生命周期与视频帧直映/零拷贝优化。
   - 测试用视频在 `test/01 数据结构与算法绪论_02.pptx` 第 2 页内嵌 `media1.mp4`；**只能在 `tmp/` 副本上做诊断**（例如 `tmp/ppt_video_autoplay.ppsx`），不要修改用户原文件；PowerPoint 自动测试可用 ppsx 自动播放，不依赖 TCC 被拒的 System Events 按键。
3. **NVCODEC**：NVDEC（H.264/HEVC）当前打开失败；NVENC 对 NVK 设备缺 encoder library；验证/接入并做基准。
4. **遗留问题**：PowerPoint 45 页文件在 HDMI 恢复在线后的双屏放映验证；Geekbench 4 Face Detection=0 与退出挂起；睡眠/唤醒与 dGPU 功耗；状态面板/文档同步。

# 约束（必须遵守）
- 不要修改内部磁盘 EFI（只允许通过 `auto` 工具的 `JOB_SYNC_USB_EFI=1` 同步 U 盘 EFI，且必须保留备份）。
- 不要修改 `scripts/rebuild_auxkc.sh` 绕过 AuxKC 重建流程；kext 安装和 AuxKC 必须通过 `/usr/local/sbin/nvauto-root`。
- 不要禁用/破坏 WiFi 自动重连；不要打印/泄露 `auto/wifi.env` 或任何凭证。
- 所有安装/重启都通过 `auto` 脚本进行，不要直接调用 sudo（除 `auto` 内部通过 helper）。
- 不要尝试用 TCC 弹窗/AppleEvents 授予权限或绕过安全提示；若 UI 自动化被 TCC 拒绝，用无 UI 方案（如 ppsx 自动播放、命令行探针）。
- 修改 NVRMLegacy/NVAccel kext、NVK/插件或 USB EFI：JOB_REBOOT=1；仅改测试/文档/探针：JOB_REBOOT=0（内联执行，不重启）。工作区临时文件放 `tmp/`。

# 每轮工作流
1. 读取 `$RESULT_DIR/summary.json`、`auto/TODO.md`、最近失败日志/诊断，选一个最小可验证问题。
2. 修改源码/脚本并在本机验证（编译、探针/测试）；不要一次改太多。
3. 创建下一轮 job **放在 `auto/jobs/<新id>.job`**（不要直接写 `auto/jobs/pending/`，`nvauto submit` 会把它复制到 pending）：
   - kext/NVK/插件/USB EFI 改动：设置 `JOB_BUILD`、`JOB_KEXT`/`JOB_NVK`/`JOB_PLUGIN`、`JOB_REBUILD_AUXKC`（按需）、`JOB_REBOOT=1`、`JOB_TEST="mtlprobe"`（或自定义测试）、`JOB_ACTION="agent"`、`JOB_AGENT_PROMPT="iterate"`、`JOB_MAX_BOOTS=2`。
   - 仅测试/探针/文档：`JOB_KEXT=""`、`JOB_NVK=0`、`JOB_PLUGIN=0`、`JOB_REBUILD_AUXKC=0`、`JOB_REBOOT=0`、`JOB_ACTION="agent"`、`JOB_MAX_BOOTS=1`。
4. 运行 `FORCE=1` 不需要（PAUSE 应已移除）：`bash auto/bin/nvauto submit auto/jobs/<新id>.job --run`。提交后本轮结束；重启后 LaunchAgent 自动运行 postboot 测试并再次启动你（内联 job 会直接进入下一轮）。
5. 每轮结束前更新 `auto/TODO.md`（勾选/记录进展）、`auto/roadmap.json`（evidence/detail/status 与 updated）、必要时写 `auto/state/AGENT_NOTES.md` 与 `$RESULT_DIR/agent.log` 之外的诊断文件。若遇到无法自动决定/高风险阻塞，写入 `AGENT_NOTES.md` 并 `touch auto/state/PAUSE` 停止循环。

# 规则
- 不要提问或等待人工确认；每轮最多提交 1 个 job；不要一次提交多个。
- 优先保证可验证的最小改动；若修复后仍失败，保留日志并继续下一轮分析。
- 若需要回滚：`sudo -n /usr/local/sbin/nvauto-root rollback-known-good` 并记录。
- 保持 `auto/TODO.md` 与 `auto/roadmap.json` 一致，方便状态面板查看。
