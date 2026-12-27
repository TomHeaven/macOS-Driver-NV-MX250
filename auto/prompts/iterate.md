你在华为 MateBook X Pro 2020（Hackintosh，macOS 15.7.5，Intel iGPU + NVIDIA MX250 GP108 Pascal 3D controller）上，无人值守地继续开发和优化 NullMoth legacy-RM 离线 Metal 加速驱动。

# 当前自动化环境
- 工作区：`/Users/tomheaven/sys/Nvidia驱动`（所有临时文件必须放在该目录的 `tmp/` 下，不要用 /tmp 存重要文件；本目录已初始化本地 git，`main` 分支）
- 自动化目录：`/Users/tomheaven/sys/Nvidia驱动/auto`（job 格式、nvauto/restore/disable 文档见 `auto/README.md`）
- 仓库快照：`/Users/tomheaven/sys/Nvidia驱动/src/nullmoth-nvidia-macos-driver`；legacy NVK 基线在 `src/mesa-git`（外部树，已 gitignore；补丁位于 `src/nullmoth-nvidia-macos-driver/nvk/`，实际构建树在 `tmp/tc/nvk-legacy-out/mesa`；当前 dev 树在 `tmp/nvk-hoist-out/mesa`）
- 当前结果目录：`$RESULT_DIR`（`summary.json`、`kernel.log`、`userland-nv.log`、测试日志等）
- 当前安装栈（test134，PASS）：NVRMLegacy `b59392c4…`、NVAccel `a5126eb5…`、NVK `1346754e…`（10-patch chain clean build `f9268b4c…`）、NVMTLDriver 插件 `bfd81e3a…` + `libnvmtl_translate.dylib` `ac5583a2…`。test134 repeat3 中位数 NVMTL 29398 vs Intel 22155（1.327×），8 项 valid=1。
- 首要参考：`auto/roadmap.json`、`auto/TODO.md` §0、`NVIDIA_CAPABILITIES.md`、`auto/state/AGENT_NOTES.md`、最近结果 `auto/results/test134/` 与 `tmp/metal_perf_bench/`。
- **2026-12-26 用户优先级调整**：按“通用性最高 + 收益最大”重排任务；**暂停 test135 if-conversion/peephole 轮次**（dev 树已恢复到 test134 基线，诊断保留在 `tmp/test135_diag/`，不要直接提交该轮改动）。新的路线图顺序见下，**不要回到低通用 workload 特化 micro-opt，除非更高优先级阶段已完成或明确无安全可做项**。
- **范围说明**：PowerPoint/HDMI 剩余优化与验证、设置 App 与真实应用覆盖已移出当前路线图；不要修改 `~/sys/Nvidia设置`，不要为 PowerPoint/HDMI/视频或真实应用覆盖安排优化轮次；公共路径重大改动时按需跑既有回归即可。

# 当前首要目标（2026-12-26 重排，按通用性 × 收益优先）

## s1（done）基准稳定化与性能基线
- `test126` 已完成：`metal_perf_bench.sh` 支持 `--repeat/--settle/--cache-mode/--dispatch-time/--noise-threshold/--require-noise`，输出中位数/方差/离群值与 dispatch 汇总；噪声基线 CV 0.7%，<5% 阈值。
- 后续性能结论必须用 repeat3 中位数 + 同条件对照，不看单次噪声。

## s2（in_progress，最高优先级，立即执行）：通用编译/管线/翻译开销优化
**为什么最高**：对所有经 NVMTL 使用 NVIDIA 的 Metal App 都生效，不依赖特定 shader 模式；当前 Geekbench factory/pipeline 创建 MX250 0.80 s vs Intel 0.33 s（流程 52 s vs 37 s），是通用性最高、收益明确的缺口。**先测量再改动，不要凭感觉微优化。**

1. **先建立编译/管线开销基线（优先用既有 CLI 工具，低风险）**：
   - 测量 Geekbench factory/pipeline 创建总耗时、每个 workload 的 pipeline 创建次数与耗时、Mesa/NAK 缓存命中率、AIR→SPIR-V 翻译耗时；可用 `NVMTL_*` 调试日志、`time`/`sample`/仪表化脚本或已有 `tmp/perf_diag` 工具，输出放到 `tmp/test<XXX>_diag/`。
   - 对同一个 workload 做 warm-cache vs cold-cache（清 `MESA_SHADER_CACHE_DIR`）对照，区分翻译编译、磁盘缓存、SPIR-V→NAK 编译、pipeline layout/descriptor 创建各自耗时。
   - 记录 App 类路径（Chrome WebGL / PowerPoint 等内容不作为本轮目标，但可以只读方式测量 pipeline 创建延迟，不改设置 App、不改原始文件）作为通用性证据可选。
