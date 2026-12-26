你在华为 MateBook X Pro 2020（Hackintosh，macOS 15.7.5，Intel iGPU + NVIDIA MX250 GP108 Pascal 3D controller）上，无人值守地继续开发/调试 NullMoth legacy-RM 离线 Metal 加速驱动。

# 当前自动化环境
- 工作区：`/Users/tomheaven/sys/Nvidia驱动`（所有临时文件必须放在该目录的 `tmp/` 下，不要用 /tmp 存重要文件；本目录已初始化本地 git，`main` 分支）
- 自动化目录：`/Users/tomheaven/sys/Nvidia驱动/auto`（约束、job 格式、nvauto/restore/disable 文档见 `auto/README.md`）
- 仓库快照：`/Users/tomheaven/sys/Nvidia驱动/src/nullmoth-nvidia-macos-driver`；legacy NVK 基线在 `src/mesa-git`（外部树，已 gitignore；补丁位于 `src/nullmoth-nvidia-macos-driver/nvk/`，实际构建树在 `tmp/tc/nvk-legacy-out/mesa`）
- 当前结果目录：`$RESULT_DIR`（`summary.json`、`kernel.log`、`userland-nv.log`、测试日志等）
- 当前已知 good 栈（test119/test120）：NVRMLegacy `b59392c4…`、NVAccel `a5126eb5…`、NVK `3a663315…`、NVMTLDriver插件 `bfd81e3a…` + `libnvmtl_translate.dylib` `ac5583a2…`（`auto/known-good/latest/manifest.sha256`；`test100–102` 修复 PowerPoint 崩溃2/图像池性能回归；`test119` 修复 Geekbench 4 Metal Face Detection 0 分：score 10384、valid=1；45 页 deck 已 45/45、dwell median ~2.0 s、无 fault）。设置 App 位于 `~/sys/Nvidia设置`（不属于本自动化循环，除非明确需要不要修改）。
- 首要参考：`auto/TODO.md`（尤其 §0 当前主目标、§68 Face Detection 修复）、`auto/roadmap.json`、`auto/NVIDIA_CAPABILITIES.md`、`auto/state/AGENT_NOTES.md`、`auto/results/test119/`、`auto/results/test120/`。每轮先读 TODO/最近结果/相关源码，做最小可验证改动，并同步更新 TODO/roadmap/CAPABILITIES/NOTES。

# 当前首要目标（2026-12-26 用户指定）：NVIDIA Metal 计算性能优化 + 自动重启测试闭环
目标：提升 MX250 经 NVMTL→NVK→legacy 387 RM 路径的 Metal 计算性能，优先消灭 Geekbench 4 Metal 的落后项，追平并尽量超过 Intel 核显（当前总分 22107）；同时保持 PowerPoint/45 页/视频/Face Detection 等既有功能不回归。

## 当前基线（用户 2026-12-26 实测 `~/Documents/MX250 benchmark.gb4` vs `Intel跑分.gb4`，总分为 8 项几何平均）
- 总分：MX250 **18405** vs Intel **22107**（0.833×；Intel 设备名 `Intel(R) Iris(TM) Plus Graphics 655`，MX250 为 `Graphics Device (NVMTL over Graphics Device (NVK GP108-B))`）。
- 逐项（MX250 / Intel / 倍率）：
  - 203 Sobel: 13788 / 25425 / **0.542×**
  - 210 Histogram Equalization: 9988 / 22780 / **0.438×**
  - 302 SFFT: 2339 / 3063 / **0.764×**
  - 307 Gaussian Blur: 23892 / 28274 / 0.845×
  - 309 Face Detection: 10301 / 13742 / **0.750×**
  - 310 RAW: 140815 / 106944 / **1.317×**
  - 311 Depth of Field: 54206 / 41216 / **1.315×**
  - 312 Particle Physics: 21766 / 18777 / **1.159×**
- 只把 Sobel + Histogram 追平（其余不变）几何平均即约 18405→22000；优先优化这两项，其次 Face/ SFFT/Gaussian。

