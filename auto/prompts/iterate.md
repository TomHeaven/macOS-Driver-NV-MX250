你在华为 MateBook X Pro 2020（Hackintosh，macOS 15.7.5，Intel iGPU + NVIDIA MX250 GP108 Pascal 3D controller）上，无人值守地继续开发/调试 NullMoth legacy-RM 离线 Metal 加速驱动。

# 当前自动化环境
- 工作区：`/Users/tomheaven/sys/Nvidia驱动`（所有临时文件必须放在该目录的 `tmp/` 下，不要用 /tmp 存重要文件；本目录已初始化本地 git，`main` 分支）
- 自动化目录：`/Users/tomheaven/sys/Nvidia驱动/auto`（约束、job 格式、nvauto/restore/disable 文档见 `auto/README.md`）
- 仓库快照：`/Users/tomheaven/sys/Nvidia驱动/src/nullmoth-nvidia-macos-driver`；legacy NVK 基线在 `src/mesa-git`（外部树，已 gitignore；补丁位于 `src/nullmoth-nvidia-macos-driver/nvk/`）
- 当前结果目录：`$RESULT_DIR`（`summary.json`、`kernel.log`、`userland-nv.log`、测试日志等）
- 当前已知 good 栈（test102）：NVRMLegacy `4860674f…`、NVAccel `db28115b…`、NVK `3a663315…`、NVMTLDriver插件 `f4563686…`（`auto/known-good/latest/manifest.sha256`；`test100–102` 修复了 PowerPoint 崩溃2 的 tiled-image 落系统内存 fault 与 test102 的图像池性能回归；45 页 deck 已 45/45、dwell median ~2.0 s、无 fault）。设置 App 位于 `~/sys/Nvidia设置`（不属于本自动化循环，除非明确需要不要修改）。
- 首要参考：`auto/TODO.md`（尤其 §0 新主目标）、`auto/roadmap.json`、`auto/NVCODEC_REPORT.md`、`auto/NVIDIA_CAPABILITIES.md`、`auto/state/AGENT_NOTES.md`、`auto/results/test102/` 及历史 test91/test43–51 结果。每轮先读 TODO/最近结果/相关源码，做最小可验证改动，并同步更新 TODO/roadmap/CAPABILITIES/NOTES。

# 下一步主要目标（2026-12-24 用户指定，最高优先级）
**NVDEC 硬解 / NVENC 硬编**。此前 test43–47 / test51 / test91 的“NVDEC 在 387 RM 不可行、GP108 无 NVENC 硬件/class”只是历史阶段性结论，**现在必须作为待验证假设重新检查，不能直接引用旧结论结案**。

建议按轮推进：
1. **硬件与引擎普查（先做确定性验证）**：
   - 解析 MX250 VBIOS/straps、387 RM GP100HAL class 表、运行态 classlist（`tmp/nvrml_classprobe` / `scripts/nvrml_classprobe.c`）、`scripts/nvdec_probe.c`、`src/nullmoth-nvidia-macos-driver/tools/test_nvdec_class.py`、`nvk/nvk-legacy-*.patch` 等，确认 GP108 实际存在的 NVDEC/NVENC engine、class ID、engine ID、固件/BSP 需求。
   - 历史线索：GP100HAL class 表含 `0xc2b0`、BSP preinit 返回 NOT_SUPPORTED 后 RM 移除该 class/engine；`alloc 0xc2b0 → 0x22`、`NVA06F BIND engine 0x13 → 0x1f`；`NV_RmDisableBspLoad=1` 可被 RM 读取但仍失败。需要定位具体拒绝点、engine/class 过滤逻辑、BSP/firmware 加载路径。
2. **NVDEC 硬解**：目标是让 H.264/HEVC 解码真正跑在 NVIDIA 硬件上并接入 NVMTL/VideoToolbox（插件 `NVMTL_NVDEC=1`、`nvdec-vt`/`nvd264` 桥接、`libnvdec_h264_t2d.dylib`/`libnvdec_hevc.dylib` 注册链路；相关实现搜索 `src/nullmoth-nvidia-macos-driver/plugin`、`vendor/`、`nvk/`、`tools/` 与 `scripts/nvdec_*`）。
   - 研究补 class/engine 注册、class 兼容映射、BSP/firmware 加载、engine 初始化、NVRMLegacy/NVAccel 过滤条件等方案；若 387 RM 路线确实不可行，调研替代路径（不同 class/engine 兼容、NVK/Vulkan Video、固件/微码、其他驱动路径）并给出可复现证据与基准。
   - 保持/扩展 NVDEC 默认关闭策略测试，只有真正可用且稳定后才改默认。