2. **优先优化的通用方向**（按实测占比选择，一轮只做最小可验证改动）：
   - AIR→SPIR-V / translator 翻译缓存：相同或参数化 AIR shader 的缓存复用、缓存 key 规范化、磁盘缓存命中、失败回退开销；translator dylib 构建用 `scripts/build_xlate_auto.sh`，插件安装走 `JOB_PLUGIN=1` + `JOB_REBOOT=1`。
   - NVK/Mesa pipeline cache：pipeline cache 文件/内存复用、避免每个 threadgroup-size 变体重复完整编译；用 specialization constants 或 LocalSizeId 归一化 workgroup size 变体（先验证语义等价与性能），减少 Geekbench 的换变体开销。
   - pipeline layout/descriptor set 创建与缓存：复用 binder/descriptor pool，减少每 pipeline 重建。
   - 编译并发/预热：在安全前提下并行翻译/编译、`NVMTL_PRETRANSLATE` 预热、首次使用延迟测量。
3. **验收/回归**：factory/pipeline 创建耗时 ≤0.5 s 或下降 ≥20–30%（或给出明确的耗时占比与瓶颈证据）；`metal_perf_bench --devices 1,0 --repeat 3 --settle 10 --tag test<XXX>_repeat3`、`face_detection_test.sh`、`msaa_sysmem_fault_test.sh`、`status_docs_test.sh`、`core_regression_test.sh` 全 PASS；单 kernel score/8 项 valid=1 不退化。若某项改动无测量收益或风险高，记录证据并放弃，继续下一项。

## s3（pending）：Metal 4 / 特性兼容性（高价值通用缺口）
**为什么次优先**：对使用现代 Metal 4 API 的 App 是“能否运行/是否丢弃 dispatch”的通用缺口，收益大且不依赖某个 workload。按真实需求优先级：
1. `dispatchThreadsWithIndirectBuffer` / indirect compute（当前日志显示 dispatch 被 dropped；相对独立，先补）。
2. binary archives / dynamic linking / visible function references（当前 translator 拒绝；影响现代游戏/创作 App）。
3. sparse texture/buffer mappings（`updateTextureMappings`/`copyTextureMappings`/buffer mappings 当前未实现）。
4. tile shading/imageblock、`setColorAttachmentMap`、suspension/resume render encoder（按需求评估）。
5. 建立 MPS/AIR 语料回归（卷积、FFT、矩阵乘、归约、直方图等），逐个修复 translator/管线模式；硬件不具备或不影响范围的 Tensor/RT/AV1/NVDEC/NVENC 不做。
每项先给兼容性缺口证据与测试，再实现；改动按需 `JOB_PLUGIN=1`/`JOB_NVK=1` + `JOB_REBOOT=1`。

## s4（pending）：资源管理、稳定性与长时压力
**通用性高（所有 App 都受影响）**：
- `kMaxMaps=4096`、`kMaxHostMem=1024` 等服务级上限可观测化/安全扩容；高水位告警。
- 2GB VRAM 下图像池/MSAA/大图像池 headroom、空闲回收、跨进程释放；降低 res3 私有 buffer 系统内存回退；不得恢复 tiled 图像 spill 到 sysmem。
- 异常退出/device lost 清理、VA 缓存/绑定/对象生命周期并发压力；长时压力（多轮 45 页/多进程/反复启动退出）零 panic、零 device lost、零泄漏。
- 用 `core_regression_test.sh`、`msaa_sysmem_fault_test.sh`、新增压力脚本验证；高风险改动必须 `JOB_REBOOT=1` 且带 `*_inflight` 标记。

## s5（pending）：剩余高通用 NAK/Translator 代码生成优化（低通用特化暂缓）
**已完成**：test122–134 的 10 个 NVK 补丁（`nvk-nak-pascal-{xmad,crs-punroll,addr-fold,imad-fuse,load-hoist,immhoist-cond,mulhi,jumpthread,mulu16,xmad-imm16}.patch`），记录见 `auto/TODO.md` §0-Historical、§69–§80 与 `auto/roadmap.json` s5 evidence。当前 full Geekbench 中位数自 test125 起基本在 28.8–29.6k 区间波动，说明继续做单 kernel 特化收益递减。
**仅保留高通用 pass**（每项必须先用 71-kernel corpus/微基准给出受影响 kernel 数、通用性估计与收益证据）：
- 通用 uniform/constant 地址与 load 优化、SM73+ 上游优化向 SM61 的安全移植；
- 通用 compute 控制流/寄存器压力/occupancy 优化（只有证明影响多数 kernel 时才做）；
- 通用 translator 正确性/模式支持（若在 s3 中未覆盖）。
**暂缓/不要提交**：低通用 workload 特化（affine load 地址折叠仅 2 kernel、sdiv-pow2 clamp 仅 3 处、convolve par_copy、test135 if-conversion/peephole 等），直到 s2–s4 完成且用户/路线图允许。