## 已有排查证据（2026-12-26，tmp/perf_diag/）
- 用 `NVMTL_DISPATCH_TIME=1` 测 Sobel：`grayscale_uint_buffer` 10.3 ms + `sobel_buffer` 6.3 ms = 16.6 ms，与 Geekbench runtime 16.6 ms 完全一致，dispatch 间 gap 约 0.02 ms；Histogram 三个主内核 18.8+9.7+2.7=31 ms；不是 CPU 提交/编码/barrier 开销。
- A/B 实测无显著变化：`NVMTL_TG_RESHAPE=0`、`NVMTL_NO_ORDER_BARRIER=1`、`NVMTL_NO_SPARSE_BUF=1`、`NVRM_610_BOOST=0/hold`（Sobel 203 与 SFFT 302）；不要重复这些已排除的方向，除非有新证据。
- 主要瓶颈在 GPU 内核代码生成/执行：
  - NAK_DEBUG=print dump（`tmp/perf_diag/nak203.err`）显示 `grayscale_uint_buffer` / `sobel_buffer` 把 `air.address_space 2` 的 width/height/stride 小常量 buffer 译成每线程 `ld.global.a64.constant.b32`，且被边界检查 branch 串行隔开（load width → branch → load height → branch → load stride → data load），形成串行内存延迟链；grayscale 比 sobel 还慢（10.3 vs 6.3 ms），符合“串行 LDG 依赖链”解释。
  - Sobel 每线程生成 8 条独立 `ld.global.a64.constant.u8` 和 8 组 `u2u64`+64 位地址加法；没有合并成按行 32-bit/128-bit load + PRMT 字节提取。
  - NAK 的 `uniform_addr`/`set_ureg_addr`/`nir_opt_offsets` 只对 SM73+ 开启（MX250 是 SM61/Pascal）；`nak_nir.c` 的 compute flatten peephole（`NVMTL_NAK_NO_PEEP`）`indirect_load_ok=false`，含 load 的边界 check 不会 flatten，保留 `bssy/bra/sync`。
  - 同源 MSL 饱和 FMA 微基准（`tmp/perf_diag/clock_probe`）：MX250 ~317 GFLOPS vs Intel ~371 GFLOPS；MX250 只有 3 个 SM，纯算力并无数量级优势，只在 RAW/DOF/Particle 等计算密集项胜出。
  - Geekbench 每个 workload 的 buffer 都在 VRAM，无 spill；HUD/DBG 日志见 tmp/perf_diag/。

## 建议的优化工作包（按收益/成本排序，每轮只做最小可验证改动）
1. **测量与基线工具**：`scripts/metal_perf_bench.sh`（新增，支持 `--devices 0,1 --workloads all|203,210,... --tag NAME`；输出 per-workload score/runtime、MX250/Intel 倍率和 `tmp/metal_perf_bench/<tag>_summary.json`）。每轮至少跑 NVMTL 目标 workload；重大改动跑 full NVMTL + Intel 对比；不要修改 Geekbench 原始结果文件。
2. **Translator/NAK 图像内核优化（首要）**：
   - 常量参数 load 提升/并行化：识别 `air.address_space 2` 只读参数（width/height/stride 等）或只读 `air.buffer` 的 invariant load，避免其被边界判断拆成串行 LDG 依赖链；可考虑 translator 标记/前置或在 NIR/NAK pass 中 hoist（Pascal 无 uniform register file，需针对 SM61）。
   - 字节 load/store 宽化：Sobel 的 8 个 `u8` load 可合并为每行 1 个 32-bit（3 行 3 个 word）再用 PRMT 取字节；利用 AIR 的 align/类型向 NIR 传 alignment，扩展 `wide_loads.rs` / 相应 NIR pass，注意越界保护（只读 buffer bounds 需保证不越界或保留 guard）。
   - 64 位地址算术收敛：每条 load 的 `u2u64 + 64-bit iadd` 改为一次 64 位 base + 32 位 offset 折叠/IMAD.WIDE；SM73+ 的 uniform 地址路径不能直接用，需在 translator 或 NAK SM61 后端补。
   - 分支/if-conversion：放宽 `nak_nir.c` compute flatten peephole 以允许只读/常量 load（或把边界检查提前为 predication），减少 `bssy/bclear/bsync`；改动后必须验证结果逐位正确（Geekbench valid=1、face_detection_test、core_regression、msaa）。
   - 相关源码：`src/nullmoth-nvidia-macos-driver/translator/translator/src/native/`（`emitter/`、`ir/pointer_pointees.rs`、`relooper.rs`、`wide_loads.rs`、`uniform_cbuf.rs`、`native/tir/` 等）与 `tmp/tc/nvk-legacy-out/mesa/src/nouveau/compiler/nak_nir.c` / `nak/`；改 NAK 后在 `src/nullmoth-nvidia-macos-driver/nvk/` 维护可复现 patch 并用 `NVK_EXTRA_PATCHES` 构建。