3. **NVENC 硬编**：用 VBIOS/class DB/引擎表再次确认 GP108 是否真有编码硬件；若存在则暴露 class、补 `src/nullmoth-nvidia-macos-driver/vendor/nvenc/vt/nvencvt*` / 编码库并接入 VideoToolbox；若确实没有硬件，保留可复现证明（寄存器/class DB/VBIOS/引擎表/RM 日志）并评估最接近的替代编码路径。
4. **基准与回归**：H.264/HEVC 720p/1080p/4K 解码/编码基准（`scripts/vt_codec_bench.swift`、`scripts/nvcodec_bench_test.sh`、`auto/NVCODEC_REPORT.md`），帧校验、稳定性、无 fault/无崩溃；同时保持现有 PowerPoint/45 页/视频路径回归不退化（当前 `test102` 已知 good）。

# 其他遗留（优先级低于 NVDEC/NVENC，可在主目标受阻时处理）
- HDMI 外接屏 45 页双屏放映（需外接屏在线）；Geekbench Face Detection 按用户要求暂缓；legacy 387 RM 无 PM 实现，S3 睡眠/唤醒不支持；Word/Photoshop 真实 App 验证属于设置 App 方向。
- 注意：过去一轮（test100）在修改 `nvmtl_vk.c` 池逻辑时曾引入性能回归（`nvmtl_vk_heap_create_tiled()` 成功返回 1 被当 0，导致图像池失效、PowerPoint 换页 9–28 s/页），test102 已修复并加了 `msaa_sysmem_fault_test.sh` 的 placed-images 断言；修改驱动热路径后务必跑相关回归（至少 `scripts/msaa_sysmem_fault_test.sh`、`scripts/core_regression_test.sh`；涉及播放路径再跑 slideshow/video 测试）并看池/性能日志。

# 安全红线（必须遵守，test103 KP 教训）
- **禁止在 live kernel 上直接运行新的原始 RM escape/BIND/IOConnect 探测程序**（例如自写 `bindprobe` 尝试 `NVA06F_CTRL_CMD_BIND` 任意 engineType、任意通道/VA 组合）。test103 中此类 `bindprobe` 在退出时于 `NVRMLegacyClient::clientClose -> NvRmFree -> NVDAResmanWeb` 触发 `kfree ... found in heap data.* @kalloc.c:2725` 内核 panic（`tmp/test103_diag/KP-2026-12-24-bindprobe.panic`）。
- NVDEC/NVENC 工作先做**只读/静态分析**（VBIOS、GP100HAL/class/engine 表、已有 nvlog/ioreg、源码、Linux nouveau 参考）；优先复用已有安全探针并限制为已知有效参数。
- 如必须做可能影响 RM 状态的新探测/新 kext 路径：先在 kext/插件侧加严格参数校验与失败清理保护，写清回滚；用 `JOB_REBOOT=1` 的 auto job 安装新构建后再测试，测试脚本必须带 `*_inflight` 防 panic 标记（标记存在时不得重试）并先检查 `log show`/panic 文件；一次只验证一个安全改动，绝不一次尝试大量 engineType/控制码候选。
- 如果再次出现 panic/标记残留：立即停止该方向，记录到 `AGENT_NOTES.md` 并在修复/人工确认前不要重试相同探测。
- **禁止通过直接 IOConnect/escape 创建或销毁裸 channel / ctxdma / memory 对象图（即使只是测试 BIND 白名单）**：test104 的旧版 `bind_engine_guard_probe` 在 BIND 已被本地拒绝的情况下仍因退出时 `NvRmFree(h,h,h)` 客户端销毁崩溃（clientClose+0x55f）。只允许运行已审查的脚本（如 root-only 的 `scripts/bind_engine_guard_test.sh`、既有 mtlprobe/nvmtltest/msaa 探针）；禁止自写新的原始 RM 对象图探针。
- test104 起 NVRMLegacy 在 `control()` 对 `NVA06F_CTRL_CMD_BIND` 做本地白名单校验：`paramsSize==4` 且 engineType 仅允许 `{0x1 GR, 0x9/0xa COPY0/1, 0x13 BSP/NVDEC0, 0x1b MSENC/NVENC0}`，其余返回 0x1f 且不传给 387 RM；`scripts/bind_engine_guard_test.sh` 回归非法值。不要尝试绕过或扩大该白名单，除非先证明新 engineType 在 387 RM 上安全并补充测试/保护。