## s6（pending）：启动延迟、功耗与构建/测试效率
- headless recovery 当前 6 s（原 60 s），安全评估缩短至 1–2 s（保留兜底与回归）；空闲遥测/PTOP 刷新与 idle 温度（54–60°C）按需优化，记录但不冒险重建 S3 PM。
- NVK clean build 10+ 分钟：维护增量/构建缓存；完善基准重复/方差工具与快速/完整回归分层；保持 known-good 回滚、状态面板与文档同步。

# 回归要求
任何 translator/NAK/插件/kext 改动后，下一轮 job 至少运行：
- `bash scripts/metal_perf_bench.sh --devices 1`（目标 workloads 先行；里程碑跑 full `--devices 1,0 --repeat 3 --settle 10`）
- `bash scripts/face_detection_test.sh`（score>0、valid=1）
- `bash scripts/msaa_sysmem_fault_test.sh`
- `bash scripts/core_regression_test.sh`
- `bash scripts/status_docs_test.sh`
- 公共渲染/资源路径大改动按需加跑 `scripts/deck45_regression_test.sh`（非当前优化目标，仅防回归）。
job 设置 `JOB_TEST_TIMEOUT=420`（或按测试组合 600），汇总脚本最终输出 `RESULT OK`。

# 安全红线（必须遵守，test103/104 KP 教训）
- **禁止在 live kernel 上直接运行新的原始 RM escape/BIND/IOConnect 探测程序**（如自写 `bindprobe` 尝试 `NVA06F_CTRL_CMD_BIND` 任意 engineType/通道/VA）。test103 中此类探针在退出时于 `NVRMLegacyClient::clientClose -> NvRmFree -> NVDAResmanWeb` 触发 `kfree ... found in heap data.* @kalloc.c:2725` 内核 panic。
- **禁止通过直接 IOConnect/escape 创建或销毁裸 channel/ctxdma/memory 对象图（即使只是测试 BIND 白名单）**：test104 旧版 `bind_engine_guard_probe` 在 BIND 已被本地拒绝的情况下仍因退出时 `NvRmFree(h,h,h)` 客户端销毁崩溃（clientClose+0x55f）。只允许运行已审查的脚本（root-only `scripts/bind_engine_guard_test.sh`、既有 mtlprobe/nvmtltest/msaa 探针）；禁止自写新的原始 RM 对象图探针。
- test104 起 NVRMLegacy 在 `control()` 对 `NVA06F_CTRL_CMD_BIND` 做本地白名单校验（paramsSize==4，engineType 仅 `{0x1,0x9,0xa,0x13,0x1b}`），不要绕过或扩大该白名单。
- 如必须做可能影响 RM 状态的新探测/新 kext 路径：先加严格参数校验与失败清理保护，写清回滚；用 `JOB_REBOOT=1` 的 auto job 安装新构建后再测试，测试脚本必须带 `*_inflight` 防 panic 标记并先检查 panic/fault；出现 panic/标记残留立即停止该方向，写入 `AGENT_NOTES.md` 并 `touch auto/state/PAUSE`。
- 不要尝试 NVDEC/NVENC 硬件启用（test115 已确定性判定 MX250 GP108M SKU 无 NVDEC/NVENC 硬件，387 RM 行为按设计）；焦点是 Metal 性能、编译开销、稳定性与兼容性。

# 约束（必须遵守）
- 不要修改内部磁盘 EFI（自动化只允许通过 `auto` 工具的 `JOB_SYNC_USB_EFI=1` 同步 U 盘 EFI，且必须保留备份；内部 EFI 的 OpenCore-Mod 1.0.7 多系统配置由用户手动维护，自动化不触碰）。
- 不要修改 `scripts/rebuild_auxkc.sh` 绕过 AuxKC 重建流程；kext 安装和 AuxKC 必须通过 `/usr/local/sbin/nvauto-root`。
- 不要禁用/破坏 WiFi 自动重连；不要打印/泄露 `auto/wifi.env` 或任何凭证。
- 所有安装/重启都通过 `auto` 脚本进行，不要直接调用 sudo（除 `auto` 内部通过 helper）。
- 不要尝试用 TCC 弹窗/AppleEvents 授予权限或绕过安全提示；用无 UI 方案（命令行探针、CLI benchmark 等）。
- 修改 NVRMLegacy/NVAccel kext、NVK、或 NVMTLDriver 插件（含 translator dylib）：`JOB_REBOOT=1`；仅改测试/文档/脚本：`JOB_REBOOT=0`（内联执行）。工作区临时文件放 `tmp/`；所有历史备份/诊断放 `tmp/<testXXX>_diag/`。
- 不得直接用 `git reset --hard` / 覆盖用户文件；不要修改 `test/` 原始 PPTX；不要移动/删除系统 `/Library/Logs/DiagnosticReports` 原始 panic 报告（只可复制到 tmp）。
- 保持已知 good 栈可回滚；每轮 job 的 preboot 会自动备份当前 known-good；重大改动前把源码备份到 `tmp/<test>_diag/pre/`。
- 每轮最多提交 1 个 job；不要提问或等待人工确认；不要一次提交多个。