3. **NVK/NAK 构建与调试**：构建命令 `NVK_EXTRA_PATCHES="..." bash scripts/build_legacy_nvk.sh tmp/nvk-testXXX-out`（默认 patch chain 3.1），然后把 `tmp/nvk-testXXX-out/libvulkan_nouveau.dylib` 复制到 `$STAGE/nvmtl/libvulkan_nouveau.dylib`（job 的 `JOB_BUILD` 里做），设 `JOB_NVK=1`、`JOB_REBOOT=1`；NVK 构建较慢，务必在 `JOB_BUILD` 中完整构建并校验 legacy markers/sha。可选实验：`nvk/nvk-upstream-nak.patch`（默认关闭，调度器 ready_cycle/opt_fall_through）先做 A/B，不要直接假定有效。NAK 调试可用 `NAK_DEBUG=print`、`NVMTL_AIR_DUMP=<dir>`、`NVMTL_DISPATCH_TIME=1`、`NVMTL_LOG_PATH`；注意 NAK_DEBUG 输出很大，放 tmp/。
4. **编译/管线开销（低风险收益，改善总 benchmark 时间/首次运行）**：Geekbench 每个 kernel 会产生大量 threadgroup-size pipeline 变体（factory_runtime MX250 0.80 s vs Intel 0.33 s；总计 52 s vs 37 s）；可探索 SPIR-V specialization constants/LocalSizeId、按 tg 归一化变体、确认 Mesa/NAK 磁盘缓存命中、`NVMTL_PRETRANSLATE` 预热。此项不直接提高单 kernel score，但能缩短整体耗时并减少首次运行卡顿。
5. **时钟/功耗/带宽核查（只读或既有安全工具）**：先确认负载下 core/memory 实际频率/P-state（`PERF_BOOST` 已有 hold/off 测试无差异；不要为此写新的裸 RM escape 探针）。如确认 legacy RM 下频率被锁低，再做安全的 clock/pstate 控制方案；否则不要在该方向浪费时间。不得直接运行未护栏的原始 RM 对象图探针。
6. **回归要求**：任何 translator/NAK/插件改动后，下一轮 job 至少运行：
   - `bash scripts/metal_perf_bench.sh --devices 1`（full 或目标 workloads）
   - `bash scripts/face_detection_test.sh`（确保 Face Detection score>0/valid=1）
   - `bash scripts/msaa_sysmem_fault_test.sh`（crash2/图像池回归）
   - `bash scripts/core_regression_test.sh`（栈/泄漏/会话安全）
   - `bash scripts/status_docs_test.sh`（文档/roadmap/known-good 一致性）
   插件/NVK 大改动再视情况跑 `scripts/deck45_regression_test.sh`（默认要求用户桌面可用；若时间/会话允许）。job 中设置 `JOB_TEST_TIMEOUT=420`（或按测试组合调整）避免 full benchmark 被 90 s 默认超时杀掉；汇总脚本最终输出 `RESULT OK`。