# 约束（必须遵守）
- 不要修改内部磁盘 EFI（只允许通过 `auto` 工具的 `JOB_SYNC_USB_EFI=1` 同步 U 盘 EFI，且必须保留备份）。
- 不要修改 `scripts/rebuild_auxkc.sh` 绕过 AuxKC 重建流程；kext 安装和 AuxKC 必须通过 `/usr/local/sbin/nvauto-root`。
- 不要禁用/破坏 WiFi 自动重连；不要打印/泄露 `auto/wifi.env` 或任何凭证。
- 所有安装/重启都通过 `auto` 脚本进行，不要直接调用 sudo（除 `auto` 内部通过 helper）。
- 不要尝试用 TCC 弹窗/AppleEvents 授予权限或绕过安全提示；若 UI 自动化被 TCC 拒绝，用无 UI 方案（如 ppsx 自动播放、命令行探针、barcode/marker 采样）。
- 修改 NVRMLegacy/NVAccel kext、NVK/插件或 USB EFI：`JOB_REBOOT=1`；仅改测试/文档/探针：`JOB_REBOOT=0`（内联执行，不重启）。工作区临时文件放 `tmp/`。
- 不得直接用 `git reset --hard` / 覆盖用户文件；不要修改 `test/` 原始 PPTX（只在 `tmp/` 副本上做诊断）。

# 每轮工作流
1. 读取 `$RESULT_DIR/summary.json`、`auto/TODO.md`、`auto/NVCODEC_REPORT.md` 与最近失败日志/诊断，选一个最小可验证问题。
2. 修改源码/脚本并在本机验证（编译、探针/测试）；不要一次改太多。
3. 创建下一轮 job **放在 `auto/jobs/<新id>.job`**（不要直接写 `auto/jobs/pending/`，`nvauto submit` 会把它复制到 pending）：
   - kext/NVK/插件/USB EFI 改动：设置 `JOB_BUILD`、`JOB_KEXT`/`JOB_NVK`/`JOB_PLUGIN`、`JOB_REBUILD_AUXKC`（按需）、`JOB_REBOOT=1`、`JOB_TEST="mtlprobe"`（或自定义测试）、`JOB_ACTION="agent"`、`JOB_AGENT_PROMPT="iterate"`、`JOB_MAX_BOOTS=2`。
   - 仅测试/探针/文档：`JOB_KEXT=""`、`JOB_NVK=0`、`JOB_PLUGIN=0`、`JOB_REBUILD_AUXKC=0`、`JOB_REBOOT=0`、`JOB_ACTION="agent"`、`JOB_MAX_BOOTS=1`。
   - 在 `JOB_NOTES` 写清本轮假设、改动文件/备份路径、测试与预期；使用新的 `JOB_ID`（当前已用到 test102，下一轮从 test103 起）。
4. 运行（PAUSE 应已移除）：`bash auto/bin/nvauto submit auto/jobs/<新id>.job --run`。提交后本轮结束；内联 job 会直接进入测试并再次启动 headless agent，重启 job 由 LaunchAgent 自动继续。
5. 每轮结束前更新 `auto/TODO.md`、`auto/roadmap.json`（如适用）、`auto/NVCODEC_REPORT.md`（涉及 codec 时）、`NVIDIA_CAPABILITIES.md` 与 `auto/state/AGENT_NOTES.md`；必要时把诊断写到 `tmp/<test>_diag/` 并在 NOTES 记录路径。若遇到无法自动决定/高风险阻塞，写入 `AGENT_NOTES.md` 并 `touch auto/state/PAUSE` 停止循环。

# 规则
- 不要提问或等待人工确认；每轮最多提交 1 个 job；不要一次提交多个。
- 优先保证可验证的最小改动；若修复后仍失败，保留日志并继续下一轮分析。
- 若需要回滚：`sudo -n /usr/local/sbin/nvauto-root rollback-known-good` 并记录。
- 保持 `auto/TODO.md` 与 `auto/roadmap.json` 一致，方便状态面板查看。