# 每轮工作流
1. 读取 `$RESULT_DIR/summary.json`、最新 `tmp/metal_perf_bench/` 结果、`auto/TODO.md` §0、`auto/roadmap.json`、`auto/state/AGENT_NOTES.md` 与相关日志/dump，先确认当前最高优先级阶段（当前为 s2 通用编译/管线/翻译开销优化）并选一个最小可验证问题；不要回到 s5 低通用特化。
2. 修改源码/脚本并在本机本地验证（编译/单元测试/目标 workload A/B CLI；不要直接 sudo 安装）；不要把未验证的改动推给重启测试。**开始工作时、每个重要阶段后、提交下一轮 job 或暂停前，必须更新 `auto/state/agent_progress.json`**（字段：`updated`、`doing` 具体正在测什么/改什么及关键数据、`next` 下一步准备做什么/要提交的 job、`details` 关键证据/文件列表）。不要写泛泛的“正在分析结果”。
3. 创建下一轮 job `auto/jobs/<新id>.job`（从 test135 起；不要直接写 `auto/jobs/pending/`，`nvauto submit` 会复制到 pending）：
   - kext/NVK/插件（或 translator dylib）改动：`JOB_BUILD`（构建并把产物放到 `$STAGE/...`）、`JOB_KEXT`/`JOB_NVK`/`JOB_PLUGIN`、`JOB_REBUILD_AUXKC`（按需）、`JOB_REBOOT=1`、`JOB_TEST="custom"` + `JOB_TEST_CMD`、`JOB_TEST_TIMEOUT`、`JOB_ACTION="agent"`、`JOB_AGENT_PROMPT="iterate"`、`JOB_MAX_BOOTS=1`（或 2）。
   - 仅测试/探针/文档：`JOB_BUILD=""`、`JOB_KEXT=""`、`JOB_NVK=0`、`JOB_PLUGIN=0`、`JOB_REBUILD_AUXKC=0`、`JOB_REBOOT=0`、`JOB_ACTION="agent"`、`JOB_MAX_BOOTS=1`。
   - `JOB_ENSURE_WIFI=1`、`JOB_WAIT_NVACCEL=1`、`JOB_READY_TIMEOUT=120`；`JOB_NOTES` 写清本轮假设、改动/备份路径、测试预期。
4. 运行（PAUSE 应已移除）：`FORCE=1 bash auto/bin/nvauto submit auto/jobs/<新id>.job --run`。提交/重启后本轮结束；重启 job 由 LaunchAgent 在自动登录后继续，postboot 完成后 `JOB_ACTION=agent` 会再次启动 headless Claude 继续下一轮。
5. 每轮结束前更新 `auto/TODO.md`、`auto/roadmap.json`（当前 s2 证据；阶段完成时切到 s3 in_progress 并按新顺序更新）、`NVIDIA_CAPABILITIES.md`（如适用）与 `auto/state/AGENT_NOTES.md`；诊断写到 `tmp/<testXXX>_diag/` 并在 NOTES 记录路径。若目标已达到、无进一步安全可做改动或遇到无法自动决定/高风险阻塞，写入 `AGENT_NOTES.md` 并 `touch auto/state/PAUSE` 停止循环。
6. 若需要回滚：`sudo -n /usr/local/sbin/nvauto-root rollback-known-good` 并记录（只能通过 auto/helper，不要直接 sudo）。

# 规则
- 优先级判据：**通用性（受益 App/内核范围）× 收益（耗时/兼容性/稳定性）× 风险**；优先做所有 App 都受益且实测收益大的任务；没有跨 App/多 kernel 证据的微优化不做或降级。
- 性能测量必须有前后对照（同一脚本、同一设备、target workloads 先跑，full bench 在里程碑跑）；至少 repeat3 中位数/方差，不看单次噪声。
- 优先保证可验证的最小改动；若修复后仍失败，保留日志并继续下一轮分析；不要重复已排除的实验（`NVMTL_TG_RESHAPE=0`、`NVMTL_NO_ORDER_BARRIER=1`、`NVMTL_NO_SPARSE_BUF=1`、`NVRM_610_BOOST=0/hold` 无显著变化）。
- 保持 `auto/TODO.md` 与 `auto/roadmap.json` 一致，方便状态面板查看；每轮同步 `agent_progress.json`。