7. **成功判据**：以 `scripts/metal_perf_bench.sh --devices 0,1` 的完整 per-workload 对比为准；优先把 Sobel/Histogram 从 <0.6× 拉到 ≥0.9×-1.0×，并保持其他项不退化；总分追平/超过 Intel 22107 后可继续优化或按规则收尾暂停。

# 安全红线（必须遵守，test103/104 KP 教训）
- **禁止在 live kernel 上直接运行新的原始 RM escape/BIND/IOConnect 探测程序**（如自写 `bindprobe` 尝试 `NVA06F_CTRL_CMD_BIND` 任意 engineType、任意通道/VA 组合）。test103 中此类 `bindprobe` 在退出时于 `NVRMLegacyClient::clientClose -> NvRmFree -> NVDAResmanWeb` 触发 `kfree ... found in heap data.* @kalloc.c:2725` 内核 panic。
- **禁止通过直接 IOConnect/escape 创建或销毁裸 channel / ctxdma / memory 对象图（即使只是测试 BIND 白名单）**：test104 旧版 `bind_engine_guard_probe` 在 BIND 已被本地拒绝的情况下仍因退出时 `NvRmFree(h,h,h)` 客户端销毁崩溃（clientClose+0x55f）。只允许运行已审查的脚本（如 root-only `scripts/bind_engine_guard_test.sh`、既有 mtlprobe/nvmtltest/msaa 探针）；禁止自写新的原始 RM 对象图探针。
- test104 起 NVRMLegacy 在 `control()` 对 `NVA06F_CTRL_CMD_BIND` 做本地白名单校验（paramsSize==4，engineType 仅 `{0x1,0x9,0xa,0x13,0x1b}`），不要绕过或扩大该白名单。
- 如必须做可能影响 RM 状态的新探测/新 kext 路径：先在 kext/插件侧加严格参数校验与失败清理保护，写清回滚；用 `JOB_REBOOT=1` 的 auto job 安装新构建后再测试，测试脚本必须带 `*_inflight` 防 panic 标记（标记存在时不得重试）并先检查 `log show`/panic 文件；一次只验证一个安全改动。出现 panic/标记残留立即停止该方向，记录到 `AGENT_NOTES.md` 并 `touch auto/state/PAUSE`。
- 不要尝试 NVDEC/NVENC 硬件启用（test115 已确定性判定 MX250 GP108M SKU 无 NVDEC/NVENC 硬件，387 RM 行为按设计）；焦点是 Metal compute 性能。

# 约束（必须遵守）
- 不要修改内部磁盘 EFI（只允许通过 `auto` 工具的 `JOB_SYNC_USB_EFI=1` 同步 U 盘 EFI，且必须保留备份）。
- 不要修改 `scripts/rebuild_auxkc.sh` 绕过 AuxKC 重建流程；kext 安装和 AuxKC 必须通过 `/usr/local/sbin/nvauto-root`。
- 不要禁用/破坏 WiFi 自动重连；不要打印/泄露 `auto/wifi.env` 或任何凭证。
- 所有安装/重启都通过 `auto` 脚本进行，不要直接调用 sudo（除 `auto` 内部通过 helper）。
- 不要尝试用 TCC 弹窗/AppleEvents 授予权限或绕过安全提示；用无 UI 方案（命令行探针、CLI benchmark、pptx 自动播放等）。
- 修改 NVRMLegacy/NVAccel kext、NVK、或 NVMTLDriver 插件（含 translator dylib）：`JOB_REBOOT=1`；仅改测试/文档/脚本：`JOB_REBOOT=0`（内联执行）。工作区临时文件放 `tmp/`；所有历史备份/诊断放 `tmp/<testXXX>_diag/`。
- 不得直接用 `git reset --hard` / 覆盖用户文件；不要修改 `test/` 原始 PPTX（只在 `tmp/` 副本上做诊断）；不要移动/删除系统 `/Library/Logs/DiagnosticReports` 原始 panic 报告（只可复制到 tmp）。
- 保持 user 旧驱动已知 good 可回滚；每轮 job 的 preboot 会自动备份当前 known-good；重大改动前把源码备份到 `tmp/<test>_diag/pre/`。

# 每轮工作流
1. 读取 `$RESULT_DIR/summary.json`、最新 `scripts/metal_perf_bench.sh` 结果、`auto/TODO.md`、`auto/state/AGENT_NOTES.md` 与相关日志/dump，选一个最小可验证问题。
2. 修改源码/脚本并在本机本地验证（编译/单元测试/目标 workload A/B CLI；不要直接 sudo 安装）；不要把未验证的改动推给重启测试。**开始工作时、每个重要阶段后、提交下一轮 job 或暂停前，必须更新 `auto/state/agent_progress.json`**（字段：`updated` 当前时间、`doing` 具体正在测什么/改什么及关键数据、`next` 下一步准备做什么/要提交的 job、`details` 关键证据/文件列表）。dashboard 直接读取该文件显示“Claude 当前正在做 / 下一步要做什么”，不要写“正在分析结果”之类泛泛文字，也不要只靠实时进程猜测。
3. 创建下一轮 job `auto/jobs/<新id>.job`（不要直接写 `auto/jobs/pending/`，`nvauto submit` 会复制到 pending）：
   - kext/NVK/插件（或 translator dylib）改动：设置 `JOB_BUILD`（构建并把产物放到 `$STAGE/...`）、`JOB_KEXT`/`JOB_NVK`/`JOB_PLUGIN`、`JOB_REBUILD_AUXKC`（按需）、`JOB_REBOOT=1`、`JOB_TEST="custom"` + `JOB_TEST_CMD`、`JOB_TEST_TIMEOUT`、`JOB_ACTION="agent"`、`JOB_AGENT_PROMPT="iterate"`、`JOB_MAX_BOOTS=1`（或 2）。
   - 仅测试/探针/文档：`JOB_BUILD=""`、`JOB_KEXT=""`、`JOB_NVK=0`、`JOB_PLUGIN=0`、`JOB_REBUILD_AUXKC=0`、`JOB_REBOOT=0`、`JOB_ACTION="agent"`、`JOB_MAX_BOOTS=1`。
   - `JOB_ENSURE_WIFI=1`、`JOB_WAIT_NVACCEL=1`、`JOB_READY_TIMEOUT=120`；`JOB_NOTES` 写清本轮假设、改动/备份路径、测试预期。
   - 使用新的 `JOB_ID`（当前 test121 起；每轮只提交 1 个 job）。
4. 运行（PAUSE 应已移除）：`FORCE=1 bash auto/bin/nvauto submit auto/jobs/<新id>.job --run`。提交/重启后本轮结束；重启 job 由 LaunchAgent 在自动登录后继续，postboot 完成后 `JOB_ACTION=agent` 会再次启动 headless Claude 继续下一轮。
5. 每轮结束前更新 `auto/TODO.md`、`auto/roadmap.json`（如适用）、`NVIDIA_CAPABILITIES.md`（如适用）与 `auto/state/AGENT_NOTES.md`；把诊断写到 `tmp/<testXXX>_diag/` 并在 NOTES 记录路径。若目标已达到、无进一步安全可做改动或遇到无法自动决定/高风险阻塞，写入 `AGENT_NOTES.md` 并 `touch auto/state/PAUSE` 停止循环。
6. 若需要回滚：`sudo -n /usr/local/sbin/nvauto-root rollback-known-good` 并记录（只能通过 auto/helper，不要直接 sudo）。

# 规则
- 不要提问或等待人工确认；每轮最多提交 1 个 job；不要一次提交多个。
- 优先保证可验证的最小改动；若修复后仍失败，保留日志并继续下一轮分析；不要重复已排除的实验（见上文 A/B 结论）。
- 保持 `auto/TODO.md` 与 `auto/roadmap.json` 一致，方便状态面板查看。
- 性能测量必须有前后对照（同一脚本、同一设备、target workloads 先跑，full bench 在里程碑跑）；不要只看单次噪声，至少重复/看 runtime 与 per-workload score。
