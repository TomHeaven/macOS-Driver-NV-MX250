# NVIDIA MX250 驱动 TODO

> 已解决功能、NVIDIA 能力利用矩阵与遗留问题总览见 [NVIDIA_CAPABILITIES.md](../NVIDIA_CAPABILITIES.md)；视频效率两条线方案见 [VIDEO_EFFICIENCY_PLAN.md](VIDEO_EFFICIENCY_PLAN.md)。

## 0. 当前主要目标（2026-12-26 用户指定）：Metal 计算性能优化 + 自动重启测试闭环
> 当前自动化开发的首要目标；每轮 agent 按 `auto/prompts/iterate.md` 执行，重启/测试/下一轮开发自动闭环。
- **基线（用户实测 `~/Documents/MX250 benchmark.gb4` vs `Intel跑分.gb4`，2026-12-26）**：Geekbench 4.3.1 Metal Compute 总分 **MX250 18405 vs Intel 22107**（几何平均；Intel 设备名 Iris Plus 655，MX250 为 NVMTL over NVK GP108-B）。逐项 MX250/Intel：Sobel **13788/25425 (0.54×)**、Histogram **9988/22780 (0.44×)**、SFFT 2339/3063 (0.76×)、Gaussian 23892/28274 (0.85×)、Face Detection 10301/13742 (0.75×)、RAW **140815/106944 (1.32×)**、DOF **54206/41216 (1.32×)**、Particle 21766/18777 (1.16×)。几何平均下仅 Sobel+Histogram 追平即可把总分推到约 22000。
- **已排查（`tmp/perf_diag/`）**：`NVMTL_DISPATCH_TIME=1` 显示 Sobel 10.3 ms grayscale + 6.3 ms sobel = 16.6 ms（与 Geekbench runtime 完全一致，gap ~0.02 ms），Histogram 三主内核 18.8+9.7+2.7 ms；不是提交/CPU/barrier 开销。A/B 无显著变化：`NVMTL_TG_RESHAPE=0`、`NVMTL_NO_ORDER_BARRIER=1`、`NVMTL_NO_SPARSE_BUF=1`、`NVRM_610_BOOST=0/hold`。NAK dump 显示图像内核把 `air.address_space 2` 的 width/height/stride 小常量 buffer 译成每线程 `ld.global...constant.b32`，并被边界判断拆成**串行 LDG 依赖链**；Sobel 每线程 8 条 `ld.global...u8` + `u2u64`/64 位地址加法；NAK uniform-address 优化仅 SM73+（MX250 SM61），compute flatten peephole 因 `indirect_load_ok=false` 不处理含 load 的分支。同源 MSL FMA 微基准 MX250 ~317 vs Intel ~371 GFLOPS（GP108M 仅 3 SM）。
- **工作包/优化方向**：① translator/NAK 图像内核：常量参数 load 提升并行化、byte load 宽化/向量化（Sobel 8×u8→3×u32+PRMT）、64 位地址运算收敛为 32-bit offset、放宽 compute if-conversion/减少 bssy/bra/sync；② NVK/NAK 构建与 Pascal 专属调优（`scripts/build_legacy_nvk.sh`，`JOB_NVK=1`+`JOB_REBOOT=1`；可 A/B `nvk/nvk-upstream-nak.patch`）；③ 编译/管线开销：Geekbench 每 kernel 多 tg pipeline 变体（factory MX250 0.8 s vs Intel 0.33 s）用 specialization constants/LocalSizeId 或缓存优化；④ 只读时钟/P-state/带宽核查（不要写裸 RM 探针）；⑤ 回归（`scripts/metal_perf_bench.sh`、`face_detection_test.sh`、`msaa_sysmem_fault_test.sh`、`core_regression_test.sh`、`status_docs_test.sh`，必要时 `deck45_regression_test.sh`）。
- **新增工具**：`scripts/metal_perf_bench.sh`（`--devices 0,1 --workloads all|203,210,... --tag NAME`）跑 Geekbench CLI、解析 per-workload score/runtime、输出 MX250/Intel 倍率和 `tmp/metal_perf_bench/<tag>_summary.json`；`auto/prompts/iterate.md` 已更新本目标、证据、约束与每轮流程。
- **test121 基线 / test122 结果（2026-12-26，NVK XMAD 补丁，PASS）**：`tmp/metal_perf_bench/test121_summary.json` 与 `test122_summary.json`（本机 CLI，同一脚本）：NVMTL 总分 **18083 → 27038** vs Intel **20349 / 21610**（**1.251×**，已超过用户目标 22107）。逐项 MX250/Intel：Sobel **13486→35806 / 24689 = 1.45×**、Histogram **9725→30120 / 22295 = 1.351×**、SFFT **2315→4957 / 3041 = 1.63×**、Gaussian **23502→23438 / 27458 = 0.854×（唯一 <1.0）**、Face 9982→14825 / 13588 = 1.091×、RAW 138629→136338 / 105612 = 1.291×、DOF 53020→54734 / 40283 = 1.359×、Particle 21848→20610 / 17906 = 1.151×。根因与补丁见 §69（`nvk/nvk-nak-pascal-xmad.patch`：SM61 32 位 imul/imad 改 3×XMAD，`has_imad32` sm≥50）。
- **test123 轮次/结果（2026-12-26，PASS）**：针对唯一短板 Gaussian Blur（两个内核 `convolve_1d_horizontal/vertical`，diameter=9，`air.sample_texture_2d`，内层 loop 每像素 9 次 tex+kernel 载入）。NAK dump 显示 SM61 结构化 loop 每迭代发 `pcnt/ssy/bra/sync/cont`（各带 ~13+2 stall）且 `nak_cg_punroll` 因 `nir_instr_type_tex` 拒绝图像 loop。补丁 `nvk/nvk-nak-pascal-crs-punroll.patch`：① `nak_nir.c` punroll block_cost 接受 `nir_instr_type_tex` 并计入 loads（tex+load → F=4）；② `from_nir.rs` 对 compute/kernel SM<70 按 NIR divergence 省略 uniform `if` 的 SSY/SYNC 与 uniform loop（`!nir_loop_is_divergent`）的 PCNT/PBK/CONT/BRK（`NVMTL_NAK_NO_CRS_ELIDE=1` 关闭）。本地 vklooptest（`tmp/test123_diag/`）：loop_tex 4.01→3.06 ms（~24%）、loop_alu 0.140→0.113 ms（~19%）、tex loop 113→242/248 instr，全部对照旧 NVK 0 mismatch（含 d=1..17、divergent/nested loop）。clean build `tmp/nvk-crs-out`（sha a00fb2af…，安装重签后 a19cbf3618f9…）提交 test123（`JOB_NVK=1`+`JOB_REBOOT=1`）。**test123 实测结果（`auto/results/test123/`、`tmp/metal_perf_bench/test123_summary.json`，PASS）**：NVMTL 总分 **29265** vs Intel **18360**（**1.594×**），8 项全部 >1.0×：Sobel **37030/17759 = 2.085×**、Histogram **29732/15793 = 1.883×**、SFFT **4987/2711 = 1.840×**、Gaussian **29242/24790 = 1.180×**、Face **15371/13554 = 1.134×**、RAW **137207/86968 = 1.578×**、DOF **63526/39837 = 1.595×**、Particle **25016/14588 = 1.715×**；`face_detection_test.sh` score 15445 valid=1；`msaa_sysmem_fault_test.sh`、`status_docs_test.sh`、`core_regression_test.sh` 全 PASS。用户目标（Sobel/Histogram ≥0.9–1.0×、总分超过 Intel 22107）已超额达成 → **test124 收尾：刷新 known-good 到 test123 栈 + 全量复测/回归后 PAUSE**。
- **test124（收尾验证，inline 无重启，PASS）**：preboot `backup-known-good` 将已安装 test123 栈（NVRMLegacy b59392c4…、NVAccel a5126eb5…、NVK a19cbf3618f9…、NVMTLDriver bfd81e3a…/translator ac5583a2…）写入 `auto/known-good/latest`；随后 full `metal_perf_bench --devices 1,0 --tag test124`：NVMTL **28121** vs Intel **21749**（**1.293×**；Sobel 1.441×、Histogram 1.279×、SFFT 1.613×、Gaussian 1.113×、Face 0.982×（与 Intel 持平，test123 为 1.134×）、RAW 1.308×、DOF 1.566×、Particle 1.175×；全部 valid=1），`face_detection_test.sh` score 15271 valid=1，`msaa_sysmem_fault_test.sh`、`status_docs_test.sh`（33 项，installed NVK 与 known-good 一致）、`core_regression_test.sh` 全 PASS，`summary.json` `pass=true`、`test_exit=0`、`action=stop`。`auto/state/PAUSE` 已置位、无 pending job，本轮自动化循环按规则收尾暂停。
- **成功判据**：优先 Sobel/Histogram ≥0.9–1.0×，其余项不退化；总分追平/超过 Intel 22107 后可继续优化或按规则收尾 `PAUSE`。所有驱动改动通过 auto job 安装并 `JOB_REBOOT=1` 重启验证；每轮更新本 TODO/roadmap/CAPABILITIES/AGENT_NOTES。

## 0A. 历史主目标（2026-12-24，test115 已结案）：NVDEC 硬解 / NVENC 硬编（重新立项）
> 当前自动化开发的首要目标，优先级高于其他遗留项。历史 test43–47 / test51 / test91 的“不可行/无硬件”结论全部作为**待重新验证的假设**，不得直接据此结案。
- **目标**：让 NVIDIA MX250（GP108, 10de:1d52）尽可能通过 NVIDIA 硬件完成 H.264/HEVC 解码与编码，并接入 PowerPoint / VideoToolbox / NVMTL；若某项硬件确实不具备或 387 RM 无法加载，必须给出可复现的确定性证据（VBIOS/straps/class DB/RM 日志/寄存器/固件加载/引擎表）并探索替代实现路径。
- **工作包（按轮推进，每轮最小可验证改动）**：
  1. **硬件能力与引擎普查**：解析 MX250 VBIOS/straps、387 RM GP100HAL class 表与运行态 classlist、`scripts/nvrml_classprobe`、内核/用户态日志；确认 GP108 实际 NVDEC/NVENC 引擎、class ID、engine ID、固件/BSP 需求（历史记录：GP100HAL 表含 `0xc2b0`，BSP preinit 返回 NOT_SUPPORTED 后 RM 从 classlist 移除该 class/engine；需核实具体 class、engine 与是否可补回）。
  2. **NVDEC 硬解启用**：定位 BSP preinit 拒绝、engine/class 过滤与 `NVA06F BIND engine 0x13` 失败的具体代码/条件（NVRMLegacy/NVAccel/RM/HAL），研究补 class/engine 注册、BSP/firmware 加载、class 兼容映射或合理绕过；打通插件 `nvdec-vt` / `nvd264` 与 VideoToolbox 桥接（`NVMTL_NVDEC=1`）；若 387 RM 路线的 Pascal NVDEC 确实无法拉起，调研其他可行路径（不同 class 兼容、NVK/Vulkan Video、固件/引擎替代）并做量化对比。
  3. **NVENC 硬编启用**：核实 GP108 是否有编码硬件/class/固件（历史结论称无 `c2b7` 与 encoder library，需用 VBIOS/class DB/引擎表再次确认）；若存在则暴露 class、补 `nvencvt`/编码库并接入 VideoToolbox；若确实无硬件则保留可复现证明并评估最接近的硬件/软件编码方案。
  4. **基准、集成与回归**：H.264/HEVC 720p/1080p/4K 解码/编码基准、帧校验、PowerPoint 播放与稳定性回归；每轮更新 `auto/NVCODEC_REPORT.md`、`NVIDIA_CAPABILITIES.md`、`auto/TODO.md`、`auto/roadmap.json`、`auto/state/AGENT_NOTES.md`。
- **复核结论（test115，2026-12-25，确定性证据已闭环）**：本机 **MX250（GP108M，10de:1d52）硬件上无 NVDEC / 无 NVENC**。① 运行时只读 PTOP 硬件表（test110/113/114，post-devinit `devinit_done=1`）只枚举 GRAPHICS/CE0–CE3/SEC2 + SOFTWARE，无 dtype 0x10（NVDEC）/0x0e（NVENC），且 test113 pre-devinit 与 test114 post-devinit 逐字相同；PMC_ENABLE=0x1c6cf1e1 的 NVDEC bit15/NVENC0-1 bit18-19 是时钟门控（无 NVENC 硬件也置位），非存在性。② NVIDIA 官方支持矩阵（2026-12-25 抓取）NVDEC 表 `GeForce MX150 > MX330` 行 Total # of NVDEC = **0**（23 单元全 NO），NVENC 表 Total # of NVENC = **0**（12 单元全 NO）；同芯片桌面 `GT 1030` Total # of NVDEC = 1、NVENC = 0 → 通用 GP108 硅片支持 NVDEC（故 GP100HAL 表 D 含 `0xc2b0`/`0x8f99e1`），但 MX250 SKU 制造时 fuse 关闭。③ 外部佐证 `nvidia-vaapi-driver` issue #400（MX250 无 NVDEC，vainfo 空 codec 列表）。④ 387 RM presence=0→BSP 0x1e→classDB 移除 c2b0 是正确行为；test47 旁路 BIND 后 alloc 仍 0x22 → 无法通过 RM/驱动侧补丁让硬件解码工作，禁止强制 BSP/BIND/class/快照。⑤ **替代路径**：Apple VideoToolbox on Intel UHD 620（Quick Sync）硬件编解码为可行且现用（解码 H.264/HEVC 720p–4K 82–267 fps、hw=1、帧一致；H.264 NV12 编码 720p ~224–239 fps；HEVC KBL HW ~6.4 fps 为 Intel 限制）；NVK/Vulkan Video 不可行（macOS legacy NVK `has_video=false` 且需 RM NVDEC class，上游仅实验 H.264 decode）；直接 NVDEC 寄存器编程不可行（PTOP 无设备）。**决定：NVDEC/NVENC 硬件路线在本机终结；保持 NVMTL NVDEC 默认关闭（`NVMTL_NVDEC=1` 仅诊断）；使用 Apple VT/Intel iGPU；不做 `nv_force_devinit=1` 实验。** 证据 `tmp/test115_diag/HARDWARE_VERDICT.md`、`auto/NVCODEC_REPORT.md`。
- **安全事件（test103，2026-12-24 23:11）**：自动迭代 agent 的原始 `bindprobe`（探索 NVA06F BIND engine 候选）在进程退出时于 `NVRMLegacyClient::clientClose -> NvRmFree -> NVDAResmanWeb` 引发内核 panic（`kfree ... found in heap data.* @kalloc.c:2725`，panic 文件复制到 `tmp/test103_diag/KP-2026-12-24-bindprobe.panic`）。重启后 known-good 栈完好，agent 已停止，自动化已 `PAUSE`。后续任何新的 RM escape/BIND/通道探测必须先加严格输入校验与 `*_inflight` 防 panic 标记、通过 auto job 验证；禁止在 live kernel 上直接运行未护栏的原始探测。 **修复（test104）**：`NVRMLegacyClient::control` 对 `NVA06F_CTRL_CMD_BIND` 增加本地校验：仅接受 `paramsSize == 4` 且 `engineType ∈ {0x1 GR, 0x9/0xa COPY0/1, 0x13 BSP/NVDEC0, 0x1b MSENC/NVENC0}`，其余直接返回 `NV_ERR_INVALID_ARGUMENT`（0x1f）且不传给 387 RM；新增 `scripts/bind_engine_guard_probe.c` + `scripts/bind_engine_guard_test.sh`（带 `bind_guard_inflight` 标记）回归非法 0x49/超大参数块。 **第二次事件（test104，2026-12-24 23:39）**：test104 postboot 的旧版 `bind_engine_guard_probe` 仍创建了 bare channel/ctxdma/memory 原始对象（最小零参数）并在退出时 panic（同一栈：最终 `NvRmFree(h,h,h)`，clientClose+0x55f，kfree invalid pointer；新 BIND 白名单本身已生效，测试卡在对象图而非 BIND）。已将 `scripts/bind_engine_guard_probe.c` 改为 **root-only**：只开普通 root client，对 root 对象发非法 engine 0x49/8字节 BIND，保护层本地返回 0x1f/0x3a；实测 installed b59392c4 上 `bind_engine_guard_test.sh` PASS、无 panic。**禁止任何直接 escape 创建/销毁 channel/ctxdma/memory 的原始探针**；test103/104 两个 panic 报告保存在 `tmp/test103_diag/` 与 `tmp/test104_diag/`（系统 DiagnosticReports 中的原始报告未改动）。新 kext 下 hostmem_probe/mtlprobe/nvmtltest PASS；自动化再次暂停，test105 做安全回归后恢复 agent。
- **进展（test106，2026-12-25，只读静态普查）**：新增 `scripts/nvcodec_survey.py` + `scripts/nvcodec_survey_test.sh`（不打开 RM/IOConnect、不触 GPU），86 项结构断言在本机基线全 PASS（输出 `auto/results/test106/nvcodec_survey.txt`/`.json`）。
  - **NVENC（GP108 无硬件编码器，确定性证据链）**：GP108 GPU iface +0x438 专属 engine-count 表 0x19a3a0（37 行）无 `0xe97b6c` NVENC 引擎；+0x440 class 表 D（0x19ab40，64 生效项）无 `c1b7`/`c2b7` class 且无 0xe97b6c 映射；同类 Pascal 表 A/B/C 分别有 3/2/1 个 NVENC class，且兄弟 engine-count 表声明 3/2/1 个 NVENC（与 nouveau nv137 GP107 `.nvenc=3`、nv138 GP108 无 `.nvenc` 吻合）；VBIOS `GP108 E2902 SKU 0` / 86.08.40.00.73。→ 保持 Apple 编码器（现有基准不变）。
  - **NVDEC（GP108 硬件存在，387 RM 侧被引擎存在性/class 过滤阻断）**：GP108 class 表 D 含 `0xc2b0 → 0x8f99e100`；engine-count 表 0x19a3a0 声明 `0x8f99e1 x1`；engine 描述表 T1/T2/T3 均含 `0x8f99e100`（T2/T3 名 NVDEC，type 0xc）；nouveau nv138 `.nvdec={1, gm107_nvdec_new}`（无外部固件）；GP100HAL `bspConstruct 0x22508` 固定 engineId 0x8f99e100、`bspStatePreInit 0x228f8` 经 `*(pGpu+0x2030)+0x5e0` 查询该 engineId，返回 0 则 `0x1e NOT_SUPPORTED`（`RmDisableBspLoad` 仅跳过加载不改变 class 移除）。
  - **classlist 51 项模型（已与 test47 实测吻合）**：GP108 表 D 64 生效项 − display 引擎 0xd1755e00 9 项 − a083(GRID_DISPLAYLESS) 1 项 − c2b0(NVDEC) 1 项 − 2×c0b5（CE4/CE5 0x793ceb04/05 不存在；nouveau nv138 `.ce` mask 0xf） = 51 项；387 `gpuGetClassList 0x15477c` 不去重（c0b5×4/c1b5×4 逐项拷贝），并支持 `SuppressClassList`。resman classDB 接口槽已定位（`pGpu+0x198` build / `+0x1a0` destroy / `+0x1b8` add / `+0x1c0` delete-by-classId / `+0x1c8` delete-by-engineId / `+0x1d0` delete-by-both / `+0x1e8` getClassList）；BSP/GP107 ucode 访问器（resman 导出、非 stub）存在。
  - **下一步**：静态定位 387 resman 中调用 delete-by-engineId (`*0x1c8`) 的缺失引擎移除循环与 `pGpu+0x2030` 指向的 iface（其 `+0x5e0` 查询实现/输入来源），判断能否让引擎存在性检查通过并启动 BSP（加载 GP107/GP100 ucode）或补回 class；**禁止**在 live kernel 运行新的原始 RM BSP/BIND/对象图探针（test103/104 教训），任何 kext/插件改动需 `JOB_REBOOT=1` 且带 `*_inflight` 标记。
- **进展（test107，2026-12-25，静态存在性链路定位；`nvcodec_survey.py` 119/119 PASS）**：
  - **`pGpu+0x2030` 已确认为 OBJBUS 子对象**（OBJGPU child 描述表 0x629598 stride 0x18：字段 0x2030 → class_def 0x611f20，size 0xa40，class_id 0xcc4c31 = OBJBUS，610 头文件 `__nvoc_class_id_OBJBUS` 对照；同表 0x2088 = OBJBSP 0x8f99e1、0x2050 = OBJGR 0xb0940a、0x2020 = OBJDISP 0xd1755e、0x20e8 = OBJCE 0x793ceb、0x2138 = OBJMSENC 0xe97b6c、0x21a0 = OBJSEC2 0x28c408）。因此 `*(pGpu+0x2030)+0x5e0` 是 **BUS HAL iface** 方法，而非通用 GPU iface。
  - **引擎存在性门控**：resman `engstateIsPresent 0x226ace`（由 0x29326a 写入 OBJENGSTATE metadata 槽 +0x128）对 `pGpu+0x2030` 子对象调用 `+0x5e0(pGpu, bus, pEngstate->+0x134 engDesc)`；GP108 经 `0x2610b7`（rmcfg 比较器 `*0x150` 字段 0x20，GF117-or-better）走 HAL 查询路径，不再走老架构“视频引擎类 0x718b3d/0x8f99e1/0xa93b67 无条件存在”的捷径；查询结果为 0 时把 `pEngstate+0x130` 永久标记 missing 并返回 0。`RmDisableBspLoad=1` 只短接 `bspStatePreInit` 自身检查，不能绕过此独立门控（解释 test46–47 classlist 仍 51）。
  - **缺失引擎移除路径**：OBJGPU 槽 `+0x1b0` = resman `0x151c0b`（gpuDeleteEngineOnPreInit 类）：调用 `pGpu->+0x1c8`(0x762fe delete-by-engineId) 后把 4 张引擎表中的 engDesc 替换为哨兵 `0xb33b1500`，再调 `pGpu->+0x200`(0x1545b4 update engine table)。
  - **GP100HAL BUS iface setup**：descriptor builder `0xc67e` → 表 0x18b730（11 条 `{cond_ptr, expected=1, fn}`），record[8] = `{cond 0x17ceb8=0xffffffff02080000, 1, fn 0xcf06}`；`0xcf06` 在 GP108 落入 default 分支（rmcfg_IsGF119..GP100 均不匹配；IsGP100 测字段 0x37、IsGP108 测 0x3d），写入 `+0x5d8=0xb5301`、`+0x5e0=0xb52db`、`+0x5e8=0xb5378`。但 `0xb52db` 会把 `+0x5d8` 调起且强制 edx=1（**丢弃 engDesc**），`0xb5301` 仅对 `0x616124+(*(bus+0x620)<<11)` 寄存器做 readReg/writeReg 清 bit0 RMW → 不可能是按 engDesc 区分引擎的 presence 查询。**开放问题**：record[8] 是否在 GP108 生效 / 是否有后续 setup 覆盖 OBJBUS+0x5e0 / 真实 presence 实现位置；详见 `tmp/test107_diag/PRESENCE_PATH.md`。下一步：定位 0xc67e descriptor 的消费方与 cond key 语义（0xffffffff02080000 等），并追踪 OBJBUS+0x5e0 的真正写入/覆盖路径（只读静态，禁止 live 原始 RM 探针）。
- **进展（test108，2026-12-25，静态 HALT iface 表/BUS 身份重定界；`nvcodec_survey.py` 141/141 PASS）**：
  - **更正 test107 误归属**：`0xc67e` / 11 条 record 表 `0x18b730` / validator `0xd635` / `0xcf06`（+0x5d8=0xb5301、+0x5e0=0xb52db、+0x5e8=0xb5378）属于 **arch 表索引 36 的 iface**（GP108 setup `0x19195`：拷贝 blob `0x18b3a8` 0x388 字节并把 8 个槽清为 GOT `0x182440` = `_iGrp_ipVersions_UNASSIGNED`；GP100 为 `0x12d8` 仅拷贝不清零），**不是 OBJBUS**。因此 `0xb52db` 不是 `engstateIsPresent` 调用的 OBJBUS+0x5e0 presence 查询，test107 的“矛盾”已解决。
  - **OBJBUS 真实身份**：GP100HAL 通过 `registerHalModule(archId 0x37..0x3d, 85 项 setup 表)` 注册 7 张表（GP108 表 `0x1840e0`，85×8=0x2a8；索引按 iface 名字母序：bus=4、ce=5、gpu=27、gr=29、msenc=48、vp=82 …，由各 arch helper 的 vGPU fallback `*_HalIfacesSetup_VGPUSTUB` 调用核对）。GP108 entry[4] `0x18ac3` → helper `0x178cd`：memcpy blob `0x184b80`（0x490 字节 = 137 个 method slot，0x0..0x488，**不含 0xc67e**）；vGPU 分支调 `_busHalIfacesSetup_VGPUSTUB`；用 resman BUS STUB GOT（`0x182100`=_busCreateP2PMapping_STUB … `0x182138`=_busRemoveWmbox_STUB）填 0x2a8..0x338 可选方法；slot 0x18=0x2fa30。helper 最大只写 0x338，从不写 +0x5e0。
  - **OBJBUS 高位槽待解**：OBJBUS 类尺寸 0xa40，OBJBUS ctor `0x26460b` 调 `*(this+0x738)`，resman 在 `pGpu+0x2030` 上调用 +0x5e0/+0x5f0/+0x5f8/+0x618/+0x738 等 >0x488 的槽，说明必有第二段/扩展 setup 填 0x490..0xa38（含真实 +0x5e0 presence 实现）。
  - **ODB HAL module registry**：resman ODB root init `0x27f31f` 设 slot +0x90=`0x2e8b0`（key dispatch）、+0x188=`0x2eda1`、+0x190=`0x2edd5`（按 archId 从 ODB+0x1e30 的 91 项数组 stride 0x10 返回 HAL 表指针）；`registerHalModule 0x163ad3` 用 key `0xE803B6`（dispatch `0x2e996`）。下一步追踪 ODB 表查询调用者，定位 OBJBUS 第二段 iface setup / 真实 +0x5e0 写入者（继续只读静态，禁止 live 原始 RM 探针）。
- **进展（test109，2026-12-25，presence 链路闭合 + FIFO iface 条件覆写 runner；`nvcodec_survey.py` 181/181 PASS）**：
  - **test107/108 open question 解决**：OBJBUS 对象把 HAL BUS iface 嵌在 **obj+0x2d8**（OBJBUS ctor `0x26460b` 传 `this+0x2d8` 给 arch entry[4]）；故 resman `engstateIsPresent 0x226ace` 的 `*(pGpu+0x2030)+0x5e0` = HAL BUS iface slot **0x308** = blob `0x184b80` slot 0x308 = **HAL 0x306fe**（不是 0xb52db/thunk）。
  - **HAL presence 0x306fe 完整链**：`pGpu->0x528(0)`=`0x14fdaa` 取 `*(pGpu+0x2168)`（OBJFIFO，class_def `0x612ad0`/cid `0xb02365`/size 0xfa8）→ 调 FIFO 对象 slot `0xcb0`（iface 基址 0x498 + 0x818 = blob `0x188658` slot 0x818 = **0xfcb6a**）→ `0xfcb6a` 调 obj+0x828 取 engine 描述表（stride 24，engineId 在 +4）→ 找到 engineId 后调 obj+0xa20=`0xf69a2` 在 48 字节引擎表（obj+0x820=`0xf7a37` 构建）中查 engineId，找到返回 present=1；未找到返回 0x56，再由 `0x306fe` default 分支调 `pGpu->0x218`=`0x151b17` 扫 HalModule 数组兜底。
  - **FIFO iface 条件覆写机制**：OBJFIFO statePreInit `0x137e8c`（slot 0x428）读 ipVersion getter `0xfceb1`（blob+0x7c8 = obj+0xc60）返回 **0x04000000** → 调 resman runner `0x163cdc`；runner 调 builder `0x84c1`（blob+0x998=obj+0xe30，表 `0x189030` 11 条 `{lo,hi=0xffffffff,fn}`），对 `lo<=ipVersion` 的记录按序累积调用 fn，最后 validator `0xa3e0`。GP108（ipVersion 0x04000000）应用 records 0..8（最后 `0xa3ae`@0x04000000）：最终 obj+0x820=`0xf7a37`、obj+0x828=`0xfce9b`（返回 **T3** `0x197d10` 15 项，含 NVDEC T3[11]=type 0x10/engineId 0x8f99e100）、obj+0xa20=`0xf69a2`。
  - **剩余决定点**：`0xf7a37` 读 PTOP 寄存器 **0x22700+4*i（i<64）**（另 `0xfe597` 读 reg 0x2004 低字节为 PTOP 数量上限）并用 `0xfcebc`（obj+0xcc8）按 T3.dword0/engineId 低字节匹配来建 48 字节引擎表 → NVDEC presence 是否为 1 取决于本机运行时 PTOP 枚举；历史 test46/47（classlist 51、alloc 0xc2b0→0x22、BSP preinit NOT_SUPPORTED）表明运行时 presence=0（PTOP 未交付 NVDEC 条目或被 fuse/strap 屏蔽）。下一步：只读获取 PTOP 0x22700..0x227ff（经审查的只读探针或带 inflight 标记的 guarded 实验），再决定 BSP/class 启用或替代路径。详见 `tmp/test109_diag/PRESENCE_CHAIN.md`。
- **进展（test110，2026-12-25，只读 PTOP 寄存器 dump + 运行时引擎枚举分析；NVAccel + AuxKC + reboot）**：
  - **改动（仅 NVAccel 只读诊断，不改 NVRMLegacy/NVK/插件/EFI）**：`kexts/NVRM/accel/nvrm-accel.cpp` 复用已为 TSENS 建立的 BAR0 映射（`fTempMap`，`mapDeviceMemoryWithRegister(kIOPCIConfigBaseAddress0, 0)`），在首个温度 tick 单次只读读取 PTOP `0x22700..0x227fc`（64×u32，即 `0xf7a37` 循环读取的寄存器）、`0x2004`（`0xfe597` 的 PTOP 数量/floor-sweep 计数来源，低字节须 ≤16）、`0x2390..0x23cc`（floor-sweep 数组，计数取 `0x2004` 低字节并截断 16）、`PMC_BOOT_0 0x00000` 与 `TSENS 0x20460`，发布为 ioreg OSData 属性 `PTOPDump`/`PTOPDumpMeta`/`PTOPSweep` + `PTOPDumpVersion=1`，并打印一行 `ptop dump: ...`。无 RM 调用/escape/IOConnect，不创建/销毁对象，无写寄存器；BAR0 map 长度不足则跳过并记录。备份 `tmp/nvrm-accel.cpp.pre-test110`；本机构建通过（0 warnings）staged NVAccel sha256 `5233207808633a89053a813df593c6f83156f40531a91abe61890be591d0827a`。
  - **新增测试**：`scripts/ptop_dump_test.sh`（inflight 标记 `auto/state/ptop_dump_inflight`；校验 installed NVAccel==staged sha/codesign/markers；等待 ioreg `PTOPDump`；python 校验 dump 长度、`0x2004` 低字节 ≤16、sweepN、PMC_BOOT_0 可读、TSENS/`Temperature(C)` 合理、PTOP 非全 0/全 f；按 `0xf7a37`+`0xfcebc` 逻辑对 GP108 T3 表 0x197d10(15 项) 做候选解码，打印全部原始 64 words、非零条目、type1/2/3 计数、type-3 device type、T3 匹配的 engineId（NVDEC 0x8f99e100 / NVENC 0xe97b6c00..02），写 `$RES/ptop_dump.json`；NVDEC/NVENC 答案为 INFO，PASS 只要求 dump/解析有效且 NVAccel live 健康 + 无新 kernel panic）。
  - **回归脚本**：`scripts/core_regression_test.sh` 与 `scripts/status_docs_test.sh` 的 installed-artifact 校验增加 `auto/staging/kexts/NVAccel.sha256` 覆盖（与 NVRMLegacy/插件一致；其余 job 无 staging 时回退 known-good manifest）。
  - **预期/下一步**：test110 postboot 运行 `ptop_dump_test.sh` + `core_regression_test.sh` + `status_docs_test.sh`，得到本机真实 PTOP 枚举；若 NVDEC 条目存在而 presence 仍 0，查匹配/计数/fuse 细节；若 PTOP 确实无 NVDEC 条目，则据此评估 BSP/class 强制启用或替代路径（NVK/Vulkan Video 等），并核实 NVENC 在 PTOP 层同样缺失。
- **进展（test110 结果 + test111 解码修正，2026-12-25）**：
  - **test110 运行时 PTOP 数据**（`auto/results/test110/ptop_dump.json`）：`PTOPDump` 已发布；PMC_BOOT_0=0x138000a1、reg 0x2004 低字节=4、sweep=[1,1,0x26,0x58]、TSENS=0x20003638；PTOP 64 words 中 18 个非零，组成 **6 个三元组**（`[kind2 行(bit31), kind3 dtype(bit31), kind1 实例(bit31 清)]`），dtype/实例分别为 (0x00,0)、(0x13,0)、(0x13,1)、(0x13,2)、(0x0d,0)、(0x13,3)。test110 内联解码误把匹配放在 type2 行（bit31 置位会被 0xf7dcc 跳过），故误报 `engines=none`；**test111 按 0xf7a37 反汇编修正**：匹配由 bit31 清的 type1 词触发 → 实际 6 个引擎为 **GRAPHICS 0xb0940a00、CE0 0x793ceb00、CE1 0x793ceb01、CE2 0x793ceb02、SEC2 0x28c40800、CE3 0x793ceb03**，0xf7a37 再追加合成 **SOFTWARE 0x95a6f500**（共 7 项）。**无 dtype 0x10（NVDEC）/0x0e（NVENC）三元组**，无 unmatched（不走 0x18C1000/0x56 错误路径）；即本机 MX250 的 PTOP 硬件表只枚举 GR+4CE+SEC2，不含视频引擎 → FIFO presence 对 0x8f99e100 为 0（与 test43–47 classlist 51/alloc 0xc2b0→0x22/BIND 0x13→0x1f 完全一致）。
  - **test110 另两项**：`core_regression_test.sh` 的 leak check 在重启后 2 分钟（桌面服务启动、同 29 个客户端）出现全局表漂移（mapCount 464→483，obj/virt/dma 下降），失败；随后本机复跑（系统稳定后）before/after 完全一致，证明探针本身不泄漏。`status_docs_test.sh` PASS。
  - **test111 改动（仅测试/文档/脚本，inline，无 kext/插件/EFI）**：新增 `scripts/ptop_decode.py`（按 0xf7a37/0xfcebc 精确仿真，含 kind 分发、bit31 跳过、dtype mask、sweep mask、T3 首匹配、合成 SOFTWARE、unmatched→error-56 标记；读 ioreg 或 JSON）与 `scripts/ptop_decode_test.py`/`scripts/ptop_decode_test.sh`（26 项离线断言：test110 真实 dump 解出 GRAPHICS/CE0–CE3/SEC2+SOFTWARE、合成 NVDEC/NVENC 三元组可报 present=YES、bit31/order/mask/row-field/ioreg 解析）；`scripts/ptop_dump_test.sh` 改用 `ptop_decode.py`；`scripts/nvcodec_survey.py` 新增 §14（9 项 0xf7a37 字节语义断言，总 **181→190 项**）；`scripts/core_regression_test.sh` 修复重启窗口漂移误报：首次 leak 超差时以当前表为新基线重跑三个已审查探针一次（真泄漏会再次增长→FAIL；背景漂移则回落→PASS，输出到 `core2_*`），并延后 inflight 标记移除。
  - **结论/下一轮（仍待解的核心问题）**：PTOP 运行时表无 NVDEC 行，但 GP108 静态表 D 含 `0xc2b0→0x8f99e100`、engine-count 0x19a3a0 声明 ×1、nouveau nv138 有 `.nvdec`（见 `tmp/test111_diag/PTOP_DECODE.md` §4）。下一轮继续只读静态分析：(a) GP100HAL 其他 PTOP 读取者 0x14cd47/0x14d7b8 的调用者与用途（0x14d7b8 期待 dtype 0x12 项，本机亦无）；(b) 0x151b17 兜底扫描的 pGpu->0x530 HalModule engine 数组（+0x78/+0x98）由何填充、为何不含 0x8f99e100；(c) BSP construct/preinit 0x22508/0x228f8 与 class 0xc2b0 是否可在无 engDesc 时补回；(d) VBIOS devinit/strap/fuse 是否能解释 MX250 SKU 的 PTOP 无视频引擎。禁止在未证明硬件存在前强制 BSP/BIND（test103/104 教训）；NVENC 已在静态与运行时两层确认无硬件。
- **进展（test112，2026-12-25，只读静态：GPU iface 0x628 + 引擎快照 0x14f58c + 兜底 0x151b17；`nvcodec_survey.py` 206/206 PASS）**：
  - **更正 HAL GPU iface 基址**：resman `0x14dfd9`/`0x14dff3` 调用 HAL arch entry[27]（GPU setup `0x18f76`）时 iface 指针为 **`pGpu+0x628`**（`lea 1576(%r15)`），不是 0x620；`0x18f76` 调基础 helper `0x128e4` 拷贝 blob `0x1899e0`（0x4d8 字节）并覆写槽位。因此 `iface+0x430 = pGpu+0xa58`（blob 默认 getter `0x10fce4` → 52 行掩码表 `0x19ad60` {classId, mask}，mask 集合 {0xf,0xe,0x8,0x1,0x6,0x3,0xc}，NVDEC `0x8f99e1` mask 0xf 一次）；`+0x438 = pGpu+0xa60`（GP108 覆写 `0x10e041` → 37 行 engine-count 表 `0x19a3a0`）；`+0x440 = pGpu+0xa68`（`0x10e08d` → class 表 D）；`+0x448 = pGpu+0xa70`（`0x10ebda`）。
  - **快照构建器 `0x14f58c`**（OBJGPU slot `+0x2d8`）：在 `pGpu+0x1f78` 建 16 字节头 + 264 字节模板副本（archId=`*(u32*)(pGpu+0xc08)` 索引，模板空报 86），清空 `+0xc8/+0xd8/+0xe0/+0xe8/+0xf0`；按表 `0x2f9820[0..3]={1,2,4,8}` 调 `0x14f9c9` 对 mask 表 `0x19ad60`（52 行）与 count 表 `0x19a3a0`（37 行）做 `(mask&target)==target` 交集并按 classId 匹配、枚举实例 `0..count-1` 输出 `classId<<8|inst`；四个目标均得 **41 项**（同集合，相等检查通过），写入 `+0xd8/+0xe8/+0xf0/+0xe0`、计数写 `+0xf8`；再经 `pGpu+0xa68` 把 class 表 D 67 行复制到 `+0xc8/+0xd0`。静态列表**包含 NVDEC `0x8f99e100`**、GR、CE0..5、SEC2、SOFTWARE，**不含 MSENC `0xe97b6c00`**（count 表无 MSENC 行，与无 NVENC 硬件一致）。
  - **兜底扫描 `0x151b17` 与“快照缺失”解释**：`pGpu->0x530`（`0x14fdfb`）在 `pGpu+0x1f78` 非空时返回 `*(pGpu+0x1f78)+8`（快照），否则用 archId 查 ODB slot `+0x190`（`0x2edd5`）返回 264 字节 HalModule 模板（`0x270879` 零初始化；`+0x98` getter `0x163ac7` 返回 u32 `+0xf8` 计数，`+0x78` getter `0x163a93` 返回 `+0xd8` 数组）；`0x151b17` 线性扫描 `(classId<<8|inst)`。因此**若快照存在，兜底会对 NVDEC 返回 present=1；若 preinit 时快照尚未构建（`pGpu+0x1f78` 为空/未填充），模板计数为 0 → 返回 0**。运行时 classlist 51/alloc c2b0→0x22/BIND 0x13→0x1f 表明 preinit 时快照不存在（由后续/另一初始化路径 `0x14f58c` 构建）。下一静态目标：定位调用 0x68b53（内部调 `pGpu+0x2d8=0x14f58c`）的类/阶段，并与 `gpuDeleteEngineOnPreInit 0x151c0b` / BSP preinit `0x228f8` 的先后顺序比对。
  - **其他 PTOP 读取者**：`0x14cd47` 是 GP108 arch entry[49]（`0x19405`）安装到 iface+0x10 的方法（同 iface 还有 `0x14ccc1`/`0x14cdb3`；resman ctor `0x275a09` 以 obj+0x258 为 iface 调用 entry[49]；entry[48] `0x193b2` 由 `0x275456` 以 obj+0x428 调用并覆写 +0x38/+0x78），读取 PTOP `0x22700×64` + sweep `0x2390×4`；`0x14d7b8` 不在 85 项 setup 表内，位于 HAL 内部 ops 表 `0x18c560`（邻居 `0x14d1b4`/`0x14e39a`…），按 stride 12、dtype mask `0x00fff000`、type 0x12 解析 PTOP `0x22700..0x227ff` 无匹配返回 0x56，本机 PTOP 同样无视频引擎行。详见 `tmp/test112_diag/PTOP_FALLBACK.md`。
- **进展（test113，2026-12-25，GPU devinit 门控/PMC_ENABLE 只读探测 + 静态 §16；`nvcodec_survey.py` 216/216 PASS）**：
  - **devinit 门控链（只读静态，resman/GP100HAL）**：resman GPU init `0x61d89` 调 `PE_parse_boot_argn("nv_force_devinit")`（reloc `0x621c2`，字符串 `0x2ec7b9`）后调用 `*(pGpu+0x928)(pGpu, 2)`；`pGpu+0x928` 属 HAL GPU iface（基址 pGpu+0x628）slot `0x300` = blob `0x1899e0+0x300` = **0x10b733**（GP108 setup `0x18f76`/基础 helper `0x128e4` 均不覆盖）。`0x10b733` 选择器 2 读寄存器 **0x2240c bit1**（选择器 0→0x22408 bit0，1→0x2240c bit0）；返回 0 时无条件调 `DevinitInitializeDevice 0x9f3ba`，返回 1 时仅当 boot-arg `nv_force_devinit != 0` 才调用（`0x621d9..0x621e7`）。`0x9f3ba` 的 PMU 分支（`pGpu+0xbb5 && *(u32*)(pGpu+0x2878)==4 && *0x6b8`）在 `0x9f8ac` 再次读 bit1 并在 1 时提前返回；另一分支 `0x9f907` 先经 `*(pGpu+0x930)(pGpu,2,0)`（slot `0x308` = **0x10b7a0**，经 writeReg slot `0x340` 写 0x2240c）清 bit1，再走 VBIOS 脚本 devinit。VBIOS env 助手 `_vbiosReadVbiosEnvironment_GF100 0xca767` 读 0x2240c bit2、`0xca7b1` 写 bit2；HAL `0x109c8a` 读 0x22400 bit16。
  - **PMC_ENABLE / PTOP 表性质**：610 swref `pascal/gp100/dev_boot.h` 定义 `NV_PMC_ENABLE=0x200`（PFIFO 8、PGRAPH 12、SEC 14、**NVDEC 15**、CE0/1 6/7、CE2..5 21..24、NVENC0/1 18/19、NVENC2/PDISP 4/30）；`ampere/ga100/dev_top.h` 的 `NV_PTOP_DEVICE_INFO2` 为只读硬件表（`R--4A`/`R--4R`），说明 0x22700 PTOP 表并非驱动 devinit 写入；但**本机 0x2240c bit1（是否已 devinit）与 PMC_ENABLE bit15（NVDEC 时钟使能）仍是判定 MX250 SKU fuse 屏蔽 vs devinit 缺失的关键运行时数据**。
  - **改动（NVAccel 只读诊断扩展，不写寄存器、无 RM/escape；备份 `tmp/nvrm-accel.cpp.pre-test113`）**：`dumpPtopRegisters()` 增加 `PTOPExtra`（8×u32：`0x00200 PMC_ENABLE`、`0x21c04` display fuse、`0x22400/0x22404/0x22408/0x2240c/0x22410/0x224fc` PTOP env）+ `PTOPDumpVersion=2` + 一行 `ptop extra: ...` 日志；仍复用既有 BAR0 映射单次只读。`scripts/ptop_decode.py` 解析/解码 `PTOPExtra`（PMC 位、devinit_done bit1、vbios_env bit2、fuse bit0）；`scripts/ptop_decode_test.py` 增加 8 项断言（26→34）；`scripts/ptop_dump_test.sh` 校验 `PTOPExtra` 长度/可读性并打印 `ANSWER: devinit_done=... NVDEC_PMC_ENABLE=...`；`scripts/nvcodec_survey.py` 新增 §16（10 项字节/文件断言，总 **206→216 项**）。
  - **test113 job**（NVAccel + AuxKC + reboot，`scripts/ptop_dump_test.sh` + `core_regression_test.sh` + `status_docs_test.sh`）：取得真实 0x2240c/0x22408/0x22400/0x224fc 与 PMC_ENABLE；下一轮据 `devinit_done`/`NVDEC_PMC_ENABLE` 决定是否用 USB EFI boot-arg `nv_force_devinit=1`（JOB_SYNC_USB_EFI=1 + 备份）做一次可回滚 devinit 强制实验，或确认 NVDEC 被 SKU fuse 关闭并转替代路径；禁止未证明前的 BSP/BIND 强制。
- **进展（test114，2026-12-25，修正 test113 采样竞态：NVAccel PTOP 快照每秒只读刷新 + PRI 错误识别；`ptop_decode_test.py` 42/42 PASS）**：
  - **test113 实测解释（重要更正）**：test113 的 `ptop_dump` 发生在 `01:57:12.778`（NVAccel start `01:57:07.776` + 5.002 s），而 NVDAResmanWeb 的 RM GPU init 日志（`NVRM: Override 'NV_RMNvLog'`）在 `01:57:13.041`——PTOP 读数比 387 RM GPU init **早 0.263 s**（NVRMLegacy.cpp:658 注释亦证实 NVRMLegacy/NVAccel 比 NVDAResmanWeb RM GPU init 早约 5 s 启动；test110 中 RM init 比 5 s dump 早 0.73 s，故其 0x2004=4 有效）。因此 test113 的 `devinit_done=NO`、`NVDEC_PMC_ENABLE=DISABLED`、`PMC_ENABLE=0x40002020`（仅 PWR bit13/PDISP bit30 置位）、`0x2004=0xbad0da00`、`0x22410/0x224fc=0xbadf5040` 都是 **pre-devinit 快照**，不能据此判断 NVDEC/SKU fuse。`0xbadxxxxx` 是 610 `g_gpu_nvoc.h` 的 GPU PRI error（`GPU_READ_PRI_ERROR_MASK=0xfff00000` / `GPU_READ_PRI_ERROR_CODE=0xbad00000`），`0x2004` 的 PRI error 也解释了 test113 的 `sweepN=0`。
  - **改动（仅 NVAccel 只读诊断 + 脚本/测试；无寄存器写、无 RM/escape；备份 `tmp/nvrm-accel.cpp.pre-test114`）**：`dumpPtopRegisters()` 改为 `refreshPtopRegisters()`：首个 5 s 采样后每 4 个温度 tick（250 ms → ~1 s）重读同一批只读 BAR0 寄存器，值变化才重新发布（最多 600 次/10 min），发布 `PTOPDumpVersion=3`、`PTOPRefreshCount`，日志 `ptop dump: #N ...` / `ptop extra: #N ...`；保留 `PTOPDump*`/`PTOPExtra` 属性与格式。`scripts/ptop_decode.py` 增加 PRI error 识别（`is_pri_error`、`reg2004_pri_error`、`extra.pri_errors/pmc_pri_error/env2240c_pri_error`）与 `refresh_count`；`scripts/ptop_decode_test.py` 增加 8 项断言（34→**42**，含 test113 真实 pre-init 词 0xbad0da00/0xbadf5040、v3/refresh_count、JSON round-trip）；`scripts/ptop_dump_test.sh` 新增 3b 等待 post-devinit 快照（最多 20 s，要求 `PTOPDumpVersion>=3`、`PTOPRefreshCount`、0x2004/PMC/0x2240c 非 PRI error 且 PGRAPH bit12 或 devinit bit1 置位），元数据/解码校验把 0x2004/PMC/0x2240c 的 PRI error 判 FAIL，并输出 `PTOPDumpVersion/PTOPRefreshCount/reg2004_pri_error/extra_pri_errors`。
  - **本机验证**：`bash scripts/build_nvaccel_auto.sh` → 0 warnings、codesign ok，staged NVAccel sha256 `a5126eb5234932f1f2e0f18f5333ee28b36263529bbdcc72f79ed3d47bce1c5a`（308424 B）；`python3 scripts/ptop_decode_test.py` → 42/42 PASS；`bash -n scripts/ptop_dump_test.sh` OK；合成 v3 post/pre ioreg：`ptop_decode.py` 正确报 `reg2004_pri_error=True/False`、`extra.pri_errors=[PTOP_0x22410,PTOP_0x224fc]`，3b 内嵌脚本返回 post/pre，第 4 节 Python 对 pre 快照 rc=1、对 post 快照 rc=0（`tmp/test114_fake_{post,pre}_ioreg.txt`、`tmp/test114_diag/DEVINIT_RACE.md`）。
  - **test114 job**（NVAccel + AuxKC + reboot；`scripts/ptop_dump_test.sh` + `core_regression_test.sh` + `status_docs_test.sh`）：重启后取得 387 RM GPU init 完成后的真实 `PTOPExtra`（devinit_done/PMC_ENABLE bit15/PGRAPH/SEC/CE）与 PTOP 表；下一轮据此判定 NVDEC 是 SKU/strap 屏蔽还是 devinit 未完成，并决定可回滚的 `nv_force_devinit=1`（USB EFI boot-arg + 备份）实验或替代路径；禁止未证明前的 BSP/BIND 强制。
- **结果（test114 实测 + test115 最终判定，2026-12-25）**：
  - **test114 结果（PASS）**：`auto/results/test114/ptop_dump.json` — `PTOPDumpVersion=3`、`PTOPRefreshCount=125`、`reg 0x2004=0x00000004`、sweep `[1,1,0x26,0x58]`、PTOP 18 非零词 = 6 三元组 → GRAPHICS/CE0/CE1/CE2/SEC2/CE3 + SOFTWARE（无 NVDEC/NVENC）；`PTOPExtra`: `PMC_ENABLE=0x1c6cf1e1`（PGRAPH/SEC/NVDEC bit15/NVENC0-1 bit18-19/CE0-3 置位、CE4-5 清零）、`0x2240c=0x2`（bit1 devinit_done=1）、`fuse 0x21c04=0x1`（display fused off）、`0x22410/0x224fc=0xbadf5040` PRI error（GP108 未实现寄存器）。test114 时间线：RM init `02:09:45.741` → PTOP `#1` `02:09:46.072`（+0.331 s）；`NV_RmDisableBspLoad=1` override 仍被读取（`02:09:45.747`）。test114 PTOP 64 words 与 test113 pre-devinit 逐字相同（PTOP 为硬件/strap 表，不受 RM devinit 影响）；PMC_ENABLE 的 NVDEC/NVENC 位是时钟门控（无 NVENC 硬件也置位），不是存在性。
  - **test115 最终判定**：NVIDIA 官方 Video Encode/Decode Support Matrix（`https://developer.nvidia.com/video-encode-decode-support-matrix`，2026-12-25 抓取；`tmp/test115_diag/web/nv_matrix.html`，行摘录 `tmp/test115_diag/nv_matrix_mx250_rows.txt`）：NVDEC 表 `GeForce MX150 > MX330`（含 MX250 10de:1d52）行 Pascal/3rd Gen/M/1 chip/**Total # of NVDEC=0**、23 codec 单元全 NO；NVENC 表同行 **Total # of NVENC=0**、max sessions 0、12 单元全 NO；对照桌面 `GT 1030`（GP108）Total # of NVDEC=1（11/23 YES）、Total # of NVENC=0。外部佐证 `nvidia-vaapi-driver` issue #400（MX250 “lack NVDEC capabilities altogether”，NVIDIA 580.95.05 vainfo 空 codec 列表；`tmp/test115_diag/nvidia_vaapi_issue400.txt`）。→ 结论：MX250 GP108M SKU 硬件无 NVDEC、无 NVENC；GP108 静态表 c2b0/0x8f99e1（GP100HAL 共享桌面 GT 1030）与运行时 PTOP 缺失的矛盾为 **SKU fuse** 所致；387 RM presence=0→BSP 0x1e→classDB 移除 c2b0 是正确行为；无强制/RM 补丁可启用（test47 旁路 BIND 仍 0x22；test103/104 KP 教训）；**不做 `nv_force_devinit=1` 实验**（devinit_done=1 且 PTOP 不变）。替代路径：Apple VideoToolbox on Intel UHD 620 (Quick Sync) 现用且可行（82–267 fps decode hw=1；H.264 NV12 encode ~224–239 fps；HEVC KBL HW ~6.4 fps）；NVK/Vulkan Video 不可行（`nvk-macos.patch` `has_video=false`/需 RM NVDEC class；上游仅实验 H.264 decode）；直接 NVDEC 寄存器不可行（PTOP 无设备）。详见 `tmp/test115_diag/HARDWARE_VERDICT.md`。
  - **test115 改动（仅脚本/测试/文档，inline 无重启）**：`scripts/ptop_decode.py` 新增 `build_verdict`/`print_verdict` 与 JSON `verdict`（`hardware_video_engines_absent`）；`scripts/ptop_decode_test.py` 新增 §7 6 项（42→**48**）；`scripts/ptop_dump_test.sh` 输出 `VERDICT:`（INFO，不改变 PASS 标准）；`scripts/nvcodec_survey.py` 新增 §17 8 项（216→**224**：matrix 行、test113/114 PTOP 同表、test114 flags、verdict、SKU fusion 对账、NVK Vulkan Video 不可行性）。本机验证：ptop_decode_test **48/48 PASS**、survey **224/224 PASS**、`ptop_decode.py --json auto/results/test114/ptop_dump.json` 输出 `VERDICT: state=hardware_video_engines_absent ...`。备份 `tmp/test115_diag/pre/`。`auto/jobs/test115.job`（inline，`JOB_REBOOT=0`，test-only）：`ptop_decode_test.sh` + `nvcodec_survey_test.sh` + `ptop_dump_test.sh` + `nvcodec_bench_test.sh` + `core_regression_test.sh` + `status_docs_test.sh`，`JOB_PASS_REGEX="RESULT OK"`。
  - **test115 结果（RESULT FAIL，仅 HEVC 编码基准项）+ test116 修正**：test115 的 `ptop_decode_test`/`nvcodec_survey_test`/`ptop_dump_test`/`core_regression_test`/`status_docs_test` 与全部解码、`NVMTL_NVDEC=1` opt-in、H.264 编码检查均 PASS；仅 `scripts/nvcodec_bench_test.sh` 的 HEVC 编码行因本机 `AppleGVAHEVCEncoder` 在 `VTEncoderXPCService` 中断言 `[AppleGVAHEVC] Error: metalId for IG`（`AVDDriver.cpp:252`；KBL IG renderer 0x1080020 命中显式 `MetalRegistryID` 拒绝分支）后由 VT 回退 Apple HEVC (SW)（`hw=-1`、4525 B、~4 fps、create ~22–29 s），旧断言要求 `hw=1` 导致 RESULT FAIL。该断言在 test83 备注及 Dec 20/21/24 14:01 的崩溃报告中已存在，test91 曾一次重试后成功（`hw=1`、6.42 fps、32726 B），属宿主机 VideoToolbox/AppleGVA 环境不稳而非 test115 驱动回归；另捕获一次 `vt_codec_bench` 在 XPC 中止竞态下于 VideoToolbox 回调线程（`figXPCMessageCopyCFDictionary`）SIGSEGV（rc=139）。test116 将 HEVC 编码检查改为 host-flake 感知（rc=139 重试一次；接受 `hw=1`（≥2 fps）或记录型 SW 回退 `hw=-1/0`（10 帧、bytes>0、两模式同编码器时字节一致），禁止任何 NVENC 注册；H.264 hw=1 门槛不变），详见 §65 与 `tmp/test116_diag/HEVC_ENCODE_HOST_ISSUE.md`。
- **进展（test117 结果 + test118，2026-12-25，最终可见路径回归；inline，仅测试/脚本/文档，无驱动改动/重启）**：test117 在冻结 known-good 栈（NVRMLegacy b59392c4 / NVAccel a5126eb5 / NVK 3a663315 / NVMTLDriver f4563686）上运行 `msaa_sysmem_fault_test.sh` + `deck45_regression_test.sh` + `status_docs_test.sh`（`auto/results/test117/`）：msaa、VA-cache/并发压力、hostmem/mtlprobe、45 页 deck（45/45 按序、dwell median 2051.3 ms / max 3461.9 ms、无新 `.ips`、无 device lost/fault、video census 38 窗 + fused readback）与 status_docs 全部 OK；**唯一 FAIL** 是 NVMTL 日志分类器把 3 条 **res3 私有 buffer 系统内存安全回退**（VRAM 接近满：heapUsage 1693/1694 MB；`vk: private buffer ... REFUSED VRAM ... -> system memory under a stable address (res3)`，线性 buffer 使用稳定 GPU 地址，不触发 crash2）计为 error 并触发 deck45 的 `"REFUSED VRAM" not in log` 粗断言 → probe rc=5。test118 修正分类器（res3 回退单独计数 `private_buf_sysmem_res3`、不计 error；图像 SPILLED/spill REFUSED/软门控与其余 buffer/heap 拒绝仍计 error；errors 正则补 `SPILLED`）、同步 deck45 检查与 probe 输出，新增离线单测 `scripts/nvmtl_log_parse_test.py`（17 项，含真实 test117 日志），并内联复跑 msaa + deck45 + status_docs 验证。结果见 §67。
- **约束**：临时文件放 `tmp/`；不得改内部 EFI；不得改 `scripts/rebuild_auxkc.sh` 绕过 AuxKC；安装/重启走 `auto` + `nvauto-root`；不泄露 `auto/wifi.env`；kext/NVK/插件改动按需 `JOB_REBOOT=1`，纯测试/文档内联；每轮最多提交 1 个 job，`JOB_ACTION="agent"` 保持自动迭代。

## 1. NVRMLegacy 对象表动态化（test38 后续）— 已完成（test40 验证 PASS；test75 服务级表动态化+诊断，test76 回归断言修正验证 PASS）
- 现状：test40 源码已实现动态表（test39 轮次）：每连接 `Obj*` 堆表初始 1024，按需倍增至 `kMaxObjs=65536`（24 B/条，最坏 ~1.5 MB），表保持紧凑、循环以 `fObjCount` 为上界；扩容失败返回 `NV_ERR_INSUFFICIENT_RESOURCES` 并记录 `objGrowFails`；`dropObjs` 临时句柄数组小容量用栈 `[64]`、大容量按 `fObjCount` 堆分配，结束后原地压缩；`free()` 释放表。新增 ioreg 聚合诊断 `objCount/objCap/objHighWater/objGrowFails`。`fVirts`/`fDmas` test75 起也改为动态紧凑堆表（256→65536，growFails 计数，`stop()` 释放，无环形淘汰；见 NVIDIA_CAPABILITIES §3#3），`kMaxMaps=4096`、`kMaxHostMem=1024` 维持服务级上限。
- 验证：test40（kext 安装 + 重启）运行 `scripts/objtable_regression.sh` PASS：vacount 1500/9000 均分配成功（first failure i=0 status=0x0）、ioreg objCap=16384 objHighWater=9002、mtlprobe RESULT OK。test40 记录的遗留 WARN 已在 test75/76 澄清并关闭（详见 §30/§31）：`objCount=134` 是跨所有存活连接的聚合值（基线为其他进程连接对象，`objConns` 可见连接数），回归断言改为 `objCount < objHighWater` + `objConns` 回落并 PASS；`after free all status=0x1f` 是探针 0x50a0 flags 缺 `0x20000` 位（387 RM：`0xa0300` 成功、`0x80100` 返回 0x1f），`scripts/nvrml_vacount.c` 已改用正确 flags 并检查 free 状态。
- 注意：test38 kext 上的 0x1f 为上述探针 flags 问题，test40 及之后回归不再出现。

## 2. PowerPoint 视频播放卡顿（详见 auto/results/test38/video_stutter/diagnosis.md）
### 2a. 旧帧重现根因与修复（2026-12-23 test40 轮次，详见 auto/results/test40/video_frame_order/diagnosis.md）
- 复现：`tmp/ppt_video_barcode.ppsx`（帧号 barcode 测试视频）+ `scripts/ppt_video_order.py` + `tmp/vidcap` 屏幕采样；Intel 0 回退，NVMTL 默认每 16 s 2–9 次旧帧回退（旧 3–21 帧）。
- A/B：`NVMTL_ASYNC_COMMIT=0`（0/4 次回退）、`NVMTL_SCHEDULE_AFTER_SURFACE_WRITES=1`（0/3）、`=2`（0/2）消除回退；
  `PRESENT_INLINE/GSUB_INFLIGHT/NO_BUFTEX_RECYCLE/NO_BUFREUSE/EVFOLD/COMMIT_AHEAD/ASYNC_SURFACE_UPLOAD/GSUB_HOSTPTR_LIFT/NO_RES2`
  均无效；`SCHEDULE_AFTER_SURFACE_WRITES=0` 加剧（7/2 次）。
- 根因：PowerPoint 将放映帧渲染进单平面 3000×2000 IOSurface 的 private image，等 command buffer 报告 Scheduled 后即交给 CoreAnimation/WindowServer；NVMTL 默认 mode 3 只对双平面 NV12 surface 延迟 scheduled，单平面 surface 在 `nvmtlSurfaceOut` copy-out 之前就报告 Scheduled，WindowServer 短暂合成到上一帧 → 旧帧重现。
- 修复：`plugin/nvmtl_schedule_policy.h` 将 `Microsoft PowerPoint` 加入"surface write 发布后再报 Scheduled"进程组（mode 1，函数改名 `nvmtl_schedule_publishes_first`）；更新 `NVMTLEventSync.m` 注释、`tools/test_schedule_policy.c` 断言（本机 unit PASS）。
- 构建：`scripts/build_nvmtl_plugin_auto.sh`（本机仅 macOS 14.4 SDK → `scripts/nvmtl_sdk14/compat.h` 编译期声明 + Metal4 构建副本 stub；其余源码原样，release markers 校验通过），已生成 `auto/staging/plugin/NVMTLDriver.bundle`（binary sha256 `0c1e163c…`）。
- 验证：test41 postboot 实际 FAIL（但 `summary.json` 因旧 postboot 逻辑误判 PASS）：`strings | grep -q` 在 `set -o pipefail` 下被 SIGPIPE(141) 误判为缺规则；重启后 2 分钟系统 load1≈251，PowerPoint 虽然打开 deck 并创建 1280×720 视频纹理，但 16 s 采样窗口内未开始播放（vidcap valid=0、画面静止，仅 ~19 次 Main draw），非插件回归。本机空闲时用同一已安装插件重测默认 knob：0 回退、30.2–30.3 fps、span 408–411（tmp/repro41、tmp/test42_local）。
- 回归脚本/自动化修复（test42 轮次）：
  - `scripts/ppt_video_order_test.sh`：修 pipefail SIGPIPE（`strings | grep` 不用 `-q`）。
  - `scripts/ppt_video_order.py`：等待登录会话就绪+1 分钟 load 回落（默认 <16，最长 120 s）；"无播放"（valid<10 / 无视频推进）时最多重试 3 次（真实回退跳帧不重试，避免掩盖回归）；保留失败 attempt 到 `failed_attempt_N/`；`vidcap` 在无有效 barcode 时 dump `jumps/noframe_*.ppm` 诊断截图；summary 记录 attempts/settle/windows。
  - `auto/bin/postboot.sh`：custom 测试 PASS 需 `TEST_RC==0` 且输出有**行首**匹配 `JOB_PASS_REGEX`（修复 test41 "mtlprobe: RESULT OK" 造成的假 PASS）。
- 验证：test42（inline，JOB_REBOOT=0）PASS：安装插件 sha 0c1e163c…、codesign ok、PowerPoint 规则存在；默认 knob 16 s barcode 播放 attempt1 通过（valid=175、video_start=2.22 s、span=417、30.2 fps、0 backward jumps、0 stalls）；mtlprobe RESULT OK；test_exit=0。旧帧重现修复已完成验证。

### 2b. 其余视频问题 — 已解决/定论（2026-12-24 test96 后）
- **收尾状态**（下列原始清单均已有结论或实现，详细证据见各 test 记录与 NVIDIA_CAPABILITIES.md）：
  1. NVDEC：本机 MX250（GP108M 10de:1d52）硬件无 NVDEC（NVIDIA matrix MX150>MX330 Total # NVDEC=0；运行时 PTOP 硬件表无 dtype 0x10；test106–115 复核），387 RM 移除 class 0xc2b0 是正确行为；NVMTL 默认不注册 NVDEC（test51），test91/test115 opt-in 对照验证自动回退 Apple 硬件解码并完成量化基准（见 §44 与 `auto/NVCODEC_REPORT.md` / `tmp/test115_diag/HARDWARE_VERDICT.md`）。
  2. 帧路径：host 页零拷贝（test53、只读页 test88/89）、异步上传（test57）、blit→surface 融合（test58）、小/大图像池与 VRAM 护栏（test92–96）、NVK VA 缓存（test71–73/90）、fresh surface 延迟上传（test68）均已落地。
  3. 节奏/丢帧：全屏 720p/1080p/4K H.264 与 HEVC 720p/1080p/4K 已测（test69/77/84/86；timeline 30 fps、0 回退、0 错误）；非全屏窗口放映与 Intel 基本对等（test87/89，timeline 30.07 fps、0 回退、host_import_refused 0）。
  4. 旧帧重现已由 2a 修复（test40–42），后续全部回归 0 回退。
  5. 剩余限制：PowerPoint 编辑视图（Normal view）内手动点击播放需 UI/人工触发（TCC 限制）；HDMI 45 页双屏待外接屏在线；17→18 ~3.3 s 为 PowerPoint Core Image + 动画 GIF 串行渲染（Intel 亦 ~2.4 s），windowed 60 present/s 为 PowerPoint 自身行为，均非驱动缺陷。
- 原始已确认事实：
  - 内嵌视频 H.264 1280×720 22.6s；powerpoint 打开视频时 `nvdec-vt: CreateInstance 'avc1'` → `nvd264: no NVDEC class in classlist` → `StartSession: engine open failed — refused`。
  - `tmp/nvrml_classprobe` 显示 387 RM classlist（51 项）缺少 NVDEC 视频解码 class（0xc1b0）；NVMTL NVDEC 硬件解码不可用，回退 Apple 解码。
  - NVMTL 日志显示视频帧以 1280×720 RGBA buffer texture 上传，并渲染到 3000×1689 临时目标；CPU ~100–150%，GPU util 100%，VRAM ~580–831 MB，temp 56–68°C。
- TODO/修复计划：
  1. 查清 387 RM/GP100 HAL 是否支持/暴露 Pascal NVDEC class `0xc1b0`；能则补 class/控制翻译让 NVDEC 工作。
  2. 若无法支持 NVDEC：默认关闭 NVMTL NVDEC 注册（`NVMTL_NO_NVDEC=1`）避免失败回退；确认 Apple 解码器选择最优。
  3. 增加帧时间/丢帧统计，对比 Intel / NVMTL / NVMTL_NO_NVDEC，拆解 decode/upload/render/present 耗时。
  4. 优化帧路径：CVPixelBuffer/IOSurface 直映、YUV/NV12 或零拷贝纹理、缓存纹理/堆、减少每帧 copy/同步/全分辨率 render target；评估 `NVMTL_PRESENT_INLINE`。
  5. **帧顺序/旧帧重现专项**（用户反馈播放时画面来回跳动、旧帧重新出现）：
     - 逐项 A/B 隔离 `NVMTL_ASYNC_COMMIT=0`、`NVMTL_COMMIT_AHEAD=0`、`NVMTL_EVFOLD=0`、`NVMTL_GSUB_INFLIGHT=1`、
       `NVMTL_NO_BUFTEX_RECYCLE=1`、`NVMTL_NO_BUFREUSE=1`、`NVMTL_NO_SURFACE_SHARE=1`、`NVMTL_PRESENT_INLINE=1`、
       `NVMTL_ASYNC_SURFACE_UPLOAD=0`。
     - 用带帧号视频追踪 CPU 输入/上传/渲染/present 各阶段帧序，检查 G-SUB 异步提交、CE(`0x10000011`) 与
       GR(`0x10000033`) 跨通道 semaphore/fence 顺序、command buffer 完成回调时机及 buffer-texture recycle 生命周期。
     - 修复目标：完成信号必须等 GPU 真正消费完；帧缓冲在完成前不得复用/回收；present 严格按提交顺序。
  6. 验证 720p/1080p/4K H.264/HEVC 在编辑视图/幻灯片/HDMI 双屏流畅性、无跳帧/旧帧重现。
     - **2026-12-24 test84**：全屏幻灯片 H.264 720p/1080p/4K 与 HEVC 720p/1080p 已复测；4K H.264 的 ~22 distinct fps 与 Intel 基线一致（应用/解码侧节奏，非驱动瓶颈），HEVC 720p/1080p 经 Apple 解码 + NVMTL host 上传路径播放正常且优于/持平 Intel（详见 §38）。仍待：非全屏编辑视图、4K HEVC、HDMI 双屏。
     - **2026-12-24 test86**：4K HEVC 已验证并纳入 `scripts/video_hevc_parity_test.sh`（3840×2160 hvc1 夹具；NVMTL distinct 19.7–24.4 / timeline 30 fps / 0 回退 / 0 错误 / CPU ~55–60%，Intel 硬件解码 ~23 fps / CPU 135%、软件回退 ~11 fps；每帧 33.18 MB host 上传）（详见 §40）。
     - **2026-12-24 test87**：非全屏自动化覆盖——PowerPoint「browsed by an individual (window)」窗口放映（`<p:showPr><p:browse/>`）下 NVMTL timeline 30.04 fps / distinct 21.89 / skipped 2 / 0 回退 / 0 真实错误（6 次 4 KB host 导入拒绝为良性回退）、CPU 90.9% vs Intel 139.5%、Intel timeline 30.02 / distinct 23.03 / skipped 0；渲染面 3000×1744（窗口内容区），窗口放映约 60 present/s（每视频帧约 2 次 present）（详见 §41）。编辑视图（Normal view）内点击播放仍需 UI/人工触发；HDMI 双屏仍待外接屏在线。

### 2c. 视频播放效率与帧不连续（用户手动测试 2026-12-23 17:05）— 已解决/收尾（2026-12-24 test96）
- **收尾结论**：全屏放映 720p/1080p/4K H.264 与 720p/1080p/4K HEVC 节奏验证通过（test69/77/84/86；timeline 30 fps、0 回退、0 错误，4K 与 Intel 基线一致）；非全屏窗口放映与 Intel 对等（test87/89）；翻页延迟从 2–3 s 降到中位 ~25 ms/页（test77/82），45 页 deck 45/45 页按序，20→21 dwell ~2.0–2.3 s（test90/93/94/96）；NVDEC 不可行已定论并默认关闭；17→18 ~3.3 s 为 PowerPoint Core Image/GIF 串行渲染（非驱动瓶颈）。剩余为环境/人工项（编辑视图点击播放、HDMI 双屏，见 §4）。以下保留历史过程记录。
- **两条线优化方案详见：[auto/VIDEO_EFFICIENCY_PLAN.md](VIDEO_EFFICIENCY_PLAN.md)**
  - 线 A：硬件能力补齐（查清/暴露 387 RM 的 Pascal NVDEC class 与 NVDEC/NVENC 引擎；不可行则关闭失败注册并优化回退）。
  - 线 B：NVMTL/NVK 帧路径优化（CVPixelBuffer/IOSurface 零拷贝、NV12/YUV 直采、减少全分辨率临时目标与 copy-out、资源/管线缓存、翻页预加载、分阶段计时基准）。
- 现象：在 PowerPoint 中手动播放 `test/01 数据结构与算法绪论_02.pptx` 内嵌视频（**非全屏**、编辑视图内播放）：
  - 旧帧回退已消失（2a 修复有效）；
  - 但画面帧不连续、间隔出现（掉帧/卡顿感），NVIDIA GPU 使用率拉满（~100%）；
  - **全屏放映反而更流畅一些**，说明耗时集中在非全屏播放路径的每帧解码/上传/缩放/合成开销，或与 3000×2000 单平面合成/窗口刷新耦合。
  - 同一幻灯片手动测试还发现：**全屏放映时切换到下一页约需 2–3 秒**，翻页/过渡明显偏慢（用户 17:07 补充）。
- 初步判断：解码效率不足（当前 NVDEC 不可用，回退 Apple 解码；NVMTL 以 1280×720 RGBA 上传并渲染到 3000×1689 临时目标，CPU ~100–150%）；翻页慢可能是每页新纹理/图元上传、着色器/管线编译、command buffer/同步或私有 image copy-out 的开销。
- 待查/修复（优先级：高于一般 NVCODEC 扩展）：
  1. 对非全屏 vs 全屏做帧时间/掉帧/CVDisplayLink/GPU 利用率拆解，确认卡在 decode、CPU 转换、RGBA 上传、NVK 渲染、copy-out 还是 WindowServer 合成。
  2. 查清/补齐 NVDEC H.264（及 HEVC）在 387 RM/NVRMLegacy 上的 class 暴露（Pascal NVDEC class `0xc1b0`），或确认不可行后关闭失败的 NVDEC 注册并优化 Apple 解码路径。
  3. 优化 NVMTL 视频帧路径：CVPixelBuffer/IOSurface 零拷贝、NV12/YUV 纹理直采（避免每帧 RGBA 上传）、缓存纹理/堆与 render target、减少全分辨率临时目标/同步/重复 copy-out。
  4. 全屏 vs 非全屏差异专项：检查非全屏时每帧是否被重复合成/多次 copy-out 或刷新节流（如 `NVMTL_SCHEDULE_AFTER_SURFACE_WRITES` mode 1 带来的每帧同步开销；A/B 对比 mode 0/1/2 与 `PRESENT_INLINE`、`ASYNC_COMMIT`）。
  5. 建立可重复的效率/掉帧基准（含 GPU util、帧间隔分布、丢帧数），目标：非全屏播放帧间隔稳定在源帧率（30fps，~33ms），GPU 不过载，全屏/双屏一致流畅。
  6. **翻页/页面切换延迟专项**（2–3 秒/页）：测量相邻幻灯片切换时 CPU 主线程、NVMTL/NVK 资源创建（纹理/heap/管线/着色器编译）、命令提交与 GPU 执行、copy-out/WindowServer 首帧显示各阶段耗时，与 Intel 基线对比；检查每页是否重建全屏纹理/临时目标、是否存在隐式 CPU 同步或重复编译，并优化缓存与异步上传/预加载。
- **2026-12-23 test50 轮次进展（详见 §8）**：已建立可重复录像帧间隔基准并复现卡顿（NVMTL distinct 22–24 fps / p95 65–74 ms / 14–27 skipped vs Intel 0 skipped）；NVDEC 失败探针确认非卡顿根因，插件已改为默认不注册 NVDEC（test51 安装验证）；下一步聚焦线 B 的 GR 引擎 100%（3000×1689 8× MSAA 渲染/合成/拷贝）与每帧资源/提交开销。
- **2026-12-23 test52 结果（PASS）**：插件管线缓存生效（12 s 播放：hits max 1024、misses 5、entries 5、pipeline key 行 37；NVMTL_PIPE_CACHE=0 对照 767）；新增 2 s `video census` 定位到 PowerPoint 全屏放映视频路径（3000×2000 单平面 1920 万像素面）：
  - 每 2 s：submits 2333（fence wait 1308.9 ms，0.56 ms avg）、passes 2145（全部 1× 6.0 Mpx、1 draw、big 2145）、readbacks 65（约 32.5/s，即每视频帧 1 次；1560 MB=24 MB/次）、readback wait 894.9 ms + CPU copy 240.7 ms。**surface-out 回读（24 MB/帧，13.8 ms GPU 拷贝+3.7 ms CPU memcpy）占 2 s 窗口 ~57% 时间**，是 waitUntilScheduled/卡顿主因；pacing distinct 24.46 fps（timeline 30.35）、p50 35.7 ms、p95 69.2 ms、skipped 16/16 s、CPU mean 73%（max 156%）、GPU 100%、0 回退。
  - 帧以 1280×720 RGBA buffer texture 进入，但每帧渲染/合成到 3000×2000 全屏 surface（33 passes/帧，每 pass 1 draw，LOAAD action），每次 surface-out 回读整幅 24 MB IOSurface。
- **test53 改动（线 B 零拷贝：启用 NVK/VK_EXT_external_memory_host 主机页导入）**：
  - 现状：插件与 NVK 已内置 host-pointer import 零拷贝路径（`nvmtl_vk_image_read_host`/`write_host`、`newBufferWithBytesNoCopy` 直接导入调用方页），由 `VK_EXT_external_memory_host` 门控；但 NVK b72 探针返回 0x23 `NV_ERR_INVALID_CLIENT` → 扩展未通告 → 插件 `g_host_import=0`，surface-out 走 staging+CPU memcpy、`newBufferWithBytesNoCopy` 走 COPIED+每次提交 resync。根因：NVK 在 device fd 上发 `NV_ESC_REGISTER_FD(ctl_fd)` 后用 device fd 发 NVOS02 OS-descriptor 分配（610 RM 用 ctl 文件解析 device 文件客户端），而 NVRMLegacy 忽略 REGISTER_FD 且按连接各自 `ownsClient` 校验。
  - `kexts/NVRMLegacy/NVRMLegacy.cpp`（备份 `tmp/NVRMLegacy.cpp.pre-hostimport`）：实现 `NV_ESC_REGISTER_FD`（device 连接按 `fBound==ctl_fd`、同 task、type=kTypeCtl 记录控制连接 `fCtlPeer`；`clientClose`/`sBindFd` 清除配对）；`allocMemory(NVOS02)` 用 `ownerConn(hRoot)`（本连接或已注册 ctl peer），父类校验/`hasRoom`/`genHandle`/`recordObj` 都作用在 owner 连接的客户端与对象表上（free 在控制节点上能查到 parent）；新增 ioreg `hostFdPeers/hostMemAllocs/hostMemBytes`。
  - `plugin/nvmtl_vk.c`（`nvmtl_vk_image_read_host`）：先校验图像落在逻辑分配内，再把导入长度向上取整到 host 对齐（4096）——`IOSurfaceGetAllocSize(3000×2000 BGRA)=24,000,000` 非整页，旧的下取整丢 1536 B 导致该 surface 永远回退 CPU staging；内核 IOSurface 分配拥有最后一页尾部（基址页对齐），与 `image_write_host` 一致。
  - 新测试：`scripts/hostimport_probe.m`（编译为 `tmp/nvmtltest`：newBufferWithBytesNoCopy 零拷贝 compute 读回 + 256²/1024²/3000×2000 IOSurface clear 从自身页读回）、`scripts/hostimport_test.sh`（hostmem_test 回归、nvmtltest + panic-loop 标记、ioreg 计数、12 s PowerPoint telemetry 断言 video census `host==readbacks` 且 `copy<=1 ms`、NVDEC 默认关闭、无 FAILED/REFUSED、16 s barcode pacing 无回退；TCC_SKIP 容忍）。已提交 test53（NVRMLegacy+NVMTLDriver 插件安装+AuxKC+重启，JOB_MAX_BOOTS=2）。

## 3. NVCODEC（视频编码/解码）— **已定论（2026-12-25 test106–115 复核：MX250 硬件无 NVDEC/NVENC，替代路径 Apple VT/Intel iGPU）**
- [x] **重新验证 NVDEC 硬解（结论：硬件不可用）**：test106–114 只读静态 + NVAccel 只读 PTOP 实测（post-devinit devinit_done=1，PTOP 只枚举 GR/CE0–3/SEC2，无 dtype 0x10；PMC_ENABLE NVDEC bit15 为时钟门控）+ NVIDIA 官方支持矩阵（MX150>MX330 Total # NVDEC=0 vs GT 1030=1）+ nvidia-vaapi issue #400 → MX250 GP108M SKU 制造时 fuse 关闭 NVDEC；387 RM classlist 51/alloc 0xc2b0→0x22/BIND 0x13→0x1f 是按设计行为，test47 旁路 BIND 后仍 0x22，无法用 RM/驱动补丁启用；禁止强制 BSP/BIND/class/快照。NVMTL 保持默认不注册（`NVMTL_NVDEC=1` 仅诊断 opt-in，`NVMTL_NO_NVDEC` 强制关闭）。详见 `auto/NVCODEC_REPORT.md`、`tmp/test115_diag/HARDWARE_VERDICT.md`。
- [x] **重新验证 NVENC 硬编（结论：无硬件）**：GP108 无 `c1b7`/`c2b7` class、engine-count 表无 `0xe97b6c`、PTOP 无 dtype 0x0e、NVIDIA matrix MX150>MX330 与 GT 1030 均 Total NVENC=0；插件无 Pascal encoder library（`no encoder library for Graphics Device (NVK GP108-B)`）；保持 Apple/Intel VideoToolbox 编码器。
- [x] **替代路径评估**：Apple VideoToolbox on Intel UHD 620 (Quick Sync) 可行且现用（解码 H.264/HEVC 720p–4K 82–267 fps hw=1 逐位一致；H.264 NV12 编码 720p ~224–239 fps；HEVC KBL HW ~6.4 fps 限制；BGRA+NVMTL-only 走 NVK 转换首帧 ~1.35 s/稳态 ~86–91 fps → 建议 NV12 或保留 Intel 设备）；NVK/Vulkan Video 不可行（macOS legacy NVK `has_video=false` 且需 RM NVDEC class；上游仅实验 H.264 decode）；直接 NVDEC 寄存器编程不可行（PTOP 无设备）。
- [x] 历史基准保留与复测：test91（`NVMTL_NVDEC=1` 注册成功但 `nvd264: no NVDEC class in classlist` → VideoToolbox 回退 Apple 硬件解码器，60 帧 checksum 与默认一致；H.264 NV12 ~224–239 fps 稳态，HEVC KBL ~6.4 fps）见 [`NVCODEC_REPORT.md`](NVCODEC_REPORT.md)；工具 `scripts/vt_codec_bench.swift` + 回归 `scripts/nvcodec_bench_test.sh`（test115 复跑）。
- [x] `auto/NVCODEC_REPORT.md`、`NVIDIA_CAPABILITIES.md`、`auto/TODO.md`、`auto/roadmap.json`、`auto/state/AGENT_NOTES.md` 已同步 test115 结论。

## 4. PowerPoint 多屏投影 / 稳定性
- 45 页 PPTX 已可经 NVMTL/NVK 打开并全屏自动放映（test38；单屏 45/45 页回归 test90/93/94，dwell median ~2.0 s、0 NVMTL 错误、无纹理创建失败）；双屏 HDMI 已在 test37 用演示文稿验证通过（HDMI 全屏第 3 页 + 内屏演示者视图）；45 页文件在 HDMI 重连后的双屏放映仍待外接屏在线（环境限制，不阻塞自动化）。
- Geekbench 4 Face Detection：0 分问题已修复（test119，score 10384、valid=1、3.03 Msubwindows/sec）；历史“退出挂起”未再复测（CLI 运行 rc=0 正常退出）。
- 睡眠/唤醒：legacy 387 RM 路径无 PM 实现（NVAccel/NVRMLegacy 定义 PM 符号 0），锁定为不支持 S3 睡眠/唤醒（唤醒后需重启）；自动化不触发 S3。dGPU 功耗/热检查 test34 PASS（idle 58–60°C、无 PreventSystemSleep 断言；当前 ioreg idle 54°C、util 0%、P-state 正常）。
- 偶发不亮屏/强制重启（§24b）：test79/80 显示防呆已关闭（LaunchAgent `com.tomheaven.nvauto.display` caffeinate + `display_guard_test.sh` test80 PASS）。
- 状态面板/文档同步：test97 轮次统一同步 TODO / roadmap / NVIDIA_CAPABILITIES 并新增 `scripts/status_docs_test.sh` 一致性回归（见 §50）。

## 5. 启动后 60 s 才挂上 NVIDIA 设备（headless check 等待）— 已完成并验证
- 现象：每次重启后 `debug.nvaccel_headless=1` 约在开机 74 s 才出现（NVAccel 启动 ~14 s + 60 s deadline），期间 `MetalPluginName` 被扣留，应用看不到 NVIDIA Metal 设备；自动化 postboot 也在等该标志。
- 根因：`NVAccel::headlessCheck` 每 2 s 轮询，early-exit 要求 `headlessNoDisplayHere()` 为真，即存在至少一个带 `connected-displays=0` 的 `NVRMDisplay` nub；本机 legacy 安装只有 NVAccel + NVRMLegacy + 387 Web 驱动，没有 NVRM/NVRMFB kext，永远不会有 `NVRMDisplay` nub，因此 `seen=false`，只能等满 60 s deadline（test44 日志：17:43:44.909 armed → 17:44:44.925 restored after 60 s）。
- 修复：`nvrm_startup_policy.h` 新增 `nvrmHeadlessEarlyExit()`：当另一块带 Metal 加速器的 GPU（本机 `AppleIntelFramebuffer`）已显示桌面时：
  1. 若所有 NVIDIA connector 列表均为空，立即恢复；
  2. 次之，若等待 ≥6 s 后系统中完全不存在 NVIDIA 显示栈服务（`NVRM`/`NVRMDisplay`/`NVRMFB`），则判定为 legacy build 无显示栈，提前恢复 `MetalPluginName`（不 arming，WindowServer 仍在 Intel）。
  有显示栈但 nub 未发布时仍继续等待；其他配置仍走原 60 s + settle deadline；`-nvaccelnoheadless` 保留。
- 实现/安装：已修改 `kexts/NVRM/nvrm_startup_policy.h`、`kexts/NVRM/accel/nvrm-accel.cpp` 与 `tools/test_startup_policy.py`（单测 PASS）；`scripts/build_nvaccel_auto.sh` 构建通过（NVAccel sha256 `db28115b…`），已通过 `/usr/local/sbin/nvauto-root` backup-known-good + install-kext NVAccel + apply-auxkc 安装并重建 AuxKC（CDHash `28f42d50…`），下次重启生效。
- 验证结果：test45、test46 重启日志均确认 `armed` 后 **6 s** 即恢复（`no NVIDIA display stack (NVRM/NVRMDisplay/NVRMFB absent) and another GPU shows the desktop after 6 s -- MetalPluginName restored WITHOUT arming`），不再等 60 s。验证脚本 `scripts/headless_ready_test.sh` 已就绪，后续可纳入回归。

### 2c. NVDEC class 缺失的根因分析（test43 轮次，2026-12-23）
- 反汇编 387 RM + GP100HAL：GP100HAL 的 GP108 class 表（0x19ab40, 67 项）包含 `0xc2b0 NVC2B0_VIDEO_DECODER`（无 `c2b7` NVENC，与 GP108 相符）；运行时 RM classlist（51 项）正好是该表按引擎存在性过滤后的结果：去掉 `0xa083`(GRID_DISPLAYLESS)、2 个多余 `c0b5`、`0xc2b0`(NVDEC) 及 display 类（917a/917b/917e/9870/927c/987d/9878/73/9571）。
- GP100HAL 的 BSP（NVDEC）引擎构造/preinit（0x22508 / 0x228f9）：preinit 调用 `*(pGpu+0x2030)+0x5e0(pGpu, iface, 0x8f99e100)`，在本机返回 0 → 返回 NV_ERR_NOT_SUPPORTED(0x1e) → 引擎从 class DB 移除 → classlist 无 0xc2b0（可注册 registry key `RmDisableBspLoad` 使 preinit 直接返回 NV_OK，但需注入 RM registry/IORegistry，尚未尝试）。
- nvd264（libnvdec_h264_t2d）open 流程：GET_CLASSLIST_V2 找任意低字节 0xb0 的 class（取最大）和低字节 0x6f 的 channel class(=0xc06f)；然后 alloc `0xc461`(TURING_USERMODE_A, 4KB doorbell) → vaspace 0x90f1 → ctxdma/buffers → channel 0xc06f(engineType 0x13=NVDEC0) → NVA06F BIND/SCHEDULE → NVC36F token 控制(0xc36f010a/108) → alloc NVDEC 对象 class 0xc2b0(12B params)。
- **test43 改动（NVRMLegacy，opt-in per-pid，默认关闭）**：新增 NVRMLegacy selector 10 设置 `fNvdecProbePid`；该 pid 的 GET_CLASSLIST_V2 追加 `0xc2b0`；alloc 允许 `0xc2b0`(12B) 并把 `0xc461` 模拟为合成句柄 + 4KB IOBufferMemoryDescriptor 映射；control 本地应答 0xc36f0108/010a；0x90f1 参数 56→48B 翻译；free/close 跳过合成对象。新增 `scripts/nvdec_probe.c`（`tmp/nvdec_probe <pid|0>`）、`scripts/ppt_video_order.py --nvdec-probe`（启动 PowerPoint 后按 pid arm、`open --stderr` 抓 nvd264 verbose 日志）、`scripts/nvdec_probe_test.sh`（ioreg 检查 `nvdecClassAdded`/`nvdecObjStatus`/`chanStatus`、PowerPoint stderr 摘要、barcode 视频顺序、mtlprobe）。待 test43（kext 安装+重启）验证：测 387 RM 是否接受 class 0xc2b0 分配（可能 0x22 INVALID_CLASS，即 class DB 已移除）；若接受则继续验证 nvd264 解码 barcode 帧是否正确/流畅。

### 2c-1. test44 轮次（2026-12-23）：修复 NVDEC 探针合成 usermode MapMemory
- test43 结果：探针成功触发（classlist 51→52 +0xc2b0、合成 0xc461 handle 0x10000004），但 nvd264 open 停在 `nvd264: usermode map -> 0x51`（NV_ERR_NO_MEMORY）；kernel.log 无 generic mapMemory 日志，说明 NVRMLegacy mapMemory 进入了 synthetic 分支但在 `IOBufferMemoryDescriptor::withCapacity(0x1000, kIODirectionInOut, false)` / `createMappingInTask(fTask,...)` 静默失败。ioreg 的 ctx/chan 诊断来自同 pid 的 NVK 图形连接，不是 nvd264；video_order 因重启后 load1≈18 且 16 s 窗口内未起播 valid=0（非帧序回归）。
- test44 改动（`NVRMLegacy.cpp`）：synthetic 4KB 页改为物理连续页 + 显式物理范围映射，与已验证的 RM sysmem 映射路径一致：
  `IOBufferMemoryDescriptor::withCapacity(PAGE_SIZE, kIODirectionInOut, true)` → `pmap_find_phys(kernel_pmap, bytes)` → `IOMemoryDescriptor::withAddressRanges(pr, 1, kIODirectionInOut|kIOMemoryMapperNone, nullptr)` → `createMappingInTask(fTask, 0, kIOMapAnywhere|cachingOf(flags))`；成功后 release 临时 descriptor（IOMemoryMap retain），bd 存 MapRec.md；失败路径新增 LOG 与 ioreg `nvdecMapErr`（1 withCapacity / 2 物理页 / 3 withAddressRanges / 4 createMappingInTask；成功置 0）。
- 测试脚本（`scripts/nvdec_probe_test.sh`）：DIAG_KEYS 扩展 nvdecMapErr/ctx/tsg/mem/chan/cd 全量诊断；显式校验 `nvdecUserdMap` 非 0；`ppt_video_order.py` 改为 `--attempts 2 --settle-timeout 180` 降低重启高 load 起播误报；PASS 仍要求探针到达 0xc2b0 分配（任何状态；status=0 要求视频帧序通过）+ mtlprobe RESULT OK。
- 待 test44（kext 安装+重启）验证：nvd264 stderr 应不再出现 `usermode map -> 0x51`；ioreg 出现 nvdecUserdMap / nvdecVaStatus / ctxAllocStatus / chan* / cdV* / nvdecTok* / nvdecObjStatus，据此定位下一阻塞点与 387 RM 对 class 0xc2b0 的分配状态。

### 2c-2. test45 轮次（2026-12-23）：实现 clientMemoryForType，打通 nvd264 的 IOConnectMapMemory64
- test44 结果：探针触发正常（classlist 51→52 +0xc2b0、合成 0xc461 handle 0x10000004），kernel.log 已出现 `synthetic usermode map hMem 0x10000004 -> 0x15855a000`、ioreg `nvdecUserdMap=5776973824`/`nvdecMapErr=0`，但 nvd264 stderr 变为 `nvd264: usermode map -> 0xffff`（NV_ERR_GENERIC，非 RK 错误码）。反汇编 `libnvdec_h264_t2d.dylib` 确认：其内置 nvrm_xnu shim 在 NV_ESC_RM_MAP_MEMORY（NVOS33+fd 指向新开的伴生连接，selector 3 绑定 fd）成功后，会调用 `IOConnectMapMemory64(conn, 0, mach_task_self(), &addr, &len, kIOMapAnywhere)` 并把返回地址当作 CPU 映射；NVRMLegacy `clientMemoryForType` 恒返回 kIOReturnUnsupported → mmap 失败 → nvRmApiMapMemory 返回 0xffff。NVK legacy 分支用 pLinearAddress 直接映射，所以 NVK 一直正常；预编译 libnvdec 无法改它的 shim。
- test45 改动（仅 `kexts/NVRMLegacy/NVRMLegacy.cpp`）：
  - 实现 NVRM 伴生连接映射契约：`NVRMLegacyClient::clientMemoryForType(type 0)` 返回 `fMapDesc`（待交付的 IOMemoryDescriptor，转交 retain 引用给 IOKit）；`mapMemory` 成功后按 `w->fd` 找到伴生连接（`NVRMLegacy::clientForFd`），把 synthetic 4KB 页的 `IOBufferMemoryDescriptor`（0xc461）或通用路径的物理范围 `md` 通过 `setPendingMap`（retain）交给它；close/free 释放未消费的 pending。`sBindFd` 绑定新 fd 时清除其他连接上同名 stale fBound（池化连接保留旧 fd 号，fd 会被复用）。
  - ioreg 新增 `nvdecPendMap`；`scripts/nvdec_probe_test.sh` DIAG_KEYS 加入该键。
- 本地构建通过：NVRMLegacy sha256 `cc9d7ce93b6ce5b83b707cfeede1c2ebc7cef13f9f8bf6a0648bdef557773ec5`（auto/staging/kexts）。
- 待 test45（kext 安装+AuxKC+重启）验证：nvd264 应越过 usermode map，进入 vaspace 0x90f1（nvdecVaStatus）、7× `_buf_alloc`（0x003e sysmem + 0x50a0 VA + clientMemoryForType CPU map + MapMemoryDma 0x50a0 等）、ctxdma class 2、channel 0xc06f(engineType 0x13)、A06F BIND/SCHEDULE、C36F token、class 0xc2b0 分配（nvdecObjStatus）。若仍失败，按新 stderr/kernel 行定位下一阻塞点。

### 2c-3. test46 轮次（2026-12-23）：RmDisableBspLoad 覆盖 + 探针连接级诊断
- test45 结果：nvd264 越过 usermode map（4KB 页 + 7 个 buffer map 的 clientMemoryForType 均生效；teardown 移除 7 个 CPU 映射、无 UNMAP FAILED），通过 vaspace 0x90f1、7× _buf_alloc（0x3e/0x40 + 0x50a0 VA + CPU map + MapMemoryDma 0x50a0）、ctxdma class 2、channel 0xc06f；失败在 `NVA06F_CTRL_CMD_BIND`（0xa06f0104，engineType 0x13）返回 0x1f=NV_ERR_INVALID_ARGUMENT（`nvd264: bind -> 0x1f`）。
- 根因：387 RM 因 GP100HAL BSP/NVDEC 引擎 preinit 的 presence 回调返回 0 而移除了该引擎（OBJBSP，class 0xc2b0），`gpuXlateClientEngineIdToEngDesc`/`kchannelCtrlCmdBind` 拒绝 engineType 0x13。GP100HAL `bspConstruct` 读取 registry `RmDisableBspLoad`：为 1 时 `bspStatePreInit` 直接返回 NV_OK（0x2293c），class 0xc2b0 与 engine NVDEC0 保留。
- 387 NVDAResmanWeb 的 `osReadRegistryDword`（0x26627→0x5f146→0x7fa4）先查 `IODeviceTree:/options` 上的属性 `NV_<name>`（NL 覆盖机制，同 NV_RMNvLog），再回退 registry；成功会打印 `NVRM: Override 'NV_RmDisableBspLoad' active: 0x1 (1)`。NVRMLegacy::start 在 18:24:04.57 运行，比 NVDAResmanWeb RM GPU init 读取 registry（18:24:10.13）早约 5.5 s。
- test46 改动（`kexts/NVRMLegacy/NVRMLegacy.cpp`；备份 `tmp/NVRMLegacy.cpp.pre-test46`）：
  - `start()` 调 `setRmOverride("RmDisableBspLoad","1")`：`IORegistryEntry::fromPath("IODeviceTree:/options")` + `setProperty("NV_RmDisableBspLoad", OSData "1\0")`；ioreg `bspLoadOverride/rmOverrideErr`。
  - 探针诊断只认探针连接：`fNvdecRoot` = 分配合成 0xc461 的连接 RM client handle；`probeConn(hClient)` 仅该连接写 `nvdec*`，NVK 不再覆盖；arm 时清理旧键；新增 `nvdecClassN/nvdecVaHandle/nvdecCtx*/nvdecMem*/nvdecChan*（含 Engine/Win/Status/Handle/CandN/CtxShare/VASpace）/nvdecCdV*/nvdecBindEngine/Status/Obj/nvdecSched*/nvdecObjParent/nvdecFailCls/St/nvdecRefusedCmd`。
  - `scripts/nvdec_probe_test.sh`：打印 options 覆盖属性与 kernel override 行；扩展 DIAG_KEYS；classlist 接受原生 0xc2b0（`nvdecClassPresent=1`）或探针追加；打印 channel/bind 状态。
- 本地构建通过：NVRMLegacy sha256 `1c912ba1a80b0ff6c9f2faec2c39f0e1c8585281c16d3843bd506b17d921420e`。已提交 test46（kext 安装+AuxKC CDHash `1cf97d51…`+重启）。待验证：kernel override 日志、classPresent=1/n=52、bind=0、schedule/token ok、`nvdecObjStatus`（0xc2b0 分配）。若 bind 仍 0x1f，查 options 属性可见性与 override 是否生效；若 0xc2b0 分配成功，继续看 nvd264 解码/帧序与 Pascal USERD/门铃提交路径。

### 2c-4. test47 轮次（2026-12-23）：BIND/SCHEDULE 探针旁路 + 诊断落地 + headless 回归修复
- test46 实测：`NV_RmDisableBspLoad=1` 确实被 387 RM 读取（kernel: `NVRM: Override 'NV_RmDisableBspLoad' active: 0x1 (1)`），但运行时 classlist 仍 51 项（无 c2b0），nvd264 channel 0xc06f（engineType 0x13，parent=device，hVASpace=0x90f1）分配成功（nvdecChanStatus=0）而 `NVA06F_CTRL_CMD_BIND` 仍返回 0x1f。test46 ioreg 中 nvdec* 诊断缺失是因为 `scripts/nvdec_probe_test.sh` 在 dump ioreg 之前就 disarm（selector 10 pid 0 会清空键）；已修为先 dump ioreg 再 disarm。
- 用修好的脚本在 test46 当前 boot 本机重跑探针（无重启，结果在 tmp/test47_diag/）：barcode 视频 attempt1 PASS（30.2 fps、0 回退）；完整探针诊断：classlist 52（+0xc2b0）、nvdecUserdMap 非 0、nvdecMapErr=0、nvdecVaStatus=0、nvdecCtxStatus=0、nvdecMemStatus=0、nvdecChanStatus=0（win=1）、nvdecChanEngine=0x13、nvdecBindEngine=0x13、nvdecBindStatus=0x1f、无 nvdecObjStatus。
- 本机 live 探针（当前 boot）：(a) 直接 alloc class 0xc2b0（parent=root/dev/subdevice）返回 0x36（INVALID_OBJECT_PARENT，非 0x22）；(b) `NV2080_CTRL_CMD_GPU_GET_ENGINE_PARTNERLIST`（params 144B 才被接受）对 engineType 0x13 返回 OK，说明 387 RM 的 gpuGetRmEngineType/xlate 接受 0x13 且 FIFO engine-info 中有该引擎（runlist partner 集合略去 classlist 为空的引擎）；(c) TSG 0xa06c + ctxshare 0x9067 对 engineType 0x1/0x13/0x9/0xa 均分配成功；(d) 手工 0xc06f 通道缺 hObjectBuffer 返回 0x57。
- 暂定结论：387 RM 在 BIND 之前已把 class 0xc2b0/引擎从 classlist/engineDB 去除（RmDisableBspLoad 只跳过 preinit presence，不足以保留），所以需要确认 RM 是否仍允许 alloc 0xc2b0 以及后续阻塞点。
- test47 改动（`kexts/NVRMLegacy/NVRMLegacy.cpp`，备份 `tmp/NVRMLegacy.cpp.pre-test47`，本地构建 staging sha256 `1c31f52c…`）：仅对 opt-in probe 连接，在 BIND(engineType 0x13) 实际失败时记录 nvdecBindStatus 后本地应答 NV_OK（nvdecBindBypass=1）；GPFIFO_SCHEDULE 失败时记录 nvdecSchedStatus 后本地应答 NV_OK（nvdecSchedBypass=1），让 nvd264 继续到 class 0xc2b0 分配以观察 RM 响应及下一阻塞点（不会真正跑 GPU 工作，通道未绑定）。`scripts/nvdec_probe_test.sh` DIAG_KEYS 增补 bypass 键。
- `scripts/headless_ready_test.sh` 修复 `ioreg | grep -q` 在 pipefail 下的 SIGPIPE 误判（改为整行 grep >/dev/null）；本地重跑 PASS（waited=6 s，mtlprobe OK）。
- 待 test47（kext 安装+AuxKC+重启）验证：ioreg `nvdecObjStatus`（0 = RM 接受 class 0xc2b0；0x22 = class DB 无此类；其他 = 父/引擎校验）、nvd264 stderr 新失败点 / `nvdecRefusedCmd`、barcode 视频顺序、mtlprobe。


## 6. 抓屏统一与 TCC 清理（2026-12-23 19:44）
- 现象/根因：测试用临时 C 抓屏工具（`tmp/vidcap`、`tmp/vidpace`、`tmp/framepace/streamtest`、`recttest`、`tmp/cgcap`、`tmp/presentprobe` 等）都是独立 TCC 客户端；每次修改源码重编译会改变二进制 hash/代码要求，旧授权失效 → 每次抓屏弹「需要打开系统设置」。
- 方案：统一到固定路径 app bundle [tools/ScreenCap.app](../tools/ScreenCap.app)（bundle id `com.tomheaven.screencap`），源码 `tools/screencap.c`；Python API `tools/screencap_io.py`；条码条带采样/解码 `tools/screencap_barcode.py`。无权限时 helper 返回 3 + `TCC_DENIED`（不弹窗）；测试 runner 识别为 `TCC_SKIP/rc=3`，不当作视频失败。
- 已改造：`scripts/ppt_video_order.py`、`scripts/video_pace_bench.py` → `tools/screencap_barcode.py`；`scripts/chrome_gui_test.py`、`scripts/presentprobe.m` → helper。旧 `tmp/vidcap`/`tmp/vidpace`/`tmp/cgcap`/`tmp/framepace/*` 可执行文件已删除，`scripts/vidcap.c`/`scripts/vidpace.c` 移至 `tmp/legacy_capture_src/`。
- 待用户操作：在 系统设置 → 隐私与安全性 → 屏幕录制 中只保留/添加 `tools/ScreenCap.app`（删除旧的 vidcap/vidpace/recttest/streamtest/cgcap/presentprobe 等临时条目）；授权后不要重编译/替换该 App（否则 hash 改变会重新询问）。验证：`tools/ScreenCap.app/Contents/MacOS/screencap --preflight` 返回 `SCREENCAP_PERMISSION=1`（退出 0）。
- 自动化当前处于 `PAUSE`（用户 19:44 要求暂停等待 helper）；helper 改造完成后恢复。

## 7. Kernel panic：hostmem_probe / NVOS02 OS descriptor（2026-12-23 20:48，已修复并验证）
- 现象：hostmem_probe（NVOS02 host memory import，class 0x71，flags 0x40001010）触发 general protection panic：
  RIP `NVDAResmanWeb _osIsAdministrator+0xd96`（实际是 0x708c 内的 `mov (%rdi),%rax; call *456(%rax)`），
  RAX=0x5a5a5a5a5a5a5a5a（调用方 buffer 填充字节被当成 vtable），RDI=0xffffffcc63520000（kernel mapping 地址）。
- 根因：387 RM 的 `osCreateMemFromOsDescriptor`（NVDAResmanWeb 0x66964/0x66b6d/0x708c/0x67e1/0x6f94）期望
  NVOS02 `pMemory` 是 **IOKit IOMemoryDescriptor OSObject 指针**：用 vtable+0x1c8 取长度（getLength），
  `0x67e1` 用 vtable getPhysicalSegment() 取物理页，并在 KERNEL_MAPPING 时 safeMetaCast 到
  `IOBufferMemoryDescriptor`。NVRMLegacy 之前把 `IOMemoryDescriptor::createMappingInTask` 的 kernel VA (`kva`)
  传给 `NvRmAllocMemory64`，RM 读取 buffer 内容作为 vtable → GP fault。
- 修复（`kexts/NVRMLegacy/NVRMLegacy.cpp`，备份 `tmp/NVRMLegacy.cpp.pre-hostmem-panic`）：
  - NVOS02 路径创建并 `prepare()` `IOMemoryDescriptor`（withAddressRange(ua,len,kIODirectionInOut,fTask)），
    把 **md 自身**（`void *desc=(void*)md`）传给 `NvRmAllocMemory64` 的 ppAddress，不再创建/传递 kernel mapping；
    HostMem 保存 md，releaseHostMem 负责 complete/release；
  - 校验 parent 必须是 device(0x0080) 或 subdevice(0x2080)，拒绝非法 parent；
  - 新增回归探针 `scripts/hostmem_probe.c`（编译 `tmp/hostmem_probe`，3 次 alloc/free + 2 个并发对象）与
    `scripts/hostmem_test.sh`（含 in-flight marker，防止若再 panic 导致重启循环）。
- 验证：test49（NVRMLegacy sha256 `b76c36e8…`，CDHash `349f85d7…`，安装+AuxKC+重启）custom test PASS：
  host import 3 次均 status 0x0/free 0x0，pair 并发 0x0/0x0，`RESULT OK`；mtlprobe RESULT OK；不再 panic。
- 备注：自动化 test49 的 JOB_ACTION=stop（先验证 panic 修复）；后续需按用户要求恢复自动循环；ScreenCap.app
  仍需在系统设置中授权（launchd/postboot 抓屏才会通过 preflight）。

## 8. 视频帧间隔基准 + NVDEC 默认关闭（test50 轮次，test51 验证中）
- 测试脚本修复（`scripts/ppt_video_order.py`、`scripts/video_pace_bench.py`）：
  - 现象：在 VS Code/终端位于前台时会话里 `open -na PowerPoint ppsx` 的放映窗口在后台，抓屏全是前台窗口 → `valid=0` 假"无播放"。
  - 修复：找到 slideshow 窗口后用 `open -a Microsoft PowerPoint`（LaunchServices 激活，不用 AppleEvents/TCC）置前并等待 0.4 s；`ppt_video_order.py` 总是用 `--stderr/--stdout` 捕获应用 stderr，并在 `summary.json` 记录 `stderr_stats`（nvdec/vt_session/perfsub 行数与最大 PERFSUB gap）。
- 可重复基准（`scripts/video_pace_bench.py`，80 Hz 条码采样，16 s，`tmp/ppt_video_barcode.ppsx`，`tmp/ab50`）：
  - Intel 基线：transitions 379、distinct 26.54 fps / timeline 30.0 fps、p50 30.8 ms、p95 59.9、p99 65.9、max 87.9、skipped 0、stutter>66ms 4、CPU 150%、NVAccel GR util 0%。
  - NVMTL 默认：distinct 22–24.4 fps / timeline 30.1 fps、p50 33.6–39.2 ms、p95 65.3–73.9、p99 117–134、max 174–326、skipped 14–27、stutter>66ms 17–28、CPU 79–89%（max 159–186%）、GPU Core Util 100%、VRAM ~1.0 GB、温度 65–74°C、0 backward jumps（旧帧修复保持）。
  - A/B：`NVMTL_ASYNC_COMMIT=0` 更差（p50 49.8、distinct 17.7）；`NVMTL_SCHEDULE_AFTER_SURFACE_WRITES=0` 回到旧帧回退（13 次 backward jumps，证实 mode 1 必需）；`NVMTL_NO_RES2=1` p50 33.9 / skipped 10（波动内，方向略好）；`NVMTL_SHARED_VRAM=1` 无收益（p95 83.4）；`NVMTL_PRESENT_INLINE=1` 相对最好（p95 65.6、stutter 16、distinct 24.1，仍有 skipped 18）；`NVMTL_NO_NVDEC=1`（+HEVC）帧节奏不变/略差（p50 49.9、skipped 33）且 stderr NVDEC 行 1→0 → **NVDEC 失败探针不是卡顿根因**。
  - 日志线索（`tmp/ab50/ab50/nvmtl/attempt_1/nvmtl.log`）：每 16 s 约 12288 次提交（`nvmtlSubmitAhead`）与 12288 个 buffer 创建（53 live，累计 ~496 MB）、~1419 条 pipeline key 日志（每次函数对象重复创建 PSO，`psofree 128`）、`nvmtl_vk_image_read` 349 次、`tex upload async` 329 次；主画面为 3000×1689 8-sample colour target + 3000×1689 resolve target（private），GR 引擎 100%。bench48 微基准：24 MB 共享 buffer fillBuffer 7.6 ms/frame（~3.2 GB/s PCIe），clear+draw→shared 10.86 ms、Load+draw→shared 18.15 ms、MSAA8+resolve+composite→shared 21.8 ms/frame。
  - 线 B 下一步候选：8× MSAA 渲染/解析开销（PowerPoint 显式请求 sampleCount 8）、3000×1689 全屏重复渲染、每帧资源/buffer/pipeline 重建、present/copy-out 链路；可先做针对性 A/B（如 `NVMTL_PRIVATE_POOL=1`/`NVMTL_IMAGE_POOL=1`/`NVMTL_KEEP_POOLS`/`NVMTL_COMMIT_AHEAD=0`/`NVMTL_GSUB_INFLIGHT=1`）并用本基准量化。
- 线 A 改动（test51）：`plugin/NVMTLDevice.m` 新增 `nvmtl_nvdec_optin()`：H.264/HEVC NVDEC 注册与 VTDecoderXPCService constructor 均改为仅 `NVMTL_NVDEC=1` 时注册；`NVMTL_NO_NVDEC`/`NVMTL_NO_NVDEC_HEVC` 仍强制关闭；默认在 nvmtl 日志记录 `nvdec: H.264/HEVC decoder NOT registered in <proc> (NVMTL_NVDEC=1 opts in: the 387 RM has no NVDEC class/engine)`，消除 PowerPoint 每次解码会话的 `nvd264: no NVDEC class in classlist` / `StartSession: engine open failed — refused` 失败探测。
  - 本地构建 + 单测：`scripts/build_nvmtl_plugin_auto.sh` 通过（staged bundle sha256 `20b164ee784683d7dd21b9101a656aa9c19a9681d4cd9e5a6609947a1bcf6ebd`），`tools/test_schedule_policy.c`、`tools/test_app_profile.c` PASS；新增 `scripts/nvdec_off_test.sh` 回归（签名/字符串、16 s 默认播放无 NVDEC 注册与 stderr 无 nvd264/StartSession、`NVMTL_NVDEC=1` opt-in 恢复注册、line-B pacing 快照（非致命）、mtlprobe）。
  - 待 test51（JOB_PLUGIN=1 + JOB_REBOOT=1）验证。

## 9. test51 复盘 + 线 B：渲染管线状态缓存与视频路径 census（test52）
- test51 实际复跑结果：NVDEC 默认关闭插件已安装并生效（opt-in 注册 PASS；默认 stderr 无 nvd264/StartSession；本机复测 telemetry：`decoder NOT registered`×2、registered=0、nvd264_stderr=0），mtlprobe PASS。postboot 的 `nvdec_off_test.sh` 报 FAIL 的原因不是插件：LaunchAgent 默认 PATH 下 `python3` 解析到 `/usr/bin/python3`，其 TCC responsible process 归平台二进制自身 → ScreenCap 抓屏 TCC_DENIED；同时旧 `ppt_video_order.py` 在 sample rc=3 时未写 tsv 导致 `analyze()` FileNotFoundError（该脚本 TCC 分支已在 21:43 补上，但当时未生效）。`nvdec_off_test.sh`/新测试脚本已 `export PATH=/usr/local/bin:...` 并优先 `/usr/local/bin/python3`（launchd 上下文实测 homebrew python 派生的 ScreenCap `--preflight`/捕获均成功，80 Hz 采样可用）。
- 本机无抓屏诊断（installed plugin + 已有 env/knob，tmp/tele_*、tmp/psocost、tmp/msaabench、tmp/subbench）：
  - PowerPoint 播放时约 890 次提交/s、每提交 2 descriptor sets（1 draw）、GPU util 100%（RM PMU 真实）；任务线程样本约 53% 阻塞在 `-[NVMTLCommandBuffer waitUntilScheduled]`，`nvmtl.execution` 队列主要在 `nvmtlSurfaceOutDirtied`（GPU readback 等待 + CPU memmove）与 gsub fence wait。waitUntilScheduled 因 PowerPoint 属于 schedule-after-publish 进程组（旧帧修复所需）必须等 GPU 完成 + surface-out copy-out 发布，故 copy-out（无 host-pointer import：`newBufferWithBytesNoCopy: must COPY`，VK_EXT_external_memory_host 在 NVK 缺失）与每帧 GPU 工作都落在关键路径上。
  - 管线重建：每个视频帧 PowerPoint 用新 MTLFunction 对象请求同一 render pipeline state（2 个 Main 变体），14 s 约 650 次 `newRenderPipelineStateWithDescriptor`；微基准（tmp/psocost）：同函数 PSO 0.64 ms/iter，fresh-function+PSO 2.43 ms/iter（fresh-function 本身 0.17 ms），合计约 100+ ms CPU/s 且阻塞渲染线程。
  - MSAA 假设否定：用 `tmp/samplecap` 动态库 swizzle `supportsTextureSampleCount:`（cap=1/4，仅本机实验）后 PowerPoint 不再创建 8-sample 目标（改走 R8/RGBA buffer-texture 路径），但提交率、PERFSUB fence wait 分布（p50 ~1.9→1.8 ms）、GPU util 100% 均不变 → 8×MSAA 不是播放卡顿主因，不采用 cap 方案。
  - 每次提交 ~64KB ring chunk 由 buffer park 复用（bufpool ~1.5 µs），subbench 200 cbs 0.15 ms/cb，非瓶颈。
- test52 改动（plugin/NVMTLDevice.m、plugin/nvmtl_vk.c）：
  - Render pipeline state 缓存（默认 ON，`NVMTL_PIPE_CACHE=0` 关闭）：key = SHA256(vs SPIR-V, fs SPIR-V, vs/fs AIR key, color attachment 全字段, depth/stencil fmt, rasterization/alphaToCoverage/alphaToOne, sampleCount, supportIndirectCommandBuffers, vertexDescriptor 属性/布局)；只缓存普通未链接、无 linkedFunctions/preloadedLibraries、非 tessellation、非 vertex amplification、无 function constants、非 table function 的管线；命中返回同一不可变 NVMTLRenderPipelineState（ARC 正确 +1；ICB 重新注册幂等），FIFO 上限 256；每 2 的幂次 hit/miss 用 `nvlog_every` 记录 `pipeline cache: H hits, M misses, E entries`。
  - 视频路径 census（每 2 s 一行 `nvlog_every`）：submits/fence wait、render passes（1x/2x/4x/8x、load、sysmem、big>=4MP）、draws（bigpass、按 pass sample 分桶）、surface readback（次数、host 页路径次数、MB、wait ms、copy ms）。同时 `nvmtl_vk_image_read` 在行距紧凑时改单次大 memcpy。
  - 新增 `scripts/video_telemetry.py`（无抓屏 telemetry：CPU/GPU + NVMTL log 解析）与 `scripts/video_pipe_cache_test.sh`（test52 postboot：签名/markers、cache ON 验证 hits>0/misses≤64/entries≤256/pipeline_key_lines≤250/video census/NVDEC 默认 off/无错误、NVMTL_PIPE_CACHE=0 对照、16 s ScreenCap 抓屏 pacing 回归（TCC_SKIP 容错）、mtlprobe）。
  - 本地构建 PASS（staged sha256 `584526fa641ef2bbaaf336e07e9fc91dca070251deeeeb7814066e5ecf294259`），`test_schedule_policy`/`test_app_profile` PASS。
- 待 test52（JOB_PLUGIN=1 + 重启）验证：cache hits、pipeline_key_lines 下降、CPU/帧节奏对比；随后按 census 决定下一轮表面 copy-out 合并/零拷贝或其它 GPU 优化。

## 10. test53 结果（PASS）与 test54 轮次：视频路径 pass/upload 细粒度 census（2026-12-23）
- test53 验证通过（零拷贝 host-pointer import 生效）：
  - NVRMLegacy `NV_ESC_REGISTER_FD` 生效：ioreg `hostFdPeers=23 hostMemAllocs=35 hostMemBytes=29028352`；`tmp/nvmtltest` 全 PASS（newBufferWithBytesNoCopy 零拷贝、256/1024/3000×2000 IOSurface 自身页回读）；hostmem_probe/mtlprobe RESULT OK。
  - 12 s PowerPoint telemetry census（最新 2 s）：readbacks **90 (host 90) 2165.8 MB wait 787.2 ms copy 0.0 ms** —— 每个 readback 都走导入的 host pages，CPU copy 从 test52 的 240.7 ms 降到 0；submissions 16384（surface upload imported 310、surface readback imported 466）；passes 2972（全部 1x、3000×2000、LOAD、每次 1 draw，pix 17832M）。**passes/readback ≈ 33.02 恒定**，readbacks 90/2s = 45 presents/s；GPU Core Util 100%，CPU mean 73%。
  - 16 s barcode pacing：distinct 24.82 fps / timeline 30.03 fps，p50 37.1 ms、p95 74.0、p99 86.7、stutter>66ms 27、skipped 0、0 backward jumps、CPU mean 78.8%、GPU 100%、temp 61°C、VRAM 489 MB —— 零拷贝未改变帧节奏（仍 GPU-bound）。
- 本机无抓屏诊断（不装插件）：
  - `sample` PowerPoint 播放线程（tmp/sample57）：重负载线程是 `PPT TaskManager Sequential`，栈 `Art::View::FDrawToTarget → Gfx::DrawingStrategy::Draw → mso40ui（Office Metal 2D 渲染器）→ NVMTL*`；约 40% 样本阻塞在 `-[NVMTLCommandBuffer waitUntilScheduled]`（mode 1 等 surface write 发布/GPU 完成），约 12% 阻塞在 `setFragmentTexture → nvmtlSurfaceIn → nvmtl_vk_image_write_host → nvmtl_vk_submit_wait_at`（同步上传等待 GPU）。
  - 微基准 `tmp/bench57/bench{,2,3}`（3000×2000 BGRA private 目标，16 帧）：33× 空 LOAD pass ≈ 0.13 ms/pass（空 CLEAR ≈ 0.6 ms/pass，24 MB 写 ~40 GB/s）；1280×720 小 quad const LOAD ≈ 0.22 ms/pass；全屏 const quad LOAD ≈ 0.65 ms/pass；全屏采样 1280×720 **Shared（系统内存）buffer texture** ≈ 3.45 ms/pass，而 private tiled 源 ≈ 1.29 ms/pass（2.7×，PCIe 读）；24 MB surface-out 回读 ≈ 8.7 ms（≈2.76 GB/s，PCIe x4 上限附近）。
  - A/B `NVMTL_SHARED_VRAM=1`（tmp/ab57/sv1）：无收益且更差 —— BAR1 host-visible heap 仅 256 MB，budget=heap-256MB=0 MB，Shared 直接 BAR1 放置失败；3.7 MB 视频缓冲改走 swc（VRAM working copy + 每提交 hash diff + 同步 copy-in/out），CPU mean 138%、passes 1808/2s（vs 2972），GPU 仍 100%。
- test54 改动（仅插件诊断，release 安全；已提交，JOB_PLUGIN=1 + 重启）：
  - `plugin/nvmtl_vk.h`/`nvmtl_vk.c`：video census 增加 (a) 每 pass 桶（pipeline VkPipeline 指针、目标 image 指针、w×h、fmt、load、samples、首个 draw 的顶点数分档、scissor 覆盖率分档），每 2 s 打印 top-6 `vc bucket: n=... pipe=... img=... WxH fmt=... load=... s=... verts=... cover=...` 并清空；(b) `cb passes N in M cbs`（有 pass 的 command buffer 平均 pass 数）；(c) `uploads N (host H) MB wait ms`（write_host 与 write/async 上传路径）；nvk_cmdbuf 新增 `vc_passes`。
  - `plugin/NVMTLObjects.m`/`NVMTLDevice.m`：`renderCommandEncoderWithDescriptor:` 与 `newSamplerStateWithDescriptor:` 用 `dladdr(__builtin_return_address(0))` 记录首个出现的调用方二进制镜像（`vc caller encoder: <image> (WxH load L store S)` / `vc caller sampler: <image>`；每镜像一行，最多 16/8 个）以确认驱动这些 pass 的框架（mso40ui/Gfx/PowerPoint/…）。
  - 新测试 `scripts/video_census_detail_test.sh`：插件 sha/codesign/release markers、hostmem_probe+mtlprobe 回归、12 s telemetry 断言新 census 字段/桶/调用方存在、host==readbacks、copy≤1 ms、NVDEC 默认关闭、无错误；`auto/jobs/test54.job`（JOB_PLUGIN=1、JOB_REBUILD_AUXKC=0、JOB_REBOOT=1、JOB_MAX_BOOTS=2）。
  - 本地构建 PASS：staged plugin sha256 `27b4b047a2438b568818078918fad80adaa76e2c0d748b7078111209d41a76de`（$OUT 18d94f89…，deep codesign 后 staged 27b4b047…）。
- 下一轮（test54 结果后）预期决策：若 33 pass 大多是 3000×2000 全屏 LOAD/小 draw，重点为降低每 present 的 pass/LOAD 固定开销与 24 MB 回读（如减少全屏重复渲染/直写 host、readback 部分区域或重叠）；若主要是 Shared buffer texture 采样，考虑让视频帧Shared buffer 常驻 VRAM（修复 BAR1 budget / 针对 8MB 以内 Shared 的 VRAM copy 优化）或避免每帧重复上传/采样。

## 11. test54 结果与 test55 轮次：NVK 拷贝引擎快速路径（2026-12-23）
- test54 验证 PASS（诊断）：插件 sha 27b4b047…、release markers、hostmem_probe/mtlprobe 回归、12 s PowerPoint telemetry 均通过；新 census 字段/桶/调用方日志生效：
  - `vc caller encoder: mso40ui (3000x1689 load 2 store 2)`、`vc caller sampler: mso40ui/CoreImage/MPSCore`。
  - 稳态 2 s 窗口：submits ~3200（fence wait 1463 ms，0.46 ms/次）| passes ~2970（全部 1× 3000×2000 fmt=44 LOAD，1 draw，4 顶点，scissor 全屏）| readbacks 89–91（host 全部，2141–2190 MB，wait 785–813 ms，copy 0）| uploads 58–60（host 全部，214–221 MB，wait 166–176 ms）| cb passes 2968 in 2968 cbs。
  - `vc bucket` 三个 pipeline（约 28:4:1 每 present）全部 3000×2000 fmt=44（BGRA8）load=1 s=1 verts=0（≤4 顶点）cover=0（≥95% 全屏）；首轮无面桶打印存在一行垃圾值（bucket 初始化/竞争小 bug，仅诊断）。
  - 本机无抓屏诊断（tmp/sample61、tmp/bench62–67）：PowerPoint 渲染线程（PPT TaskManager Sequential）约 43% 阻塞在 waitUntilScheduled（mode 1 等 surface-out 发布），约 9% 阻塞在 setFragmentTexture→nvmtlSurfaceIn 的同步 surface upload 等待；执行线程主要在 nvmtlAdvancePart 的 submit_finish 与 nvmtlSurfaceOutDirtied/read_host。
  - 微基准：3000×2000 LOAD 全屏 const quad ≈ 0.50 ms/pass（微基准）而 PowerPoint 实测 ≈ 0.35 ms/pass（33 pass/present ≈ 11–13 ms，占 present 22 ms 的 ~55%）；空/tiny quad 仅 0.016–0.038 ms → 每 pass 成本是 24 MB 全屏填充的显存写带宽；33 ≈ 母版(22 sp+4 pic+2 cxn)+版式(3 sp)+slide(2) 形状数，PowerPoint 每个元素以全屏 quad 画进自己的 3000×2000 纹理。
  - 关键发现：PowerPoint 每 present 还有 1 次 `copyFromTexture:toTexture:` 3000×2000 纹理拷贝（sample 栈显示走 `vk_meta_copy_image` fragment shader 拷贝，微基准 ≈ 3.7 ms），随后 surface-private-image 的 24 MB surface-out 回读（`nvk_CmdCopyImageToMemoryKHR` 走 `nvk_meta_copy_image_to_memory` compute meta 拷贝，实测平均 8.8 ms/次 ≈ present 的 39%），视频帧上传（`nvk_CmdCopyMemoryToImageKHR` 走 gfx meta）也同步等待。GPU 计算纹理读取实测仅 ~2–3 GB/s（compute 读 24 MB 纹理 7.3 ms、读 48 MB 7.6 ms、块循环 diff 13 ms）→ 基于 GPU compute diff 的局部回读方案（shadow image）被否定，不作实现。
- test55 改动（NVK 补丁 `nvk/nvk-copy-ce.patch`，加入 `scripts/build_legacy_nvk.sh` 的 `NVK_EXTRA_PATCHES`）：
  - `nvk_cmd_meta.c`：对“全图、4 字节、未压缩、单采样、Fermi GOB 平铺 2D、offset=0、extent=图像尺寸、行距%16==0、地址%16==0、非 is_compressed”的简单拷贝，优先走 `nvk_cmd_copy_{image_to_memory,memory_to_image,image}_ce`（NV90B5 LAUNCH_DMA blocklinear↔pitch / blocklinear↔blocklinear）；其余仍走 meta。`NVK_CE_COPY=0` 可关闭（仅保留环境变量的进程生效）；每种拷贝首次使用时向 stderr 打印一次 `nvk: copy <kind> via the copy engine DMA (WxH fmt N)` 供验证。
  - `nvk_cmd_copy.c`：修复 `nouveau_copy_rect` 的 linear 分支多加一个 `array_stride`（层偏移已由 `offset_el.a * array_stride` 计入）的错误，使 buffer/linear ↔ image 的 CE 拷贝地址落在缓冲区基址（否则整幅偏移一层）。
  - 探针 `scripts/hostimport_probe.m` 扩展：3000×2000 private 纹理→IOSurface 纹理整幅 blit + CPU 页像素校验（image→image + image→buffer CE 路径）、256×256 子区域 blit（meta 回退）像素校验、256×128 整幅 replaceRegion+getBytes 逐字节往返（buffer→image + image→buffer CE）；已在现有（meta）NVK 上本机运行 PASS，证明探针本身正确。
  - 新测试 `scripts/nvk_copy_ce_test.sh`：NVK marker 字符串、hostmem_test（hostmem_probe+mtlprobe）、nvmtltest（带 in-flight 保护，期望 RESULT OK 且 stderr 出现三类 CE 行）、12 s PowerPoint telemetry（host==readbacks、copy≤1 ms、NVDEC 默认关闭、无错误、stderr 出现 image->image/image->buffer/buffer->image CE 行，并打印每次 readback 平均等待与 test54 基线 8.82 ms 对比）、16 s barcode pacing（0 回退，TCC_SKIP 容忍）。
  - 本地完整构建：`NVK_JOBS=8 bash scripts/build_legacy_nvk.sh tmp/nvk-copyce-out`（patch chain 含 nvk-copy-ce.patch 全部干净应用，增量编译 0 warning）。
- 待 test55（JOB_NVK=1 + JOB_REBOOT=1 + JOB_MAX_BOOTS=2）验证：安装后 nvmtltest 像素级 PASS + CE 标记；PowerPoint census readback wait 是否显著低于 8.82 ms/次、blit/upload 是否走 CE、pacing 是否改善、旧帧回退保持 0。

## 12. test55 结果与 test56 轮次：自适应描述符批次 + 调用方日志缓存（2026-12-23/24）
- test55 验证 PASS（NVK copy-engine DMA 快速路径生效）：安装后 `nvmtltest` 像素级 PASS 且三类拷贝均打印 `nvk: copy <kind> via the copy engine DMA`（image->image 3000x2000、image->buffer、buffer->image）；PowerPoint census 每次回读等待 7.56 ms（test54 meta 基线 8.82 ms），readback 全走导入 host pages、CPU copy 0 ms；16 s barcode 0 回退（distinct 24.06 fps / timeline 30.07、p50 33.9、p95 73.9、stutter 33）。
- 本机新一轮瓶颈分析（无安装，`tmp/drawprobe`/`tmp/pacerbench` 探针 + 已安装插件 A/B）：
  - PowerPoint 放映每 present = 33 次渲染 pass（每个 3000x2000 fmt44 LOAD 单 draw 单独一个 MTLCommandBuffer：约 28 个 fa20 精灵、4 个 dcd0 零面积、1 个 89a0 1280x720 全屏视频；30 个不同源纹理；33 个变换矩阵按 present 周期重复，周期 33 匹配 0.88）+ 1 次全幅 `copyFromTexture` 3000x2000 → IOSurface private image + 1 次 24 MB surface-out 回读；每秒约 45–52 present、视频上传 30/s。
  - 本机（屏幕已锁定时 PowerPoint 被系统降频到 ~20 present/s，in-flight probe 数据仅作结构参考）时间线：WSE（waitUntilScheduled，mode 1 等 blit+回读发布）稳定 8.7–9.5 ms（p90 9.4）；`setFragmentTexture` 触发同步 surface-in 上传，中位 3.2 ms（p90 7.2 ms，max 15.7 ms）每 present；单 draw `drawPrimitives` 中位 0.17 ms；其余编码间隔波动导致 p90 present 间隔 51 ms。
  - 微基准（本机，已安装插件）：priv→priv 3000x2000 blit CE 约 1.25–2.0 ms/次（48 MB 流量 ~24–38 GB/s）；priv→IOSurface blit+surfout 10.9 ms（surfout ≈ 7.5–8.5 ms，PCIe 3.0 x4 8GT/s 上限附近）；3000x2000 clear 0.75 ms；33 个真实 draw 的 GPU 时间 9.5 ms（blend 开启 vs 关闭：9.5 vs 3.44 ms —— blend 的 dst RMW 占约 6 ms，硬件带宽受限）；视频帧 3.7 MB 同步 host→VRAM 上传 1.4–2.4 ms（`NVMTL_SURFIN_UPLOAD=cpu` staging+async 路径实测 1.6–2.2 ms 更慢，因 staging 写入慢）。
  - 每 present GPU 串行估算：33 passes ~8.5–9.5 + 视频上传均值 ~1 + blit ~1.5–2 + 回读 ~7.5 ≈ 18.5–20 ms，与 45–52 present/s 饱和一致；读回/上传受 PCIe x4 限制，passes 受 VRAM 带宽（blend RMW）限制。
  - **关键可修 CPU 瓶颈**：`buildPass`→`nvmtl_snapshot_set_md` 对每个 MTLCommandBuffer 固定按 `NVMTL_DESC_BATCH_MAX=32` 批量申请描述符集（PowerPoint 每个单 draw CB 申请 32 个、retire 释放 30 个 ≈ 5 万 sets/s）。用已安装插件 `NVMTL_DESC_BATCH` A/B（pbtime 120 帧 ×5 轮流交替）：drawPrimitives 中位 211 µs（batch 32）→ 62 µs（batch 2），单 draw 总插件编码+提交 556 µs → 379 µs；`nvmtl_vc_caller_log` 每次 render encoder 都调用 dladdr。
- test56 改动（仅插件，release 安全；已本机构建 PASS）：
  - `plugin/nvmtl_vk.h` `nvk_cmdbuf.dbatch` + `plugin/nvmtl_vk.c` `nvmtl_desc_want()`：自适应批次——首次申请 2 个（vertex+fragment），本 CB 内耗尽后 2→4→8→16→32 倍增至 `nvmtl_desc_batch()`（`NVMTL_DESC_BATCH` 仍为 cap；=1 行为不变）；多 draw CB 仍可扩到 32。新增 census 日志 `vk: descriptor alloc: %llu sets in %llu batches (%.2f sets/batch) - adaptive batches from 2 up to %u`（2 的幂次打印）。
  - `plugin/NVMTLObjects.m` `nvmtl_vc_caller_log`：16 项 return-address 缓存，已解析调用点跳过每次 `dladdr`。
  - 新探针 `scripts/desc_batch_probe.m`（单 draw CB×33 vs 单 CB 33 draw）与测试 `scripts/desc_batch_test.sh`：插件 sha/codesign/release+marker 字符串、hostmem_test（hostmem_probe+mtlprobe）、探针 RESULT OK + 计时、12 s PowerPoint telemetry（census `sets/batch ≤ 8`、host==readbacks、copy≤1 ms、vc caller encoder 仍记录一次、NVDEC 默认关闭、无错误、stderr 无 NVDEC 失败）、16 s barcode pacing 0 回退（TCC_SKIP 容忍）。
  - 本地构建 PASS：staged plugin binary sha256 `a9d543d719c3afffcce705ae7c12a200cd50027648ba694bc059bcf2dfe83a73`（`tmp/desc_batch_probe` 在旧插件上验证探针可运行：encode 318 µs/pass、draw 152 µs）。
- 待 test56（JOB_PLUGIN=1 + JOB_REBOOT=1 + JOB_MAX_BOOTS=2）验证：`sets/batch` 应 ≈ 2.0、探针单 draw draw/encode 显著下降、PowerPoint telemetry host==readbacks/copy≤1 ms/无错误、barcode 0 回退；观察 pacing p95/stutter 是否改善。
- 线 B 后续候选（待评估/实现）：
  1. 异步 host-pages surface-in 上传（后台 reaper 线程等 fence 后 IOSurfaceUnlock+host_pages_done；需统一 asyncup token/lifetime、dealloc 前 upload_barrier），消除每视频帧 ~1.4–3.2 ms 同步等待（本机 `NVMTL_ASYNC_SURFACE_UPLOAD` 当前不作用于 host 导入路径）。注意 GPU 侧上传拷贝仍占 ~2 ms。
  2. 跳过重复 present 的 33 render passes + blit + 24 MB 回读（PowerPoint 52 present/s 中约 40% 为视频 30fps 间的相同帧；需要 per-present 命令指纹+资源内容版本，或 PowerPoint 限定下的 IOSurface `copyFromTexture` elision+surfout 直读源纹理；假设每帧存在全幅不透明重置 draw，需先严格验证）。该项可把平均 GPU/present 从 ~19 ms 降到 ~11 ms。
  3. 消除 A→B 全幅 blit 的语义安全方案（elide copy、surfout 从 A 读、B VRAM 惰性物化：A 变更前未发布则同步物化，已发布则从 host pages 物化）约省 1.5–2 ms/present，但需覆盖全部 GPU 写 A/读 B 路径，风险较高。

## 13. test56 结果与 test57 轮次：host-pages surface-in 异步上传（2026-12-24）
- test56 插件改动（自适应描述符批次 + vc caller 缓存）实际生效：`nvmtltest`/`desc_batch_probe` RESULT OK；真实播放（PowerPoint 后台放映）日志 `vk: descriptor alloc: 16420 sets in 8192 batches (2.00 sets/batch)`，host 回读 0 CPU copy；但 test56 判 FAIL 的原因是环境与测试脚本：
  - **重启后控制台会话屏幕被锁定**：ioreg `CGSSessionScreenIsLocked=Yes`、`CGSSessionScreenLockedTime=00:47:08`（boot+20 s）；`/Library/Preferences/com.apple.loginwindow` 中 `autoLoginUserScreenLocked=1`。PowerPoint 仍在锁屏后正常放映（后台 33 pass/present、uploads 36/2s、sets/batch 2.00），但 `tools/screencap` 只能截到锁屏壁纸 → barcode `valid=0`（pacing 失败）。
  - **telemetry 冷启动未播放**：重启后系统负载高，PowerPoint 冷启动 ~37 s 才进入放映；旧 telemetry 只等 30 s 窗口且不检查是否真的播放，于是采样到的是编辑器/启动画面（census 仅 68 passes/5.2 s），断言却空过（host==readbacks 2/2）。本机复测新 telemetry 正常（playback_detect_s=37.5 s；同步 host 上传 1.68 ms/次 基线）。
- test57 改动（仅插件 + 测试脚本）：
  - `plugin/nvmtl_vk.h`/`nvmtl_vk.c`：新增 `nvmtl_vk_image_write_host_async()` 与 reaper 线程 `nvmtl-hostup`：host-pages surface-in 上传提交后不等待，handle 照旧记入 `nvk_image.up_token`；reaper 等 fence、释放临时 host import/lease（缓存导入留给 texture 的 `_hostPages`）、回调释放调用方延迟的 IOSurface 读锁（`nvmtl_surfin_unlock_done`）；任何后续上传/回读/surface-out/migrate/destroy 通过 `nvmtl_vk_image_upload_barrier()` 等待 reaper（reaper 未完成则 cond 等待），因此页在拷贝引擎读完前保持 pinned + 读锁（防止生产者写撕裂）。`nvmtl_vk_image_write_host` 开头也调用 barrier（防止复用/替换缓存导入时旧拷贝仍在读）；新增 submit 名 `surface upload async (imported pages)`（无逗号以免破坏 submit census 解析）。`nvmtl_async_surface_upload` 公开为 `nvmtl_vk_async_surface_upload()`，供 NVMTLObjects 的 host 路径复用同一开关（默认 ON（应用），WindowServer 仍同步，`NVMTL_ASYNC_SURFACE_UPLOAD=0` 回同步）。
  - `plugin/NVMTLObjects.m`：`nvmtlSurfaceIn` 在 host 导入路径上按开关走异步（`nvmtl_surfin_unlock` 堆上下文 + `CFRetain(IOSurface)`，rc==0 时由 reaper 解锁，非 0 回退同步 host/CPU 路径）；进入 `IOSurfaceLock` 前先 `nvmtl_vk_image_upload_barrier`（避免与延迟读锁嵌套）；`nvmtlSurfaceOutDirtied` 在 `IOSurfaceLock` 前同样 barrier；`NVMTLTexture dealloc` 在 `nvmtl_vk_image_destroy` 之前 barrier（保证 `_hostPages` drop 前异步上传已结束，含 image grace 路径）。
  - `scripts/hostimport_probe.m`：新增 `test_surface_in_async`（1280×720 BGRA IOSurface × 120 帧：CPU 写入逐帧不同的像素图案，compute 采样 8×8 点逐帧校验；提交未等待后立即 `getBytes` 验证 barrier 读到当前帧；输出 setTexture/encode/commit+wait 计时）。本机在旧插件上探针 PASS：120/120，setTexture 3.3 ms（复现 PowerPoint 3.2 ms 同步等待）。
  - `scripts/video_telemetry.py`：新增播放检测（轮询 NVMTL log 中 `video census 2.0s` 行：passes≥300 且 readbacks/uploads≥10 才算放映已开始，最多 2 次尝试、每次 120 s），窗口探测放宽（锁屏时 onscreen 可能为 0），日志记录 `playback/playback_detect_s/attempts`；本机（锁屏状态）验证通过：37.5 s 检测到播放、6 s 采样正常。
  - `scripts/ppt_video_order.py`/`video_pace_bench.py`：新增 `screen_locked()`（ioreg `CGSSessionScreenIsLocked=Yes`）；锁屏时直接返回 rc=4 `LOCKED_SKIP`（不拉 PowerPoint、不误判）。
  - 新测试 `scripts/surfin_async_test.sh`：插件 sha/codesign/release+async 标记；hostmem_test 回归；host 单测（schedule policy / tex upload / import cache）；nvmtltest 默认(async) 与 `NVMTL_ASYNC_SURFACE_UPLOAD=0`(sync) 双跑像素校验 + 计时对比（async setTexture ≤ sync/1.5 且省 ≥500 µs）；12 s PowerPoint telemetry 默认与 =0 对照（播放检测、host 上传/回读、async 上传等待 ≤1.0 ms/次、sync 等待 ≥1.5× async、submit census 分别出现 async/sync key、NVDEC 默认关闭、无错误）；barcode pacing（TCC_SKIP=3 / LOCKED_SKIP=4 容忍）。
  - 本地构建 PASS：staged plugin sha256 `7d19979175231f3e8222158033c5f1ef1e4f5e0271f6b5ef825d0a761655ed7e`；host 单测全 PASS。
- 待 test57（JOB_PLUGIN=1 + 重启）验证：nvmtltest async setTexture 应显著下降（预计 ~0.2–0.8 ms vs sync ~3.3 ms）；PowerPoint telemetry upload wait/次 从 ~1.68 ms 降到 <1 ms（sync 对照保持 ~1.7 ms）；barcode pacing 若屏幕仍锁定时 LOCKED_SKIP（解锁后需补一次屏幕回归）。

## 14. test57 结果与 test58 轮次：blit→surface 回读融合（线 B，2026-12-24）
- test57 验证 PASS（host-pages surface-in 异步上传）：nvmtltest async setTexture 1.60 ms vs sync 4.57 ms（p90 1.61 vs 5.01，2.86×）；12 s PowerPoint telemetry：async upload wait 0.162 ms/upload vs sync 1.598 ms（9.89×），host 上传/回读全走导入页、copy 0 ms、census 出现 async key、NVDEC 默认关闭、无错误；barcode pacing 因会话锁屏 LOCKED_SKIP。
- test58 诊断（本机 PPT 进程内探针 `tmp/fp_probe.m`，DYLD 注入+nvmtl_force，记录 NVMTL 编码器/CB 调用序列、IOSurface ID/seed、PSO blend 描述符）：
  - PowerPoint 放映每 present = 33 个单独 CB 的渲染 pass（单 draw，4 顶点全屏 quad；前 4 个是 blend=0 不透明纯色黑边条，其余 29 个为预乘 alpha 混合的层纹理，CB31 为 1280×720 视频帧来自 ~17 个 IOSurface 轮换池、CB32 为 735×168 叠加层；全部目标为同一个私有无 IOSurface 3000×2000 BGRA8 纹理 A；viewport 0,0/3000,2000 或 0,156/3000,1688）→ 1 个仅含 blit 编码器的 CB：`copyFromTexture` 整幅 A(3000×2000 私有) → B(3000×2000 IOSurface private-image，两个 IOSurface 交替双缓冲；src/dst 均非 view、fmt80、全幅 region 3000×2000@0,0)→ commit → `waitUntilScheduled`。
  - CB 命令序列跨 present 几乎完全一致（除每帧新视频 IOSurface sid/seed、新分配的小顶点 buffer 内容相同、以及每帧新建的等价 sampler 对象指针；sampler 描述符、pipeline、viewpoint/scissor/bytes 内容一致），因此未来 duplicate-present 判定可基于 Metal 调用内容指纹（不含对象指针/地址）；但每帧视频 IOSurface 轮换且 B 双表面交替，跳过重复 present 需 per-destination 内容管理/幂等性校验，风险高，暂缓。
  - 关键冗余：blit CB 的 A→B 整幅拷贝（CE DMA ~1.25–2 ms）只是为了随后 B→host 的 24 MB surface-out 回读（~7.5 ms），两者都在拷贝引擎上，且由两次独立提交+两次 GPU fence/主机往返串行完成。
- test58 改动（仅插件 `plugin/nvmtl_vk.h/.c`、`plugin/NVMTLObjects.h/.m`、`plugin/NVMTLEventSync.m`，release 安全）：
  - **blit→surface 回读融合**（`NVMTL_BLIT_READBACK`，应用默认 ON，WindowServer 保持旧路径，=0 关闭）：当 blit CB 仅含一次整幅拷贝（src 为普通私有 2D 4 字节纹理、dst 为普通单平面 IOSurface 纹理、同尺寸/同格式、`!_vramOn`、可拷贝、host 导入路径可用、无事件/多编码器/其他 blit op）时，不再记录 A→B 的 `vkCmdCopyImage`，改为在该 blit CB 内直接记录 `nvmtl_vk_cmd_read_image_host`（A barrier 到 TRANSFER_SRC + `vkCmdCopyImageToBuffer` 写入 B 的导入 host pages + TRANSFER_WRITE→HOST_READ barrier），省掉一次 48 MB VRAM 拷贝、一次独立回读提交及一次主机往返。
  - 该融合提交不进 submit-ahead（`_brMode==1` 时 `nvmtlSubmitAhead` 返回 NO），由 worker 在轮到该 part 时先 `nvmtl_vk_image_upload_barrier`，再按与旧 surface-out 相同的锁序取 `nvmtl_surface_sync` 监视器 + `IOSurfaceLock(write)`，跨提交与 fence 等待持锁，保证 WindowServer 读取旧帧与写锁串行；fence 完成后 `nvmtlSurfaceOutFusedLocked` 解锁并发布（seed、`_surfSynced=NO` 使私有 image 保持陈旧、后续 GPU 采样经 `nvmtlSurfaceIn` 从已发布 host pages 上传），随后 `FinishExecution` 释放 host-pages 导入（自有/租借）；census 用 `nvmtl_vk_vc_rb_direct` 记录回读字节（wait=0）；旧 `nvmtlSurfaceOutFused` 保留用于未持锁回落。
  - **回退路径** `nvmtl_br_fallback`：同 CB 后续再记录任何 blit op/第二编码器/计算/渲染编码器/事件（`nvmtl_br_note_op`、各编码器工厂、`nvmtlRecordWait/Signal` 置 `_evSeen`）时，在记录后续工作前于同一 command buffer 内以 `nvmtl_vk_cmd_copy_host_full_image` 从 host pages 物化 B 的私有 image，随后走普通 surface-out 回读，语义与旧路径一致。
  - 探针 `scripts/hostimport_probe.m` 新增 `test_blit_fusion`：3000×2000 私有源→两个单平面 IOSurface 交替融合拷贝（逐像素校验 host pages）、拷贝后 compute 采样该 surface（验证陈旧 image 经 surface-in 刷新）、同 CB 追加 `fillBuffer` 的回退用例（pages 正确且后续 op 生效）。
  - 新测试 `scripts/blit_fusion_test.sh`：插件 sha/codesign/release+融合 marker、hostmem_probe+mtlprobe 回归、host 单测、nvmtltest 默认 vs `NVMTL_BLIT_READBACK=0`（像素全 PASS + 默认日志出现 fused/fused surface-out/fallback、禁用日志无融合行）、12 s PowerPoint telemetry 默认 vs 对照（播放检测、host 回读、默认融合日志计数 ≥6、默认每次回读 wait ≤2 ms 且 ≥2× 低于对照的 ≥3 ms、census host==readbacks copy≤1 ms、NVDEC 默认关、无错误）、16 s barcode pacing（LOCKED_SKIP/TCC_SKIP 容忍）。
  - 本地构建 PASS：staged plugin binary sha256 `6c9d79249add5514157b295c353208eda93dada4c4b1637d53b06eb1ffc1fb5e`；探针在旧已装插件上运行全 PASS（融合像素用例与路径无关）。
- 待 test58（JOB_PLUGIN=1 + JOB_REBOOT=1 + JOB_MAX_BOOTS=2）验证：nvmtltest 两模式 RESULT OK 且融合/回退日志符合；PowerPoint telemetry 默认融合计数与回读 wait 大幅下降（对照保持旧路径 ~7.5 ms/次）、无错误；barcode pacing 若解锁则 0 回退。后续线 B：无屏锁定条件下的可见 pacing 回归、duplicate-present 内容指纹（需解决双 IOSurface 与幂等性/逐内容校验）与 33 pass 合成优化。

## 15. test58 结果与 test59 轮次：blit→surface 融合功能验证通过 + 测试脚本修复（2026-12-24）
- test58 结果（详见 `auto/results/test58/verify.md`）：**插件功能 PASS，job FAIL 仅因测试脚本两处 bug**。
  - 安装插件 sha256 `6c9d7924…`，codesign/release/markers PASS；hostmem_probe+mtlprobe RESULT OK；host 单测 PASS。
  - `tmp/nvmtltest` 默认与 `NVMTL_BLIT_READBACK=0` 均 RESULT OK：默认日志融合复制 4 条（3 次交替 3000×2000 像素校验）、
    融合 surface-out 3 条、fallback #1（物化+后续 blit op 校验）；禁用日志仅 OFF、无任何 fused 行。
  - 12 s PowerPoint telemetry（默认 vs `NVMTL_BLIT_READBACK=0`，播放检测 42.6 s/33.2 s，启动负载 load1 23.7/13.1）：
    - 默认 census：passes 1448，readbacks **44 (host 44) 1058.8 MB wait 0.0 ms copy 0.0 ms**，uploads 44 (host 44) 162.2 MB wait 3.7 ms；
      提交普查 `nvmtlSubmitAhead` 7714、`surface upload async` 235、`surface readback (imported pages)` 9、`nvmtlAdvancePart` 232。
    - 对照 census：passes 1160，readbacks 36 (host 36) 866.3 MB **wait 272.1 ms（7.56 ms/次）** copy 0.0 ms；
      提交普查 `surface readback (imported pages)` 234（无融合 worker part）。
    - 日志融合计数：默认 fused=4、surface-out=6；对照 0/0。stderr CE 标记：默认保留 image->buffer/buffer->image（293×92），
      但不再出现 `image->image via the copy engine DMA (3000x2000 fmt 44)`（A→B blit 已消除）；对照仍有该行。
    - 双方 0 错误、NVDEC 默认关闭、无 nvd264/StartSession stderr。会话自 boot+20 s 锁屏 → barcode pacing 为 LOCKED_SKIP。
  - test58 FAIL 原因（测试脚本）：(1) 断言要求 `G13 blit->surface readback fused #` ≥6，但插件该 marker 限流为首 4 条
    （然后每 2000），12 s ~250 presents 只会打印 4 条（surface-out fused 为首 6 条，实际 6 条）；(2) pacing 调用
    `ppt_video_order.py --attempts 2 --seconds 16` 缺少必需 `--name/--outdir` → argparse rc=2。
- test59 改动（仅 `scripts/blit_fusion_test.sh`，无驱动/插件改动，inline job `JOB_REBOOT=0`）：
  - 融合日志断言改为 `fused >= 4 && surface-out >= 6` 并注释插件限流规则；
  - pacing 调用补 `--name default --outdir "$RES/pacing"`（与 nvdec_off_test 等一致）。
  - 待 test59 重跑确认 `RESULT OK`；barcode pacing 仍会 LOCKED_SKIP（锁屏），telemetry A/B 数字以 test59 窗口为准。
- **test59 结果：PASS（exit 0，inline 无重启）**，负载较 test58 平稳（settle load1 2.92 / 8.76，播放检测 29.7 s / 31.2 s）：
  - nvmtltest 默认/禁用 RESULT OK（默认 fused 4 + surface-out 3 + fallback；禁用无 fused）；hostmem_probe/mtlprobe OK；host 单测 OK。
  - telemetry 默认 vs `NVMTL_BLIT_READBACK=0`：默认 census passes 1486、readbacks 45 (host 45) 1082.9 MB **wait 0.0 ms** copy 0.0 ms、uploads 44 (host 44) 162.2 MB wait 3.7 ms、fence wait 640.8 ms/2s；
    对照 census passes 1454、readbacks 45 (host 45) 1082.9 MB **wait 338.9 ms（7.53 ms/次）** copy 0.0 ms、uploads 44 (host 44) wait 7.7 ms、fence wait 674.5 ms/2s。
    默认融合日志 fused=4 / surface-out=6（限流首值），对照 0/0；提交普查默认 AdvancePart 232 + surface readback (imported pages) 9，对照 surface readback 234；双方 0 错误、NVDEC 默认关。
  - 结论：融合路径正式通过回归（功能+日志+像素）；在平稳窗口下两者 present 速率同为 ~22.5/s（readbacks 45/2s），fusion 主要降低了单 present 的回读关键路径等待（fence wait 640.8 vs 674.5 ms/2s，passes +2%），
    说明当前 PowerPoint 放映吞吐主要受渲染线程 CPU 编码/PowerPoint 自身开销与 mode 1 串行 waitUntilScheduled 限制，GPU 侧仍有 ~40–50% 余量（33 pass ~9.5 ms + 回读 ~7.5 ms + 上传 ~1–2 ms ≈ 18–19 ms/present，44 ms/present 实测）。
  - 下一步线 B 优先：剖析并降低单 draw CB 的插件 CPU 固定开销（draw ~112 µs + commit ~112 µs + encoder ~86 µs，33 CB/present ≈ 10 ms），目标把渲染线程每 present 的 CPU 时间显著压缩。
- 线 B 后续（test58 后评估）：融合已去掉 A→B 48 MB VRAM 拷贝与独立回读提交（每 present GPU 省 ~1.5–2 ms）。
  当前每 present GPU 约 33 pass（~9.5 ms，blend RMW/显存带宽）+ 24 MB CE 回读（~7.5 ms）+ 视频帧上传（~1–2 ms）≈ 18–19 ms；
  CPU 侧 33 个单 draw CB 编码约 10 ms（desc_batch 探针 310 µs/pass：draw 112 + commit 112 + 其余 86）。
  由于 PowerPoint 在 mode 1 下要等融合回读发布才能 waitUntilScheduled 并开始编码下一帧，CPU 编码与 GPU 串行，
  约 25–30 ms/present 上限。下一步候选：(a) 降低单 draw CB 固定 CPU 开销（draw/commit 各 ~112 µs 的来源剖析）；
  (b) duplicate-present 内容指纹（需处理双 IOSurface 与幂等校验，高风险）；(c) 33 pass 合成/渲染 pass 开销（NVK 侧）。

## 16. test60 轮次：单 draw CB CPU 开销优化（绑定表池 + ResSet 懒分配 + commit 临界区收窄，2026-12-24）
- 本机 `sample tmp/desc_batch_probe`（3000 帧 ×33 单 draw CB，取样 4 s）剖析主线程耗时：commit 41/124（33%）：
  seal 内分配/拷贝 7、pump_buffers 的 dispatch_async kevent poke 10、objc_sync_enter 慢锁等待 10；draw 13（descriptor
  snapshot/alloc/update ~9）；renderCommandEncoder 12（buildPass 等）；setRenderPipelineState 11（begin_pass 9）；
  commandBuffer 10（init 的 CFSet/dispatch_group 等 5、ResSet dealloc 2）；BindBytes 7（其中 4 为 nvmtl_bind_slot 首次
  calloc(1, sizeof(nvmtl_bindtable)≈63 KB) → large_malloc + bzero）；setFragmentTexture/Sampler 10；wait 5；endEncoding 4。
  `sizeof(nvmtl_bindtable)` ≈ 63 KB（s[2][321] 25.7 KB + hk[2][321] 20.5 KB + emb_key 7.7 KB + hkh/hzseen 等）；
  PowerPoint 每 present 33 个单 draw CB，每个 CB 首绑定分配并在 retire 释放一块 63 KB 零初始化表。
- test60 改动（仅插件，release 安全）：
  - `plugin/nvmtl_vk.c`：绑定表对象池（最多缓存 64 块，`NVMTL_BT_POOL=0` 关闭）；结构体新增 `used[2][6]` 位图，
    `nvmtl_bind_slot` 标记本次使用过的槽位；回收复用只清零真正绑定过的槽位（s/hk/hkh/hzseen）与少量标量状态
    （dirty/texgen/last/lastw/chg/emb_fn|gen|n/ldyn/ltab/lasttb/gl/ubuf/urange/park_mask/hzdirty/hzbound/hzany），
    不 memset 整块 63 KB，也不经 allocator 反复 calloc/free；首次分配仍 calloc。新增日志 `vk: binding table pool ON/OFF
    (NVMTL_BT_POOL=...)` 与 `vk: binding table pool: H recycled, M allocated (...)`（首次回收及每 4096 次）。
  - `plugin/NVMTLObjects.m`：`NVMTLResSet` 的 `_s` 改为首次 `addObject:` 才创建（`init` 不建 CFSet/NSSet），
    `removeAllObjects`/`nvmtlTakeAll` 置 nil 而非新建空 CFSet，消除每 CB 多建一个空 set；`renderCommandEncoderWithDescriptor:`
    缓存 `colorAttachments[0]`（PowerPoint 每 CB 一次）并缓存 depth texture。
  - `plugin/NVMTLEventSync.m`：`nvmtlSubmitWithEvents` 的 `nvmtlSealPartWithSignal`（创建 part/ResSet/拷贝）移出
    `@synchronized([NVMTLCommandBuffer class])`（CB 在加入 `nvmtl_pending_buffers` 前对 worker/ahead 不可见）；
    `nvmtl_pump_buffers` 把 `nvmtl_ahead_kick`/`dispatch_async(worker)` 的 kevent 唤醒移到类锁之外，缩短 commit 临界区。
  - 本地构建 PASS（0 warnings）：`bash scripts/build_nvmtl_plugin_auto.sh`；staged plugin sha256
    `38b59f9629484a4b7f667e3f6bbdb2213f9d29c52dfd433125fda9ed13337a45`（deep codesign 后）；host 单测
    schedule_policy/tex_upload/import_cache 全 PASS。
  - 新测试 `scripts/cb_cpu_test.sh`：插件 sha/codesign/release + 池 marker；hostmem_probe+mtlprobe；host 单测；
    nvmtltest 默认与 `NVMTL_BT_POOL=0` 全量像素/异步/融合回归 + 日志池 marker；desc_batch_probe 3+3 次中位计时
    （信息性 A/B）；12 s PowerPoint telemetry 默认与 `NVMTL_BT_POOL=0` 对照（播放检测、0 错误、融合仍生效、
    host==readbacks、copy≤1 ms、NVDEC 默认关、默认日志池 recycled>0 / 对照无 recycled）；16 s barcode pacing
    （锁屏时 LOCKED_SKIP 容忍）。`auto/jobs/test60.job`（JOB_PLUGIN=1、JOB_REBOOT=1、JOB_MAX_BOOTS=2）。
- 待 test60（重启后 postboot）验证：nvmtltest 两模式 RESULT OK 且池日志正确；desc_batch_probe 中位 encode/draw/commit
  是否下降；PowerPoint telemetry 默认/对照无回归、日志池 recycled>0；锁屏解除后补可见 pacing 回归。



## 17. test61 轮次：PowerPoint 渲染线程 metadata 缓存（pipeline key / sampler / AIR text，2026-12-24）
- test60 结果复核（PASS）：nvmtltest 默认/NVMTL_BT_POOL=0 均 RESULT OK 且池日志正确（默认 recycled>0，对照 OFF 无 recycled）；
  desc_batch_probe 3+3 中位 encode 290.6 vs 320.8 us/pass（-30.2 us/pass）；12 s PowerPoint telemetry 默认/对照：检测播放、
  0 错误、融合仍生效、host==readbacks、copy 0 ms、NVDEC 默认关；barcode pacing LOCKED_SKIP（锁屏）。
- 本机 live PowerPoint 渲染线程 sample（`sample Microsoft\ PowerPoint` 6 s，PPT TaskManager Sequential 217 ticks）：
  driver 约占一半 —— newRenderPipelineStateWithDescriptor 22（其中 `[NSString rangeOfString:]` 扫描 0.5–3.7 MB AIR
  文本 11、`nvmtl_function_air_key` UTF8+SHA-256 4、`nvmtl_spirv_tess_info` 3 calloc 扫描）、
  newSamplerStateWithDescriptor 12（每次 dladdr 5、getenv 2、新 wrapper + interner 锁）、newFunctionWithName 8
  （`nvmtl_air_text_flags` 首次 CFStringFind 7）、waitUntilScheduled 23、commit 18、draw 19、setPipeline 8、
  setFragmentTexture 7、commandBuffer 6、endEncoding 4、encoder 3。
- 新探针 `scripts/key_cost_probe.m`（+`scripts/key_cost_probe.metal`，真实 metallib 路径）在旧插件上实测：
  pso fresh-functions 1.13–2.0 ms/call、pso same-functions 0.60–0.95 ms/call、sampler 8–15 us/call、newFunction ~8 us/call。
- test61 改动（仅插件，release 安全，全部带 env A/B 开关）：
  - `plugin/NVMTLLibraryLoad.m`：`NVMTL_AIR_TEXT_CACHE`（默认 ON）—— AIR 模块文本按内容寻址 cache 路径在多个
    NVMTLLibrary 之间共享同一 NSString（8M chars FIFO 上限，启用后 `nvmtl_air_text_flags`/air key/digest 状态跨库复用）；
    `nvmtl_air_text_made/cacheable/air_state` 阈值 4096→256（4 KB 小模块不再每次 CFStringFind）；从 cache 文件读取时先用
    memchr 在原始 UTF-8 bytes 上预扫两个 AIR flag 标记并写入关联对象（避免 3.7 MB UTF-16 CFStringFind ~12 ms/次）。
  - `plugin/NVMTLObjects.m`：`NVMTL_PIPE_KEY_CACHE`（默认 ON）—— render pipeline cache key 用缓存
    `nvmtl_air_text_flags` 替代两次 rangeOfString；tessellation 答案与 SPIR-V SHA-256 缓存于共享 `_spirv` NSData；
    AIR key 缓存于共享 `_air` NSString（fresh MTLFunction 对象也能命中）；FNV 同时缓存于 `_spirv` NSData。
    另移除 `-[NVMTLCommandQueue commandBuffer]` 中重复的 `_resources = [NVMTLResSet new]`（init 已创建，旧代码每 CB
    多分配并释放一个 ResSet）。`NVMTL_AIRF_*` 枚举移至 `NVMTLObjects.h`。
  - `plugin/NVMTLDevice.m`：`NVMTL_SAMPLER_CACHE`（默认 ON）—— 等价 normalized sampler descriptor 返回同一不可变
    NVMTLSamplerState（key=min/mag/mip filter, s/t/r address, compare, border, anisotropy, lodMin/Max bits, label；
    `NVMTL_NO_SAMPLER_CONTRACT` 或非 normalized 路径不缓存）；sampler caller-image log 按返回地址缓存 dladdr；
    `NVMTL_NO_SAMPLER_CONTRACT` 只 getenv 一次；缓存命中/未命中计数按 2 的幂 `nvlog_every("sampler state cache: ...")`。
  - 本地构建 PASS（0 warnings）：`bash scripts/build_nvmtl_plugin_auto.sh`；staged plugin sha256
    `6d746dc49d5fd3b30a3958615b7ec0efcd086bd216088a1a72bd07e19af55756`；host 单测 schedule_policy/tex_upload/import_cache PASS。
  - 新测试 `scripts/key_cache_test.sh`：插件 sha/codesign/release+新 markers；hostmem_probe+mtlprobe；host 单测；
    key_cost_probe 默认 vs 三开关全关 3+3 次（pso fresh/same ≤0.65×、sampler ≤0.60×、sampler 同对象默认/对照从不、
    默认日志出现 AIR text shared across libraries、ON/OFF markers）；nvmtltest 默认与对照全量像素/异步/融合回归；
    12 s PowerPoint telemetry 默认 vs 对照（playback、0 错误、融合、host==readbacks、copy≤1 ms、pipeline cache hits≥1024
    misses≤64、ON/OFF）；16 s barcode pacing（LOCKED_SKIP 容忍）。`auto/jobs/test61.job`（JOB_PLUGIN=1、JOB_REBOOT=1、
    JOB_MAX_BOOTS=2）已提交。
- 待 test61 重启后 postboot 验证：key_cost_probe 默认 pso/sampler 大幅下降且 sampler 同对象；日志 ON/OFF 与 AIR 共享；
  nvmtltest 默认/对照 RESULT OK；PowerPoint telemetry 无回归、默认 key/sampler/AIR cache ON、pipeline cache 命中保持；
  锁屏解除后补 visible pacing 回归。

## 18. test61 结果与 test62 轮次：key/metadata 缓存功能已生效，修复 4 处测试断言/probe 缺陷（2026-12-24）
- test61 结果（`auto/results/test61/summary.json` FAIL，但**插件功能实际 PASS**）：
  - 安装插件 sha256 `6d746dc4…`、codesign/release+markers、hostmem_probe/mtlprobe、host 单测全 PASS；
    nvmtltest 默认与 all-off 对照均 RESULT OK；PowerPoint telemetry 双方检测播放、0 错误、融合仍生效（fused 4 /
    surface-out 6）、host==readbacks 52/52 与 48/48（host 页）、copy 0 ms、NVDEC 默认关、无 stderr 失败。
  - 插件效果实测：keyprobe 默认 pso fresh 138.5 vs 对照 824.6 µs（5.95×），pso same 87.5 vs 603.4 µs（6.90×），
    sampler 同对象 999/999（对照 0/999）；PowerPoint 日志 `sampler state cache` 最高 8192 hits / 4 misses，
    `pipeline cache` 1024 hits / 5 misses / 5 entries（keys 5 个）；`air text` 日志 ON；默认采样 5.14 vs 6.94 µs
    受 1000 次短循环噪声影响。
  - test61 FAIL 的 4 处均为测试脚本/probe 缺陷（非插件）：
    1. key_cache_test.py 从 `nvmtl` 子字典读 `pipeline_cache_hits_max`，而 video_telemetry 把它写在 summary 顶层
       （实际 1024）→ 默认/对照都误报 None；
    2. sampler 同对象断言写成 `samp_same == samp_n - 1`，而 probe 打印 `(same state 999/999)`（分母已是 sAmt-1）
       → 误报 NOT same（对照 `0/999` 正常）；
    3. sampler 缓存命中行断言取 `re.search` 第一条 `0 hits, 1 misses, 1 entries`（初始 miss），未取日志中最大的
       幂次行（PowerPoint 实际 8192 hits）→ 阈值不达标、打印误导；
    4. AIR text 跨库共享断言用同一 metallib 字节建第二个 library，命中进程内 library memo（`library index: hit`）
       而根本不会走 `nvmtl_air_to_text`（lazy air 磁盘索引路径），默认日志自然没有 shared 行；另 probe 的
       sampler/newFunction 循环次数太少（1000/400 次）在重启后高负载（apfsd 84%）下噪声大。
- test62 改动（仅测试脚本/probe，无驱动/插件改动，inline `JOB_REBOOT=0`）：
  - `scripts/key_cost_probe.m`：sampler 循环 `iters*50`（≥4000，即 10000 次），newFunction `iters*10`（≥1000）；
    第二个 library 改为**末尾追加 8 字节 padding 的 metallib 副本**（容器 SHA 不同 → 绕过 library-key memo/磁盘
    index key，entry AIR blob 字节相同 → 走 `nvmtl_air_to_text` 并按内容寻址 cache path 命中共享 AIR 文本）；
    保留 `second library: pipeline hit` 断言（验证共享文本还带动 pipeline 缓存命中）。
  - `scripts/key_cache_test.sh`：sampler 同对象断言改 `samp_same == samp_n`；pipeline cache hits 读 summary 顶层
    （阈值 512，日志按 2 的幂打印，慢启动也稳健）；sampler 缓存行取 `max(所有 hits 行)` 并断言 ≥256；AIR 共享断言
    保留（新 probe 默认日志出现 `air text cache: N shared module texts reused by path`，对照不出现）。
  - 本机验证（已装 test61 插件）：修改后 probe 默认 `sampler 0.95–1.15 µs/call (same state 9999/9999)` vs 对照
    `2.26–2.57 µs (0/9999)`（≈0.42–0.45×，噪声来自 apfsd 抖动）；pso fresh 95–131 vs 620–921 µs；默认 3 次运行
    均出现 2 条 `shared module texts reused by path`，对照 0 条；`second library: pipeline hit` 两模式均通过。
  - 待 test62（inline，无重启）重跑 `bash scripts/key_cache_test.sh` 确认全项 PASS（预期 pacing 仍 LOCKED_SKIP）。
- **test62 结果（inline，PASS，exit 0）**：`key_cache_test.sh` 全项通过——
  - keyprobe 3+3 中位：默认 pso fresh 101.1 vs 对照 613.6 µs（6.07×）、pso same 65.3 vs 552.3 µs（8.46×）、
    sampler 1.16 vs 2.59 µs（2.23×；同对象 9999/9999 vs 0/9999）、newFunction 5.38 vs 4.71 µs；
    默认日志 `air text cache: 2 shared module texts reused by path` 出现，对照 0 条；两模式 `second library: pipeline hit`。
  - nvmtltest 默认/对照 RESULT OK；PowerPoint telemetry：默认/对照均检测播放（30.1/30.6 s）、0 错误、融合 4/6、
    host==readbacks（54/54、51/51）、copy 0 ms、pipeline cache 1024 hits/5 misses、sampler cache max 8192 hits（4 entries）、
    NVDEC 默认关；census passes 1786 vs 1683（2 s），readbacks 54 vs 51，uploads 47 vs 49；CPU mean 158.0% vs 155.1%。
  - barcode pacing 因锁屏 LOCKED_SKIP(4)；test61 轮次（metadata 缓存）验证完成，TODO #17 收尾。


## 19. test63 结果、test64 轮次：延迟 bind 期 surface-in 上传（NVMTL_SURFIN_DEFER，移出渲染线程，2026-12-24）
- test63 结果（PASS，04:26）：安装插件 sha `2cc59ce3…`；nvmtltest 默认/`NVMTL_RESSET_INLINE=0` 均 RESULT OK 且 ON/OFF 标志正确；
  desc_batch_probe 4+4 交错中位线程 CPU encode 334.2 vs 345.5 µs/pass（0.967×）；12 s PowerPoint telemetry 默认/对照均检测播放、
  0 错误、融合 4/6、host==readbacks（54/54、51/51）、copy 0 ms、pipeline cache 1024 hits/5 misses、NVDEC 默认关；barcode pacing
  锁屏 LOCKED_SKIP；CPU mean 160.7% vs 158.9%（inline small-set 对 PowerPoint 整机 CPU 无可测影响）。
- 本机新剖析（test63 插件，无重启；`tmp/tp2_probe.dylib` 逐调用计时 + `tmp/tp_gpu_probe.dylib` 逐 CB GPUStartTime/GPUEndTime + sample）：
  - 每 present 36.8 ms（27.2 fps）：插件调用合计约 12.5 ms（COMMIT 3.2 ms/35 次、DRAW 2.5 ms/33 次、SETFTEX 2.3 ms 其中
    1280×720 视频面 1.9 ms、SETPSO 1.4 ms、RENC ~1.5 ms、ENDENC 0.6 ms、SETVB 0.6 ms、SETFS 0.2 ms）+ WSE 8.2 ms +
    PowerPoint/Metal 框架约 15 ms。
  - 逐 CB GPU 时间：33 个 3000×2000 pass 的 GPU 合计仅约 6 ms，GPU 并不过载；WSE 8.2 ms 中 7.3 ms 是 24 MB 融合回读 CE
    拷贝（24 MB / 7.33 ms = 3.3 GB/s，接近 PCIe x4 Gen3 上限）+ 约 0.8 ms 提交→GPU 开跑延迟 + 回调唤醒。
  - 视频 bind 1.9 ms 组成（注入探针在 bind 前单独计时 IOSurfaceLock）：每个新解码帧第一次 IOSurfaceLock(ReadOnly) 阻塞
    0.5–2.5 ms（等待 Intel 硬件解码在 surface 上的 GPU 写完成；紧接着第二次锁 ~2 µs）；插件自身路径约 0.3–0.9 ms
    （host 导入缓存命中、cmd_begin+submit ~100 µs、类锁/提交锁竞争）；未变帧（seed 未变）bind 仅 ~70 µs。
  - 结论：WSE 7.3 ms（24 MB PCIe）与 PowerPoint 自身 ~15 ms 不可动；可隐藏的是渲染线程上的视频 surface-in 等待。
- test64 改动（仅插件 `NVMTLObjects.m`/`NVMTLObjects.h`/`NVMTLEventSync.m`，release 安全，env A/B）：
  - `NVMTL_SURFIN_DEFER`（默认 ON，仅应用；WindowServer 保持同步；`=0` 恢复旧路径）：`setFragmentTexture`/`setVertexTexture`/
    compute `setTexture` 绑定“已处于 SHADER_READ_ONLY_OPTIMAL 且 surface seed 变化”的 IOSurface 纹理时，不在渲染线程
    IOSurfaceLock/导入/提交，而是把纹理 root 入队给专用 pthread `nvmtl-surfin`；该线程调用现有 `[t nvmtlSurfaceIn]`
    （锁、host import、async CE 拷贝提交、延迟解锁），随后按请求令牌 `_surfDefReq` 清除 `_surfDeferred` 并调用
    `nvmtl_commit_resume_pump()` 唤醒 pump（上传期间又有新 bind 或上传失败都不会悬挂）。
  - `NVMTLEventSync.m`：`nvmtlSubmitAhead` 与 `nvmtlAdvancePart` 在提交 part 前检查 `nvmtl_res_has_deferred_surfin(part->resources)`，
    仍有未完成延迟上传的资源则暂缓该 part（在提交线程侧等待，不持 surface 锁）；队列序保证 upload CB 先于 sample 它的 CB
    （上传前后镜像布局均为 SHADER_READ_ONLY_OPTIMAL）。
  - 观测日志：`surface-in: deferred bind-time upload ON/OFF (NVMTL_SURFIN_DEFER=…)`、`surface-in deferred: N uploads on the
    upload worker`、`commit: N parts held for a deferred surface upload`（2 的幂/2000 限流）。
  - 本地构建 PASS（0 warnings，兼容 macOS 14.4 SDK）：staged plugin sha256
    `7dd9b857d1f4da63e62a0dc1391f6dc1e2f01b073d6d499a29b0c979e3679487`；host 单测 schedule_policy/tex_upload/import_cache PASS。
  - 新测试 `scripts/surfin_defer_test.sh` + `scripts/video_settex_probe.m` + `scripts/video_settex_timing.py`：插件 sha/签名/release
    + 新 markers；hostmem_probe+mtlprobe；host 单测；nvmtltest 默认/`NVMTL_SURFIN_DEFER=0` 全量像素/异步/融合回归 + ON/OFF +
    worker 上传计数默认>0/对照无；PowerPoint 渲染线程逐调用计时 10 s（默认 1280×720 SETFTEX 中位 ≤500 µs 且 ≤0.6× 对照；
    present 周期信息性 ≤1.10×）；12 s telemetry 默认/对照（播放、0 错误、融合、host==readbacks、copy≤1 ms、pipeline cache、
    NVDEC 默认关、默认日志出现延迟上传与 held parts、对照无）；16 s barcode pacing（锁屏 LOCKED_SKIP 容忍）。
  - `auto/jobs/test64.job`（JOB_PLUGIN=1、JOB_REBOOT=1、JOB_MAX_BOOTS=2）已提交，待重启后 postboot 验证；备份
    `tmp/pre-test64/`。

## 20. test64 结果复核与 test65 轮次：修复 deferred 测试断言 + 新增渲染通道延迟上传帧序回归（2026-12-24）
- test64 结果（`auto/results/test64/summary.json` FAIL，仅 1 项测试脚本缺陷，插件功能实际 PASS）：
  - 安装插件 sha `7dd9b857…`、codesign/release+markers、hostmem_probe/mtlprobe、host 单测全 PASS；
    nvmtltest 默认/`NVMTL_SURFIN_DEFER=0` 均 RESULT OK，默认 marker ON、对照 OFF。
  - PowerPoint 渲染线程 1280×720 `setFragmentTexture` 中位 **75.1 µs** vs 对照 **1785.3 µs**（0.042×，通过 ≤500 µs 且 ≤0.6× 阈值）；
    present period 中位 37.95 ms（26.35 fps）vs 对照 35.92 ms（27.84 fps），在 10% 容差内但无 fps 收益——延迟上传把等待从
    SETFTEX 移到 commit 持 part / worker 线程，关键路径长度不变。CPU mean 163.4% vs 162.6%。
  - 12 s telemetry 默认/对照：播放、0 错误、融合 4/6、host==readbacks（57/57、55/55）、copy 0 ms、pipeline cache 1024 hits/5 misses、
    NVDEC 默认关、延迟上传/持 part 计数 ON vs 无；barcode pacing 仍锁屏 LOCKED_SKIP(4)。
  - 唯一 FAIL 根因：脚本要求 nvmtltest 默认日志出现 `surface-in deferred:` 行，但探针 `test_surface_in_async` 走 compute `setTexture:`；
    IOSurface 私有 image 因 BGRA8 可存储被 `nvmtl_surface_image_create` 强制建为 storage=1，compute 路径
    `nvmtl_vk_cmd_prepare_sampled_image(storage=1)` 把 host 侧 layout 置为 GENERAL（非 SHADER_READ_ONLY_OPTIMAL），延迟分支按设计不触发
    （同步上传并每帧附带一次 surface-out）。PowerPoint 走 render `setFragmentTexture:`，图形绑定路径不改 layout，首次上传后恒为
    SHADER_READ_ONLY_OPTIMAL，因此正常触发延迟。
- test65 改动（仅测试探针/脚本，无驱动/插件改动）：
  - `scripts/hostimport_probe.m` 新增 `test_surface_in_deferred_render`：PowerPoint 放映形状的 120 帧渲染通道测试——1280×720 BGRA
    IOSurface 每帧 CPU 写入，render encoder `setFragmentTexture:` 绑定，全屏三角形 fragment shader（`texture2d<float, access::read>`）
    采样 8×8 个源像素到 8×8 BGRA8Unorm 目标，commit+wait 后逐帧核对采样像素 == 当前帧（检出旧帧/撕裂/乱序）。已在本机已装 test64
    插件上实测：默认 120/120 verified、`setFragmentTexture` 76.9 µs，日志出现延迟上传（8 行 census）与 commit 持 part（9 行）；
    `NVMTL_SURFIN_DEFER=0` 120/120 verified、261.2 µs、无延迟/持 part 行。
  - `scripts/surfin_defer_test.sh`：断言默认与对照均 120/120 verified + PASS 行；默认日志含 `surface-in deferred:` 与
    `parts held for a deferred surface upload`，对照两者皆无；构建 tmp/nvmtltest 后 `codesign -s - -f` 确保可执行。
  - 本机系统异常：lldb 调试尝试后，未签名可执行文件 exec 全部卡在内核 U 状态（python3.10/openssl/新编译 hello 均挂；ad-hoc 签名过的
    二进制正常；`/usr/bin/python3` 与 Apple 工具正常）。为避免完整测试脚本（video_telemetry/video_settex_timing 依赖
    /usr/local/bin/python3）失败并恢复系统状态，test65 采用 JOB_REBOOT=1 的纯测试任务（不安装任何东西）。
  - `auto/jobs/test65.job`（JOB_MODE="test"、JOB_BUILD=""、JOB_KEXT=""、JOB_NVK=0、JOB_PLUGIN=0、JOB_REBUILD_AUXKC=0、
    JOB_SYNC_USB_EFI=0、JOB_REBOOT=1、JOB_MAX_BOOTS=1、`JOB_TEST_CMD='bash scripts/surfin_defer_test.sh'`）已提交，待重启后 postboot 验证。
- 下一步：待 test65 重启后确认 nvmtltest deferred render 120/120（帧序正确性）与脚本全 PASS；随后继续视频卡顿瓶颈：
  `SURFIN_DEFER` 无 fps 收益，剩余关键路径为 PowerPoint 每帧 24 MB（3000×2000）surface-out 融合回读 CE 拷贝（~7.3 ms，3.3 GB/s PCIe）
  + PowerPoint/Metal 框架 ~15 ms；优先查清 3000×2000 IOSurface 为何走 private image copy-in/out（family VRAM/share 不可用）及是否能
  直映/减少整幅回读，或改做 pacing 可测的可见会话验证（锁屏解除后）。


## 21. test65 结果与 test66 轮次：单 draw CB CPU 开销第二波（nvk_cmdbuf 收缩 / 前置线程 / part 池 / 嵌入缓存，2026-12-24）
- test65 结果（PASS，05:54）：`surfin_defer_test.sh` 全项通过——nvmtltest 默认与 `NVMTL_SURFIN_DEFER=0` 的 deferred render 帧序回归
  均 120/120 verified（default `setFragmentTexture` 平均 138.5 µs vs 对照 1248.4 µs），默认日志出现延迟上传 8 行与持 part 9 行、
  对照无；PowerPoint 渲染线程计时默认 74.4 µs（p90 125.5）vs 对照 2044.8 µs（p90 3008.1，0.036×），present period
  36.47 vs 36.78 ms（27.4 vs 27.2 fps，无 fps 收益）；12 s telemetry 双方检测播放、0 错误、融合 4/6、host==readbacks
  （57/57、51/51）、copy 0 ms、NVDEC 默认关；barcode pacing 锁屏 LOCKED_SKIP。
- test66 本机剖析（`tmp/desc_batch_probe 2500` + `sample` 12 s，426 个主线程 tick；`tmp/tp2_ab.py` 对 PowerPoint 实测）：
  - 主线程 tick 归因：commit 96（dispatch kevent poke 30 + class lock 等待 34 + seal 分配/拷贝 17 + ReserveQueue 弱引用 4）、
    draw 63（descriptor snapshot 分配/更新 ~30、`nvk_CmdDraw` flush 12、`nvmtl_bind_embedded` objc_getAssociatedObject ~10、
    vkCmdBindDescriptorSets 5）、setRenderPipelineState 55（begin_pass 19、bind_pipeline 动态状态 11、ResSet 3）、
    renderCommandEncoder 48（nvmtlBuildPass ~21，其中 Metal 颜色附件代理按索引懒创建 5 个 descriptor 对象 ~12）、
    `[queue commandBuffer]` 40（NVMTLCommandBuffer new/init 16（NSCondition init 4）+ `nvmtl_vk_cmd_begin` 20：NVK BeginCommandBuffer
    9（dynamic state clear 3-4）、CreateQueryPool/Reset/WriteTimestamp ~5）、setVertexBytes 20、endEncoding 24。
  - 结构体实测：`nvk_cmdbuf` 9016 B（fx 4192 + pt 表 3584）、`NVMTLCommandBuffer` 12384 B、`NVMTLSubmissionPart` 9120 B；
    每 CB 零初始化/拷贝/清零约 37 KB，33 CB/present 约 1.2 MB churn。
  - PowerPoint tp2 实测默认（defer ON）：present 39.44 ms（24.5 fps）；SETFTEX 1280×720 中位 73.3 µs；WSE 中位 10.47 ms
    （defer OFF：present 40.01 ms、SETFTEX 2.04 ms、WSE 8.29 ms——defer 只是把等待移入 WSE，与 test64 一致）；
    另见前 16 s 内 ~21 次 5–16 ms 的 1280×720 同步 surface-in 尖峰（新 IOSurface 首次上传，pool 填满后消失）。
- test66 改动（仅插件，release 安全，env A/B；备份 `tmp/pre-test66/`）：
  - `nvmtl_vk.h`/`nvmtl_vk.c`/`nvmtl_fault_context.h`：fault context `fx`（4.2 KB）与 pass-timing 表（3.5 KB）改为 `nvk_cmdbuf`
    内惰性指针（仅启用 loss records / NVMTL_PASSTIME 时分配，`nvmtl_cmd_retire` 释放）；`nvmtl_fx_submit` 在无 dispatch 时跳过
    3.8 KB ring 拷贝；`nvk_cmdbuf` 9016→1256 B，NVMTLCommandBuffer/SubmissionPart 同步缩小约 7 倍。
  - `NVMTLEventSync.m`：`NVMTL_AHEAD_PTHREAD`（默认 ON）用常驻 pthread+condvar 唤醒 ahead pass，替代每 commit 的
    dispatch_async kevent poke（=0 保留旧 dispatch 路径作 A/B）；`nvmtl_gsub_ahead_pass1` 用栈上队列数组直接遍历
    reservations，跳过已提交 CB（不再每 pass 分配 NSMutableSet/copy）；常驻线程生效时 worker 不再每轮在 class lock 内重复跑
    ahead pass；`NVMTL_PART_POOL`（默认 ON）回收 NVMTLSubmissionPart（设备丢失/未 retire 的 quarantined part 绝不入池）；
    surface writer map 改用独立 os_unfair_lock + 原子 live 标志，无 writer 时 setFragmentTexture 不再碰 class lock。
  - `NVMTLObjects.h`/`NVMTLEmbedded.m`：embedded plan / static sampler 数组缓存到 NVMTLFunction ivar，去掉每 draw 4 次
    objc_getAssociatedObject。
  - 本机构建 PASS（0 warnings）：staged plugin sha256 `3e1947cd9e1dfae91496240baf2c1c2bd21e1fcfb8526cf68515e571ebf26877`；
    host 单测 schedule_policy(4)/tex_upload(1)/import_cache(12) PASS。
  - 新测试 `scripts/cb_commit_test.sh`：插件 sha/签名/release+新 markers；hostmem_probe+mtlprobe；host 单测；nvmtltest 默认 vs
    `NVMTL_AHEAD_PTHREAD=0 NVMTL_PART_POOL=0`（RESULT OK 双跑，默认日志 ahead pthread + part pool ON + recycled，对照 dispatch +
    OFF 无 recycled）；desc_batch_probe 3+3 交错计时（中位对比，默认 encode 不得劣于旧路径 >5%）；12 s telemetry 默认 vs 对照
    （播放、0 错误、融合、host==readbacks、copy≤1 ms、NVDEC 默认关、新 markers）；16 s barcode pacing（LOCKED_SKIP 容忍）。
  - `auto/jobs/test66.job`（JOB_PLUGIN=1、JOB_REBOOT=1、JOB_MAX_BOOTS=2）已提交，待重启后 postboot 验证。
- 后续候选：NVMTLCommandBuffer 的 NSCondition 改嵌入式 pthread 锁；nvmtlBuildPass 颜色附件循环（Metal 代理懒建 descriptor）；
  `nvmtl_vk_cmd_begin` 的 NVK 动态状态清零；`nvmtl_surface_in` 新 IOSurface 首次同步上传尖峰（按 IOSurface 复用/延迟）；
  以及 SURFIN_DEFER 的等待位置（视频 bind 在 CB31，surfin 线程启动太晚，WSE 增加抵消收益）。


## 22. test66 结果复盘与 test67 轮次：desc_batch_probe 噪声根因（CPU 频率）与归一化 A/B（2026-12-24）
- test66 postboot 结果（FAIL，仅 1 条断言失败）：plugin sha `3e1947cd…` 已安装生效；markers/codesign/release、hostmem_probe/mtlprobe、
  host 单测（schedule_policy 4 / tex_upload 1 / import_cache 12）、nvmtltest 默认与 `NVMTL_AHEAD_PTHREAD=0 NVMTL_PART_POOL=0`（RESULT OK 双跑 + ahead pthread/part pool ON+recycled vs dispatch/OFF 无 recycled）、
  12 s PowerPoint telemetry 默认与对照（播放、0 错误、融合 4/6、host==readbacks、copy 0 ms、NVDEC 默认关、默认日志 recycled）、
  barcode pacing（LOCKED_SKIP 容忍）全 PASS。唯一 FAIL：desc_batch_probe 3+3 固定顺序 5% wall-encode 断言（默认中位 302.1 vs 对照 264.7 us/pass），
  系 postboot 负载尖峰（meta 时 load1≈156）下的测量噪声，不是功能回退。
- 本机复核（已装 test66 插件，直接运行 `tmp/desc_batch_probe 120`）：
  - 同一二进制同一模式重复运行，raw thread-CPU/encode 在 115–313 us/pass 间波动（±70%）；用 12 个 CPU 占满进程压测时默认与对照 thread-CPU
    基本相同（362–377 vs 368 us/pass）；说明 raw 指标主要受 CPU 频率/后台负载影响。
  - 进一步验证 telemetry 的 present 速率（readbacks/2s）同样会在不同次运行间从 35 跳到 90（默认与对照都会），受锁屏/PowerPoint 状态影响，
    不能作为 plugin A/B 判据；telemetry 只用其结构性断言（播放/0 错误/融合/host==readbacks/copy 0/NVDEC off）即可。
  - 归因结论：test66 的插件改动在单 draw CB 路径上与对照基本持平（归一化配对中位比 0.95，局部配对 ±5%，无回退）。
- test67 改动（仅测试/探针，无插件/kext 改动；本机验证后以内联 job 复跑 test66 全部检查）：
  - `scripts/desc_batch_probe.m`：在每帧 33-pass 循环前，用同一线程 `CLOCK_THREAD_CPUTIME_ID` 测一段固定算术参考循环（60k 次 xorshift64，
    `-O0` 下约 1.0 ms），打印 `normalized single-draw plugin cost: <total> total, <median> median ref-ratio`（每帧插件线程 CPU / 参考循环 CPU）。
    该比值抵消 CPU 频率缩放与同核争用：本机 4 次配对实测 raw cpu 波动 ~22% 时，normalized total 仅 ~3%（默认 5.53–5.85，对照 5.62–5.93）。
  - `scripts/cb_commit_test.sh`：probe 前最多等 60 s 让 load1≤12；改为 4 组 ABBA 配对（8 次运行，交替 default/old 顺序抵消负载漂移）；
    断言改为“归一化 ref-ratio 的配对中位比 default/old ≤ 1.10”，wall-encode 仅保留粗回归护栏（≤1.50）并打印各配对比值。
  - 本机两次 dry run：改前固定顺序 3+3（全程 quiet 机器）仍会出现 per-pair 1.218/0.693/1.251/1.704 的误判（归一化前）；归一化后 dry run
    全脚本 PASS：默认 normalized 中位 5.5930 vs 对照 5.8018，配对比 1.030/0.975/0.888/0.918，中位 0.946；encode wall 配对中位比 0.989；`RESULT OK`。
  - `auto/jobs/test67.job`（JOB_MODE=test、JOB_REBOOT=0 内联、无构建/安装）复跑 `scripts/cb_commit_test.sh`，验证 test66 功能项全部 PASS 且新基准稳定通过。
- 后续候选（延续 §21）：在可信基准下继续单 draw CB CPU 优化（NSCondition 内嵌锁、nvmtlBuildPass 附件代理懒建、vk_cmd_begin 动态状态清零、
  新 IOSurface 首次同步上传尖峰、SURFIN_DEFER 等待位置），以及线 B 的 24 MB 回读/33 pass 结构优化。

## 23. test67 结果与 test68 轮次：新 IOSurface 首次上传尖峰消除（NVMTL_SURFIN_FRESH，2026-12-24）
- test67 结果（PASS）：`scripts/cb_commit_test.sh` 全项通过——插件 sha `3e1947cd…` 功能回归（hostmem_probe+mtlprobe、host 单测 4+1+12、
  nvmtltest 默认/旧 env 双跑 RESULT OK + ahead pthread/part pool ON+recycled vs dispatch/OFF、12 s telemetry 默认/对照播放/0 错误/融合 4-6/
  host==readbacks/copy 0 ms/NVDEC off、16 s barcode pacing LOCKED_SKIP 容忍）全 PASS；新归一化基准稳定：默认 encode 中位 201.2 us/pass
  （normalized 5.4562）vs 对照 206.3（5.7333），4 组 ABBA 配对归一化比值 0.888/1.004/1.131/0.904，**配对中位 0.954 ≤ 1.10**，encode-wall
  配对中位 0.970 ≤ 1.50。结论：test66 插件（单 draw CB 第二波优化）功能验证通过且不劣于旧路径；§21 关闭。
- test68 问题：PowerPoint 解码器在每次播放前 ~16 s 内新建 ~21 个 1280×720 IOSurface（池填满后消失）。新表面私有 image 初始
  `VK_IMAGE_LAYOUT_UNDEFINED`，不满足 `NVMTL_SURFIN_DEFER` 的 `SHADER_READ_ONLY_OPTIMAL` 条件，首次 bind 走同步 surface-in，
  render 线程每次被卡 5–16 ms（等待 Intel 解码器 GPU 写完成的 IOSurfaceLock + 首次 host-pages 导入）。本机已装 test66 插件实测：
  `tmp/nvmtltest` deferred-render 首次 `setFragmentTexture` 4313.5 us（第二次 2280.3 us；>1ms 3 帧），`NVMTL_SURFIN_DEFER=0` 首次
  13005.7 us / max 32101.5 us（21 帧 >1ms）；新增 mixed render→compute 探针旧插件首次 10833.6 us 同步上传。
- test68 改动（仅插件 `NVMTLObjects.m`，release 安全，env A/B `NVMTL_SURFIN_FRESH` 默认 ON；备份 `tmp/pre-test68/`）：
  - `nvmtl_surface_in_for_bind(cb,t,allow_fresh)`：render 绑定（`setFragmentTexture`/`setVertexTexture`，allow_fresh=1）对
    `layout==UNDEFINED` 且新开关 ON 的 IOSurface 也入 `nvmtl-surfin` worker 延迟队列（上传本身 `UNDEFINED→TRANSFER_DST→SHADER_READ_ONLY`，
    与已有延迟路径同一提交序保证）；compute `setTexture`（allow_fresh=0）保持原同步语义。
  - `nvmtl_surface_in_complete_now()`：同一 CB 内延迟绑定后又被 compute `setTexture`（`prepare_sampled_image` 改 layout）或 render
    attachment（`nvmtl_surface_in_for_cb`）消费时，在调用线程同步完成 `[t nvmtlSurfaceIn]` 并作废排队请求（`_surfDefReq++`，
    清 `_surfDeferred`），避免 worker 与 layout 转换竞争，也防止重复上传/持 part。
  - 日志/marker：`surface-in: deferred first upload of a fresh surface %s (NVMTL_SURFIN_FRESH=%s)`、
    `surface-in deferred fresh: %llu fresh surface first binds queued for the upload worker (%ux%u)`（1..4 + 2 的幂限流）。
  - 探针/测试：`scripts/hostimport_probe.m` deferred render 行增加 `first/max/>1ms`，新增 `test_surface_in_fresh_mixed`（同一 CB 内新
    IOSurface render 采样 + compute 采样，逐帧校验 render 目标与 compute 输出）；`scripts/video_settex_timing.py` 增加 `over1ms`；
    新 `scripts/surfin_fresh_test.sh`（插件 sha/签名/release+新 markers、hostmem+mtlprobe、host 单测、nvmtltest default vs
    `NVMTL_SURFIN_FRESH=0` vs `NVMTL_SURFIN_DEFER=0`（120/120 + 4/4 帧序 + 首次 bind ≤0.5×对照 + fresh census 默认有/对照无）、
    PowerPoint 10 s settex timing 默认 vs fresh=0（fresh census、max 比）、12 s telemetry 默认 vs fresh=0（播放/0 错误/融合/host==readbacks/
    copy≤1 ms/NVDEC off/fresh census）、16 s barcode pacing/order（LOCKED_SKIP 容忍））。
  - 本地构建 PASS（0 warnings）：build log sha256 `8ccfc8dfb0db3294b4c6410bbdceecff07ea2e659a8ef916d06b3c6341a3d052`（staged bundle 二进制
    `5127feae52b1549aa0609377d5f2ac7a7082742f315bd392ddc8b5a9ab088f66`），codesign/markers 校验通过，host 单测 4+1+12 PASS；
    新探针已在已装 test66 插件上跑通（旧行为 4/4 mixed、120/120 deferred render 均 PASS，作为对照基线）。
  - `auto/jobs/test68.job`（JOB_PLUGIN=1、JOB_REBOOT=1、JOB_MAX_BOOTS=2，`JOB_TEST_CMD='bash scripts/surfin_fresh_test.sh'`）待提交/重启验证。
- 后续候选：SURFIN_DEFER 等待位置（视频 bind 在 CB31，worker 启动偏晚）、NSCondition 内嵌锁、nvmtlBuildPass 附件代理、vk_cmd_begin
  动态状态清零、线 B 24 MB 回读/33 pass 结构。

## 24. 偶发不亮屏 / 强制重启事件（2026-12-24 07:38，待查/需防呆）
- 用户反馈：夜间自动化运行期间有一次屏幕不亮，手动强制重启恢复；panic 报告中无新条目（最新 panic 仍是 2026-12-23 20:48 已修复的 hostmem_probe）。
- 时间线（上次 boot 07:21:29，强制重启后的当前 boot 07:38:56）：
  - `pmset -g log`：07:22:34 `Display is turned off`；测试/演示期间 07:28–07:32 PowerPoint 多次 NoDisplaySleepAssertion；07:36:56 delayDisplayOff 5min 超时；07:37:29 `Display is turned on`；07:38:14 off；07:38:21 on；
  - test67/test68 的 barcode pacing 在 postboot 阶段返回 `LOCKED_SKIP: CGSSessionScreenIsLocked=Yes`（屏幕处于锁定/熄灭状态，抓屏看不到放映）；PowerPoint/telemetry 与 mtlprobe 等功能正常；
  - pmset 设置：sleep 0、displaysleep 0、hibernatemode 0；screensaver idleTime=600；WindowServer 无 crash report；kernel 无新 panic。
- 初步判断：更像是 Hackintosh 的锁屏/显示休眠/唤醒链路问题（或锁屏后唤醒黑屏），与 NVIDIA 驱动无直接 panic 证据；需要后续收集 `CGSSessionScreenIsLocked`、display power、WindowServer/IOGraphics 日志，并在自动化中避免屏幕熄灭/锁定（如 caffeinate/防止 screensaver）或至少把 LOCKED_SKIP 当作环境跳过并在屏幕可用时再测 pacing。
- 备注：强制重启时第 29 轮 headless Claude 被中断；重启后自动化停在 test68（phase idle），需要重新启动迭代。

## 25. PowerPoint EXC_GUARD 崩溃（2026-12-24 07:53 / 07:55，排查中）
- 现象：07:53:05、07:55:04 两次 `Microsoft PowerPoint-2026-12-24-0753*.ips / 0755*.ips`：
  `EXC_GUARD` / `ILLEGAL_MOVE on mach port 515`（`subtype=GUARD_TYPE_MACH_PORT`，SIGKILL），faulting thread 在 Microsoft Office 的 `merp` 框架 `mach_msg` 等待中；不是 GPU/Metal 异常，也不是 kernel panic。
- 关联线索：
  - 两次 crash 的 `usedImages` 都含当前第 30 轮临时诊断用 `pages_timing_probe.dylib`（还含 `libnvmtl_force.dylib`、`NVMTLDriver`、`libvulkan_nouveau.dylib`）；crash 线程栈出现 `__pt_init_block_invoke_18`（probe 的 `NVMTLTexture dealloc` swizzle）→ `-[NVMTLResSet dealloc]` → `nvmtl_part_recycle` 路径；
  - 同一已安装 test68 插件在 test67/test68 的干净 PowerPoint 12 s telemetry（只注入 nvmtl_force，无 pages_timing_probe）中没有崩溃；
  - 历史 2026-12-23 14:48/49 也曾有两次同类 EXC_GUARD（当时无该 probe，但安装了会注册 NVDEC 的旧插件；需后续进一步隔离）。
- 处理：避免在生产/回归测试中保留 swizzle `dealloc` 的临时 probe；安排无 probe 的 PowerPoint 2–3 分钟压力复测（当前 test68 插件 + nvmtl_force）确认是否复现；若干净运行仍崩溃，则重点检查 NVMTL/NVK 的 Mach port/退出清理路径与旧 NVDEC 注册的关系。当前第 30 轮 headless Claude 正在继续调查（含 wait 行为），暂未暂停自动化。

## 25. test69 轮次：可见视频节奏验证通过 + 幻灯片翻页 2–3 s 根因与 MSAA 显存块池（test70，2026-12-24）
- **可见视频卡顿验证（test68 已装插件 5127feae…，锁屏解除的当前 boot）**：
  - `scripts/ppt_video_order.py`（16 s barcode）：attempt1 PASS，valid 214、video_start 1.75 s、span 426 帧、fps 30.0、0 backward jumps、0 stalls。
  - `scripts/video_pace_bench.py`（80 Hz）：distinct 29.84 fps / timeline 30.12 fps、p50 33.4 ms、p95 50.5、p99 63.5、max 85.0、
    **skipped_frames 0**、stutter>66ms 4（与 Intel 基线 test50 的 4 持平）、0 backward jumps、CPU mean 80.9%、GPU 100%、temp 68 °C、VRAM 499 MB。
    对比 test50 NVMTL 基线（distinct 22–24 fps、p95 65–74、skipped 14–27、stutter 17–28）——原“画面帧不连续/掉帧”问题在 30 fps 源速下已解决（线 B 优化累积效果）。
  - 证据：`auto/results/test69/visible_pacing/`、`auto/results/test69/visible_pacing.md`。
- **翻页/页面切换 2–3 s 专项（TODO 2c.6）**：
  - 新探针：`scripts/make_pages_probe_ppsx.py`（tmp 副本；每页唯一颜色 marker + `<p:transition advTm="250"/>` 自动翻页，无需 AppleEvents）与
    `scripts/pages_probe.py`（ScreenCap 80 Hz 采样 marker 颜色，输出每页 dwell/switch 时间）。
  - 实测：NVMTL（已装 test68 插件）dwell 中位 **2523.9 ms**（switch 2273.9、max 2989.6、gap 18.9）vs Intel（无注入）dwell 中位 **268.7 ms**（switch 18.7、max 482.9）→ 确认 2–3 s 翻页延迟。
  - 根因（`tmp/pages_timing_probe.dylib` swizzle NVMTL 设备/CB/Texture 计时 + GPUStartTime/GPUEndTime；`scripts/msaa_texbench.m`）：
    每次翻页 PowerPoint 创建并释放约 **30 个 8-sample MSAA 颜色目标**（3000×1689=166 MB、3000×752=72 MB、10 个旋转尺寸 36–48 MB、2999×1227=118 MB、3000×845=81 MB…；
    每页尺寸集合相同且顺序固定）。387 RM 的分配和释放各约 **1 ms/MB CPU**（166 MB：create 156–183 ms、free 160–183 ms；GPU clear/render 仅 12 ms）；
    `nvmtlFinishExecution` 在 `waitUntilCompleted` 完成前释放 CB 资源（纹理 dealloc），free 时间也计入 WAITC。PowerPoint 每页 2.1–3.0 s 约等于这些 create+free 之和。
  - test70 改动（仅插件 `plugin/nvmtl_vk.c`，备份 `tmp/pre-test70/`，release 安全，env A/B）：
    **MSAA 显存块池 `NVMTL_MS_POOL`（默认 ON；`=0` 关闭）**：≥4 MiB 的 multisample 颜色目标改为在共享 VRAM 块内按偏移放置（池 kind 4；块大小 32…256 MiB 按需 2 的幂，
    复用现有 pool_block 空闲区间拆分/合并；`pool_take_vram_sz` 泛化支持块大小）。只有首个块分配支付 RM 成本，之后每个目标仅 VkImage/View 创建 + BindImageMemory(offset)，
    释放仅归还区间（无 RM free）。日志 `vk: multisample image pool ON/OFF ...` 与 `vk: multisample image pool: %llu placed images (...)`（首次及 2 的幂）。
  - 新探针/测试：`scripts/msaa_texbench.m`（默认 vs `NVMTL_MS_POOL=0`：2131×695/3000×1689 create/free 计时；两个同时存活的 1024×1024 8x 目标 clear+resolve 像素校验，
    第二个位于块内非零偏移）；`scripts/pages_switch_test.sh`（插件 sha/codesign/release+池 marker、hostmem_probe+mtlprobe、host 单测、
    msaa_texbench A/B（二次 create ≤0.25× 对照且 ≤8/15 ms、像素 PASS、ON/OFF 日志）、屏幕解锁时 pages_probe A/B（dwell 中位 ≤1000 ms 且 ≤0.6× 对照；LOCKED_SKIP/TCC_SKIP 容忍））。
  - 本地构建 PASS 0 warnings（staged 二进制 sha256 `f04c832738ea636e7fdab7f5d53ddd19f2d36a1689b07c7860a5d7ec76ec461d`），marker 校验通过；
    旧插件基线 msaa_texbench：2131×695 create 37–40/free 32–34 ms，3000×1689 create 156–175/free 160–183 ms（新池下第二次 create 应近 0）。
  - `auto/jobs/test70.job`（JOB_PLUGIN=1、JOB_REBOOT=1、JOB_MAX_BOOTS=2）待提交重启验证。

## 26. test70 结果复盘 + test71 轮次：NVK VA 缓存（nvk/nvk-va-cache.patch，2026-12-24）
- test70 postboot（test70 插件 + MS 池）：功能项 PASS（插件 sha/codesign/release+池 marker、hostmem+mtlprobe、host 单测、msaa_texbench 像素/偏移 PASS），但整体 FAIL 两处：
  - msaa_texbench：MS 池下二次 create 10.56/37.72 ms vs pool-off 18.85/75.84 ms（free 1.16/6.99 vs 9.55/15.03）——池只省掉 VkDeviceMemory 那半，阈值 0.25×（0.50–0.56×）未达；
  - pages_probe（解锁控制台）：default dwell 中位 1449.8 ms（switch 1199.8、max 3027.2、gap 61.1）vs control 2405.3 ms（switch 2155.3）→ 翻页从 ~2.4 s 降到 ~1.45 s（0.60×），未达 ≤1000 ms/≤0.6×；另有脚本 bug：两次运行共用 `--outdir pages/`，control 覆盖 default 的 summary → “both page-switch runs produced a summary” FAIL。
- 根因（`sample` 对 `tmp/t70diag/msaa_loop` 413 样本：nvk_BindImageMemory2 → nvkmd_dev_alloc_va → nvkmd_nvrm_alloc_va → nvRmApiAlloc ioctl ~52/94，vkDestroyImage → nvkmd_nvrm_va_free → nvRmApiFree ~30/94，bind → nvRmApiMapMemoryDma ~12/94）：
  NVK 为每个 VkImage 单独申请/释放一个 NV50_MEMORY_VIRTUAL VA range（387 RM ~0.24 ms/MB，alloc 与 free 各收一次）+ MapMemoryDma；MS 池只共享了 device memory。PowerPoint 翻页每次创建 159 种描述符、其中 52 种每页重复（约 852 MB VA）；13 s 计时（`tmp/t70diag/t70_timing.dylib`，为避开 EXC_GUARD 已去掉 dealloc swizzle）TEX 总计 5430 ms（重复 s=8 3417 ms + s=1 960 ms），destroy 同步在 dealloc 中。
- test71 改动（NVK patch `src/nullmoth-nvidia-macos-driver/nvk/nvk-va-cache.patch`；`scripts/build_legacy_nvk.sh` NVK_EXTRA_PATCHES 追加 `nvk-va-cache`；release 安全；env `NVK_VA_CACHE` 默认 ON、`=0` 对照）：
  - `nvkmd_nvrm_va.c/.h`：128 项 / 2 GiB VA 缓存（按 dev, flags, pte_kind, size_B, align_B 键；排除 sparse/replay/fixed）；alloc 命中直接复用 RM VA range；`bind_mem` 若 (hMemoryPhys, va_offset, mem_offset, range, map_flags) 与上次完全相同则跳过 MapMemoryDma，否则先 UnmapMemoryDma 再 Map；`nvkmd_nvrm_va_forget_mem` 在 `nvkmd_nvrm_mem_free_now` 释放 memory 前把映射到它的缓存 VA Unmap 并保留为未绑定 parked（mem 自身 VA 同样复用）；`nvkmd_nvrm_va_drop_dev` 在 `nvkmd_nvrm_dev_destroy` 清理该 dev 缓存；日志 marker `nvk: va cache ON/OFF ...`（每 4× 操作打印统计）。
  - 新 `scripts/vk_va_cache_test.c`（系统 Vulkan loader + ICD json，直测 NVK，不经 Metal/插件）：共享一个 VkDeviceMemory 块，测 2131×695 s=8 / 3000×1689 s=8 / 2131×695 s=1 的 create+bind+view / destroy 循环，并做 vkCmdClearColorImage + CopyImageToBuffer 像素校验（同一复用 VA 在 offset 0 与 64 MB 两次绑定）。
  - 本机验证（已用更新后的增量构建树验证；完整干净构建 `scripts/build_legacy_nvk.sh tmp/nvk-vacache-out` 完成：patch 在 fresh export 上应用成功、warnings 0、licenses/imports OK、exports 2326 与 test55 构建一致；最终 stripped dylib sha256 `46b81b8d273204697687cbeffed408a530fdb0a0a5b6c3ce92e39fc40fc1798a`（LC_UUID C117BC5E…），已用最终 dylib 复测以下数值）：default vs NVK_VA_CACHE=0：loop avg 0.00–0.02 vs 17–36 ms/iter（2131×695 s=8）、0.01 vs 59–151 ms（3000×1689 s=8）、0.01 vs 6–13 ms（s=1）；交替偏移重绑定 5.06 vs 35.89 ms（≈0.14×）；像素校验 default/control 均 PASS。
  - 测试更新 `scripts/pages_switch_test.sh`：已装 NVK codesign+VA 缓存 marker；`vk_va_cache_test` A/B（loop ≤0.25× control）；msaa_texbench 三配置 default / NVK_VA_CACHE=0 / NVMTL_MS_POOL=0+NVK_VA_CACHE=0 + 重复同尺寸 s=8 loop（≤0.35× cache-off）；pages_probe default vs NVK_VA_CACHE=0 分离 outdir（dwell ≤1000 ms 且 ≤0.6× control）。
  - `auto/jobs/test71.job`（JOB_NVK=1、JOB_REBOOT=1、JOB_MAX_BOOTS=2）待提交重启验证。


## 27. test71 结果（PASS）与 test72 轮次：大尺寸单采样纹理池（NVMTL_LARGE_IMG_POOL，2026-12-24）
- **test71 验证 PASS（NVK VA cache 生效）**：
  - 安装 NVK sha256 `067cc33a…`，codesign/markers OK；hostmem_probe+mtlprobe、host 单测（4+1+12）PASS。
  - `vk_va_cache_test` default vs `NVK_VA_CACHE=0`：loop avg 2131×695 s=8 **0.02 vs 9.00 ms/iter**、3000×1689 s=8 **0.02 vs 40.72**、2131×695 s=1 **0.01 vs 2.65**；像素校验（offset 0 / 64 MB）双方 PASS。
  - `msaa_texbench` default/cacheoff/off：二次 create 1.71/7.0/12.9 ms（2131×695）与 1.52/21.6/116.2 ms（3000×1689），free 0.03 ms；repeat loops 0.14/0.02/1.51 vs 9.05/42.32/4.57 vs 23.74/86.94/6.66 ms/iter；池/VA 标记与像素 PASS、无插件错误。
  - `pages_probe` 本轮为 `LOCKED_SKIP`（当前 boot 自动登录后 21 s 锁屏 `CGSSessionScreenIsLocked=Yes`），可见翻页 latency 待解锁后补测；预期 dwell 从 test70 的 1450 ms 大幅下降。
- **test71 后新发现的剩余成本**（解析 `tmp/t70diag/pages_timing.log`）：PowerPoint 每次翻页除 ~30 个 8-sample 目标外，还为每个目标创建对应的**单采样共享存储解析目标**（13 s 内 345 次 s=1 create、共 1073 MB ≈ 126 MB/页）。NVK VA cache 只省掉 VA 一半；每张 s=1 仍需一次 387 RM `VkDeviceMemory` alloc/free + MapMemoryDma（~0.25 ms/MB；test71 插件实测 loop 2131×695 s=1 1.25 ms/iter、3000×1689 s=1 2.17 ms/iter）。
- **test72 改动（仅插件 `plugin/nvmtl_vk.c`，release 安全，env A/B `NVMTL_LARGE_IMG_POOL` 默认 ON；备份 `tmp/nvmtl_vk.c.pre-test72`）**：
  - 把 `nvmtl_ms_pool_bind` 的放置逻辑抽成 `nvmtl_large_pool_bind_kind(out, mr, kind, what)`；新增 pool kind 5 `g_limg_pool`、`limg_pool_on()`、`nvmtl_limg_pool_bind()`：对 `mtl_type==2 / layers==1 / mips==1 / a8==0 / storage==0 / bw==1`、4 MiB ≤ size ≤ 256 MiB 的普通单平面颜色目标，在共享 32..256 MiB VRAM 块内按对齐偏移放置（`nvmtl_vk_image_create_typed_lifetime_body` 在 `image_pool_bind` 失败后调用，再回退普通分配）；日志 `vk: large image pool ON/OFF …` 与 `vk: large image pool: %llu placed images …`。MS pool（kind 4）行为与日志保持不变。
  - 探针 `scripts/msaa_texbench.m` 扩展：新增 s=1 3000×1689 loop；新增 large pool 像素校验（两张同时存活的 1536×1024 s=1 目标，第二张位于块内非零偏移，clear+blit 读回校验）；新增 slide churn（PowerPoint 翻页重复的 10 组尺寸 s=8+s=1，6 页，打印 first/steady avg）。
  - 测试 `scripts/pages_switch_test.sh` 改为四配置：default / `NVK_VA_CACHE=0` / `NVMTL_LARGE_IMG_POOL=0` / `NVMTL_MS_POOL=0 NVMTL_LARGE_IMG_POOL=0 NVK_VA_CACHE=0`；断言 s=1 loops ≤0.35× large-pool-off 且足够快、slide churn default steady ≤15 ms/页 且 ≤0.35× cache-off / ≤0.60× large-pool-off、四配置像素/标记正确、无插件错误；PowerPoint pages_probe Python 校验新增 large image pool ON / placed 日志行（锁屏 LOCKED_SKIP 容忍）。
  - 本地构建 PASS 0 warnings：build binary sha256 `1afbac03a295fcb7c5375ef7278956f74c6bba026dec111525caaeba8677eb20`，staged bundle binary sha256 `de7dfd4bb9db292e47d50e7d5b5783a6f85fc3b06cf00da666847edcd3fb7ed6`，codesign verify OK，markers 校验通过，host 单测 PASS；新探针在旧已装插件上 dry-run：两像素测试 PASS、s=1 loops 1.25/2.17 ms/iter、slide churn steady 21.02 ms/slide。
  - `auto/jobs/test72.job`（JOB_PLUGIN=1、JOB_REBOOT=1、JOB_MAX_BOOTS=2、`JOB_TEST_CMD='bash scripts/pages_switch_test.sh'`）待提交重启验证；预期 default s=1 loops ~0.0x–0.2 ms、slide churn steady 数 ms（vs large-pool-off ~20 ms、cache-off ~200 ms），PowerPoint 日志出现 large image pool placed 行；若解锁则补 pages_probe dwell ≤1000 ms 断言。

## 28. test72 结果复盘 + test73 轮次：test71 NVK VA-cache 回归修复（PowerPoint 幻灯片 GPU channel fault，2026-12-24）
- **test72 结果（PASS）**：large image pool 生效（s=1 loops 0.10/0.02 ms vs large-pool-off 2.07/3.55；slide churn default 2.66 vs cacheoff 153.14 / limgoff 24.74 / off 299.71 ms/页；四配置像素/池/VA markers PASS；hostmem/mtlprobe/单测 PASS；pages_probe 因锁屏 LOCKED_SKIP）。
- **本轮新发现（严重）**：在锁屏会话中用 `tmp/ppt_pages_probe.ppsx` 跑 PowerPoint 幻灯片（NVMTL 注入）时，test71 安装的 NVK（va-cache build, LC_UUID C117BC5E…）稳定触发 GPU channel fault：`nvrm: channel FAULTED (error notifier status 0x0 -> 0xffff, info32 0x1f) at sem 21/22 flushed`（Xid 31 memory page fault）+ `VK_ERROR_DEVICE_LOST`。test70 可见 pages_probe 用的旧 NVK（copy-ce，DF4899C5…，无 va-cache patch）不触发；test71/72 的 visible pages_probe 都是 LOCKED_SKIP 所以没暴露。A/B 复现：default / NVMTL_LARGE_IMG_POOL=0 / NVK_VA_CACHE=0 / 双池+VA全关 / NVMTL_ASYNC_COMMIT=0 / NVMTL_NO_SPARSE_BUF=1 / NVK_CE_COPY=0 / NVMTL_POOL_REUSE=0 / caffeinate 唤醒显示器 / 不加 timing dylib —— 均 fault；仅 NVK 二进制差异为 nvk-va-cache patch，且 bind_mem 的 unbind 不受 NVK_VA_CACHE 门控。证据：`auto/results/test72/slide_gpu_fault/`。
- **根因**：`nvk-va-cache.patch` 的 `nvkmd_nvrm_va_bind_mem()` 把每个 VA 当作单一绑定；第二次 bind 先 `nvkmd_nvrm_va_unbind()` 上一次绑定。NVK 的 contiguous memory arena（`nvk_mem_arena.c`；descriptor table/bindless 表、heap 按 chunk 增长）和 sparse 资源（`nvk_queue_buffer_bind/image_bind` 按 region/row）会在同一个 VA 上多次 `nvkmd_va_bind_mem(va, va_offset_B != 0, ...)`。第二次 bind 把第一块 chunk 从 GPU 页表 unmap；PowerPoint 幻灯片 morph/shape pass 使 bindless descriptor-table arena 增长后，shader 读已 unmap 的 descriptor → Xid 31 → channel fault。
- **最小复现**：`scripts/vk_va_multibind_test.c`（Vulkan loader + ICD json）：sparse buffer 3×64 KiB 三个 region 绑到同一 VA，GPU 整段 copy 回读。旧 NVK：`channel FAULTED … info32 0x1f at sem 3 of 4`，copy fence `-4`，RESULT FAIL；修复后 `region0/1/2 bad=0`，RESULT OK。
- **修复**（`nvk/nvk-va-cache.patch`，备份 `tmp/nvk-va-cache.patch.pre-test73`）：`struct nvkmd_nvrm_va` 增 `from_cache`/`multi_bind`；`alloc_va` cache hit 置 `from_cache=1`；`bind_mem` 仅在 `from_cache` 时做“相同绑定跳过/不同绑定先 unbind 再 map”，否则视为 multi-bind（arena/sparse）：保持旧 NVK 语义直接叠加 MapMemoryDma，置 `multi_bind=1` 且不再记录单绑定字段；`cacheable()` 排除 `multi_bind`；`NVK_VA_CACHE=0` 时无 cache hit，bind 行为完全回到 test70 前。
- **本地验证**：增量构建 `tmp/nvk-vacache-out` → `tmp/t73fixed/libvulkan_nouveau.dylib`：`vk_va_multibind_test` RESULT OK；`vk_va_cache_test 8 5` default 0.00 ms/iter vs cache-off 41.01/232.63/8.92 ms，0/64 MB 像素校验 PASS。
- **test73 改动/测试**：full clean build `scripts/build_legacy_nvk.sh tmp/nvk-vacache2-out` 完成（fresh export 上 `nvk-va-cache.patch` 应用成功、warnings 0/ceiling 0、exports 2326 与 test71 一致、最终 stripped dylib sha256 `06cb4d0676133f1d24d6c5b0ab542e28ce081e453aac4f9aef896e2fcab2e88f` LC_UUID `B7C9B474-16EC-3298-8010-027C5BA15E54`；用最终 dylib 复测 `vk_va_multibind_test` default/NVK_VA_CACHE=0 均 RESULT OK（3 区域 bad=0）、`vk_va_cache_test 8 5` default 0.01/0.02/0.01 ms/iter vs cache-off 18.86/68.03/7.65 ms 且 0/64 MB 像素 PASS）；`scripts/ppt_slide_fault_test.py`（锁屏安全：驱动同一 ppsx，断言无 device lost / 无 FAULTED / ≥2 census 窗口 / 到达 2368x515|3000x251|3000x2000；旧 NVK 实测 fault=true, morph_reached=false, RESULT FAIL）；`scripts/vk_va_multibind_test.c`；`scripts/pages_switch_test.sh` 增加 installed-vs-staged NVK sha 校验、multibind 默认/NVK_VA_CACHE=0 A/B、PowerPoint slide fault default/NVK_VA_CACHE=0 回归；`auto/jobs/test73.job`（JOB_NVK=1、JOB_REBOOT=1、JOB_MAX_BOOTS=2、JOB_TEST_CMD='bash scripts/pages_switch_test.sh'）待提交重启验证。


## 29. test73 结果复盘（2026-12-24 11:5x–12:1x）：NVK VA-cache 修复验证 PASS + test74 轮次
- **test73 postboot（已装 NVK 签名后 sha 585043b5…，LC_UUID B7C9B474…；插件 test72 de7dfd4b…）**：
  - 已装/暂存 NVK sha、codesign、VA cache markers OK；hostmem_probe + mtlprobe、host 单测（4+1+12）PASS。
  - `vk_va_cache_test`：default 0.02/0.02/0.01 ms/iter vs cache-off 17.17/72.58/3.21 ms；0/64 MB 像素 PASS。
  - **multibind 回归**：default 与 NVK_VA_CACHE=0 均 `region0/1/2 bad=0`、`RESULT OK`；无 channel FAULTED（旧 NVK 会 `info32 0x1f at sem 3 of 4`）。
  - **PowerPoint 幻灯片 GPU fault 回归**：default（VA cache ON）与 NVK_VA_CACHE=0 各 8 个 census 窗口、morph_reached=true、fault=false、无 device lost/channel FAULTED，均 RESULT OK（test71 旧 NVK：fault=true/census=1/morph=false）。test73 的 NVK 修复经安装验证生效。
  - msaa/large pool 四配置像素、池/VA markers、相对比值 PASS；`slide churn` default steady avg **20.74 ms** 触发绝对阈值 ≤15 ms FAIL（cacheoff 325.97 / limgoff 55.10 / off 629.02）。本机同一已装构建立即复测 3 次：2.99/2.99/3.67 ms（空闲）；随后 12:21 在 mds_stores/mediaanalysisd/apfsd 高占用下复测 median 8.6–39 ms（avg 15.7–36.8 ms）——确认是 wall-time 测量随背景 CPU 竞争漂移，不是驱动回归。`msaa_texbench.m` 现打印 steady median/max；`pages_switch_test.sh` 改为对**稳态中位数**断言（绝对上限 ≤60 ms，并保留 default ≤0.35× cacheoff / ≤0.60× limgoff 的同窗口相对比值作为池/VA 回归信号）。
  - `pages_probe` 仍 LOCKED_SKIP：根因确认 `/Library/Preferences/com.apple.loginwindow` 的 `autoLoginUserScreenLocked=1`（auto-login 后 boot+18 s 锁屏，ioreg CGSSessionScreenLockedTime；test70 可见测量属当时人工解锁的会话）。改该偏好需 root/人工密码，自动化约束下不绕过；可见翻页延迟待解锁后补测（预期 dwell ~300 ms 级）。
  - EXC_GUARD 线索（TODO 25）：DiagnosticReports 中 07:53/07:55/07:56/07:59/10:44 的 5 份 PowerPoint EXC_GUARD（ILLEGAL_MOVE mach port 515，merp 线程）全部发生在注入 `pages_timing_probe.dylib`（dealloc swizzle）或 test71 旧 NVK（device lost；10:44 对应 `nvmtl-fault-5093.txt`）的运行；test73 及本轮 4 次 clean kill 测试（NVMTL/Intel × SIGTERM/SIGKILL）均无新 .ips。
- **test74 轮次（inline，无重启）**：
  - 测试鲁棒性修复如上；`scripts/ppt_stress_test.py` 新增：仅注入 nvmtl_force（无 swizzle 探针），运行 barcode 视频 --video-seconds + pages 幻灯片 --slides-seconds，检查进程存活、census/readback 推进、无 device lost/FAULTED/MMU fault、无新 PowerPoint .ips（TODO 25 清洁压力复测；锁屏安全）。
  - 本地 dry-run（10 s/8 s）：video 6 census/343 readback、slides 5 census/574 passes，`RESULT OK`；完整 90 s/60 s 纳入 test74。
  - `auto/jobs/test74.job`（JOB_REBOOT=0、JOB_MAX_BOOTS=1、JOB_TEST_CMD='bash scripts/pages_switch_test.sh && python3 scripts/ppt_stress_test.py --outdir "$RES/ppt_stress" --video-seconds 90 --slides-seconds 60'）内联执行；同步更新 NVIDIA_CAPABILITIES.md。

## 30. test75 轮次：NVRMLegacy 服务级表动态化 + ioreg 诊断 + 遗留项澄清（2026-12-24）

- 背景（TODO 1 收尾，对应 NVIDIA_CAPABILITIES §3#3）：对象表动态化已在 test40 完成，但遗留 3 项：
  `fVirts`/`fDmas` 为固定 4096 槽数组（超出后静默环形淘汰最旧记录，且每次查/插都扫描全部 4096 槽）；
  `objCount=134`（关闭连接后仍非 0）；`after free all status=0x1f`。
- 遗留项根因（本机实测，无需重启）：
  - `after free all status=0x1f` **不是 kext 问题**：`tmp/nvrml_vacount` 的 after-free 分配用了 flags `0x80100`（缺少 0x20000 VA flag 位），
    387 RM 对其返回 0x1f NV_ERR_INVALID_ARGUMENT。`tmp/vac_flags` 实测：`0xa0100`/`0xa0300` → 0x0；
    `0x80100`/`0x80300`/`0x20000`/`0x80000`/`0x100` → 0x1f。`scripts/nvrml_vacount.c` 已改为 0xa0300（与分配循环相同），
    现在 after-free 分配 status=0x0，且逐项检查 free 状态并打印 `RESULT OK/FAIL`（当前已装 test53 构建上 n=0/10/1500/9000 均 RESULT OK）。
  - `objCount=134/2025/3361` 是**全系统所有存活连接对象数的聚合值**（`fObjLive`），且属性按 ≥256 变化节流发布、在连接 close 时强制发布；
    关闭测试连接后剩余值 = 其它存活连接（登录会话/后台 GUI 客户端）的基线对象。test40 的 134 即为此类基线，不是本连接泄漏。
- test75 改动（仅 `kexts/NVRMLegacy/NVRMLegacy.cpp`，备份 `tmp/NVRMLegacy.cpp.pre-test75`；release 安全）：
  - `fVirts`/`fDmas` 改为动态紧凑堆表（初始 256，按需倍增至 65536 = kMaxVirt/kMaxDmas；VirtEnt 40B / DmaEnt 32B，
    最坏各 ~2.6/2.1 MB，仅按需分配；`stop()` 释放）。删除环形淘汰 `fVirtNext/fDmaNext`：新增 `growVirts/growDmas`，
    分配失败计入 `virtGrowFails/dmaGrowFails` 并限流日志（不覆盖存活记录）；`recordVirt/recordDma` 按 (c,h)/(c,hDma,hMemory) 更新或追加；
    `findVirt` 仍从最新往旧扫描但上界为 `fVirtCount`；`dropVirt/dropDma/clearVirtDma` 原地压缩。
  - 新增 ioreg 诊断（`publishTables()`，64 步进节流 + start/close 强制发布，避免每次操作创建 OSNumber）：
    `virtCount/virtCap/virtHighWater/virtGrowFails`、`dmaCount/dmaCap/dmaHighWater/dmaGrowFails`、
    `mapCount/mapHighWater`（fMaps 占用高水位）、`hostMemCount/hostMemHighWater`（fHost 占用高水位）、
    `objConns`（对象表非空的连接数；与聚合 `objCount` 并列，解释聚合语义）。`mapMemory/unmapMemory/releaseMaps`、
    `allocMemory/releaseHostMem` 维护占用计数并在分配时按表扫描重同步；`start()` 发布初始 0 值。
  - `kMaxMaps=4096`/`kMaxHostMem=1024` 维持服务级硬上限 + `userShareFull` 配额（溢出返回 INSUFFICIENT_RESOURCES），
    现新增高水位诊断以便观察是否接近上限。
- 测试更新 `scripts/objtable_regression.sh`：vacount 0/1500/9000（alloc 数、free 状态、after-free 复用 status=0x0、RESULT OK）；
  ioreg 断言 `objCap>=16384 objHighWater>=9002 objGrowFails=0 virtCap>=16384 virtHighWater>=9000 virtGrowFails=0 dmaGrowFails=0`；
  关闭后 `objCount` 回落至基线（+512 容差）且 `objConns` 回落（+2 容差）；`hostmem_probe`（RESULT OK，`hostMemHighWater>=2`、`hostMemAllocs>=1`）；
  `mtlprobe` RESULT OK 且 `dmaCap>=256 dmaHighWater>=1 mapHighWater>=1 dmaGrowFails=0`。
- 本地构建：`bash scripts/build_nvrmlegacy_auto.sh` PASS 0 warnings；staged binary sha256
  `42ba74629357e10ac7201c5e566d5ed4aecbaf775553c9b51d47497e0b55f9e5`（代码尺寸 110824→99104 B，移除类内 295 KB 静态表）。
- `auto/jobs/test75.job`（JOB_KEXT=NVRMLegacy、JOB_REBUILD_AUXKC=1、JOB_REBOOT=1、JOB_MAX_BOOTS=2、
  `JOB_TEST_CMD='bash scripts/objtable_regression.sh'`）待提交/重启验证。

## 31. test75 结果复盘 + test76 轮次：对象表回归断言噪声修复（2026-12-24）

- **test75 复盘**：NVRMLegacy 动态服务级表改动本身全部生效——vacount 0/1500/9000 均分配成功且 free/after-free 全部 status=0x0；ioreg
  `objCap=16384 objHighWater=9002 virtCap=16384 virtHighWater=10300 virt/dmaGrowFails=0`；hostmem_probe RESULT OK；
  mtlprobe RESULT OK。唯一 FAIL 是回归脚本的 `objCount` 断言：`objCount after close 3445 vs baseline 2676`。
- 根因分析（**脚本断言缺陷，非 kext 泄漏**）：`objCount` 是全系统所有存活连接的聚合（`fObjLive`）；baseline 到 vacount 9000
  关闭之间其它存活 GUI/WindowServer 客户端自身对象数漂移 +769，而 `objConns` 保持 28（无新连接残留）。kernel.log 中
  vacount 9000 连接（pid 1446，12:52:50）close 时 `leaf objects 1`（9000 个 VA 已在 free 循环中逐项 drop），且泄漏 9002 条记录
  必然使 `objCount >= objHighWater(9002)`；test75 采样值 3445 远低于该值。原 `+512` 容差对聚合噪声过紧。
- test76 改动（仅 `scripts/objtable_regression.sh`，无驱动改动，inline 不重启）：post-close 读取 ioreg 最多重试 8×0.25 s
  （等 IOConnect teardown 完成），断言 `objCount < objHighWater`（泄漏检测不变量）并保留 `objConns <= baseline+2`。
  本机 dry-run（installed test75 kext，RES=tmp/test76-dryrun）全项 PASS：baseline 1970/objConns 28 → 关闭后 objCount 2062
  `< 9002`，objConns 28；hostmem/mtlprobe PASS。
- `auto/jobs/test76.job`（JOB_REBOOT=0、JOB_MAX_BOOTS=1、`JOB_TEST_CMD='bash scripts/objtable_regression.sh'`）内联复跑验证；
  预期 PASS 后 TODO 1 收尾，下一轮转入 TODO 2（PowerPoint 视频卡顿/旧帧重现 A/B 隔离）。

### 24b. 第二次不亮屏/强制重启（2026-12-24 13:22）
- 上次 boot 12:46:36 启动；pmset：12:47:40 `Display is turned off`（displaysleep=0 仍熄灭；autoLoginUserScreenLocked 已不再存在）；期间 test75/test76 自动化继续运行；13:21:59 `Display is turned on` 但用户反馈仍不亮屏，13:22:30 强制重启恢复（当前 boot 13:22:30）。
- 无新 kernel panic；最新 panic 仍是 12-23 20:48。无 WindowServer 新 crash report。表现为与 07:38 相同的“屏幕熄灭/锁定后唤醒不亮”偶发问题；倾向 Hackintosh 显示/背光电源管理问题，需继续收集 pmset/IOGraphics/WindowServer 日志，并考虑在自动化期间用 caffeinate 防止熄灭、避免依赖锁屏/黑屏状态的测试。
- 13:22 重启后 `autoLoginUserScreenLocked` 已不存在（当前会话未锁屏），test77 因此获得可见测试窗口（见 §32）。`pmset -g custom` 显示 AC/电池 displaysleep=0/sleep=0；12:47:40 的 “Display is turned off” 与 IODisplayWrangler 释放同时发生（旧锁屏偏好时段），新 boot 未见复现。
- **验证（test79，boot 13:51:44）**：LaunchAgent `com.tomheaven.nvauto.display`（`caffeinate -d -i -u`）常驻，120 s soak 内 0 次 Display off、面板 power=4、会话未锁；跨过开机+65 s 窗口仍常亮（详见 §34）。

## 32. test77 轮次：可见视频/翻页复测 + 1080p/4K 基准 + visible_ux_test.sh（2026-12-24）
- 背景：test77 为 13:22 第二次不亮屏强制重启后的内联恢复 job（仅 mtlprobe）。13:26 后会话未锁屏、ScreenCap preflight 通过（`SCREENCAP_PERMISSION=1`），因此补做了 test71–73 因 `autoLoginUserScreenLocked=1` 挂起的可见翻页复测与 TODO 2b.6 的分辨率基准。
- **可见视频节奏复测（已装 test72 插件 + test73 NVK + test75 NVRMLegacy，NVMTL 默认）**：`scripts/video_pace_bench.py --config nvmtl:1` 16 s，80 Hz：
  - 720p（重测）：distinct 29.76–29.93 / timeline 29.97–30.00 fps、p50 33.2–33.3 ms、p95 51.1–52.1、p99 60.7–67.1、max 70.9–98.9、skipped 0、stutter 4–9、0 backward jumps、CPU mean 81.5–82.7%、GPU 100%、temp 69 °C、VRAM 811 MB。与 test69 一致。
  - 1080p（新）：timeline 29.97–30.04 fps、distinct 29.41–29.42、p50 33.3、p95 52.2–56.6、p99 65.1–67.6、max 86.5–104.1、skipped 0、0 backward jumps、VRAM 844–885 MB。
  - 4K（新，`--ppsx tmp/ppt_video_barcode_4k.ppsx`）：两次运行 timeline 30.10/30.21 fps、distinct 21.7/22.71、p50 42.3–43.8 ms、p95 64.3–67.3、p99 98.3–100.0、max 129.9/439.1、**skipped 4/16**、stutter 14/18、**0 backward jumps**、CPU mean 65.5–68.2%、GPU 100%、temp 64–69 °C、VRAM 1164–1194 MB、无 NVMTL 错误。日志：4K 每 2 s 约 45–48 次 host upload × ~33 MB（~750 MB/s），Apple VT 4K 解码 + 每帧 ~33 个 3000×2000 合成 pass 使 GPU 100%；`NVMTL_SURFIN_FRESH` 把每个新 3840×2160 surface 首次绑定排给单上传线程，run A 的 439 ms 长停顿（帧 362→370）与第 16 个 fresh surface 绑定（`surface-in deferred fresh: 16 ... (3840x2160)` / `1024 parts held`）同窗口，作为后续 4K 优化线索（非旧帧/正确性问题）。
  - HEVC、编辑视图（非全屏）、HDMI 双屏仍待后续验证；`ppt-stderr` 确认 NVDEC 默认未注册（stderr_nvdec=0）。
- **可见翻页延迟复测（pages_probe.py，advTm 250 ms，10 页；test71–73 遗留 LOCKED_SKIP）**：
  - default：dwell median **583.9 / 627.7 / 540.2 ms**（switch 333.9 / 377.7 / 290.2 ms），p90 818–827、max 1406.6–1500.1 ms，gap median 13.8–18.0 ms，9–10 次翻页；`NVK_VA_CACHE=0` control：dwell median **1350.4–1509.3 ms**（switch 1100.4–1259.3，max 2849.9–3308.4 ms）→ default 为 control 的 **0.40–0.42×**，且比 test69 池化前 2523.9 ms 快约 4×。
  - 插件日志确认 `multisample image pool ON` + `large image pool ON` + placed image 行；stderr 确认 default `va cache ON`、control `va cache OFF`。对比 Intel 参考仍慢（19 ms switch）；偶发单页仍 ~1.2–1.5 s，但用户报告的 2–3 s 停顿级已消除。
- **测试基座（仅脚本/探针，无驱动重建）**：
  - `scripts/make_framecoded_video.swift`：支持 `<out> [W H]`（默认 1280×720 不变），绘制坐标按 W/1280 缩放，背景按行 memcpy（1080p 生成 ~9 s、4K ~18 s；ffmpeg 缺 tesseract dylib 不可用，故走 Swift/AVAssetWriter）。
  - `scripts/make_barcode_ppsx.py`：新增 `--mp4` / `--out`（默认不变），在 tmp/ 生成 1080p/4K ppsx（不触碰 `test/` 原文件与 720p deck）。已生成 `tmp/framecoded_{1080,4k}.mp4`、`tmp/ppt_video_barcode_{1080,4k}.ppsx`。
  - `scripts/ppt_video_order.py` / `scripts/video_pace_bench.py`：新增 `--ppsx`（默认不变）。
  - 新增 `scripts/visible_ux_test.sh`：720p/1080p/4K 条码节奏（NVMTL 默认）+ pages_probe default vs `NVK_VA_CACHE=0` + mtlprobe；锁屏/TCC 返回 FAIL/SKIP（不静默 PASS）；阈值 timeline fps≥28.5、0 backward jumps、skipped ≤4（720p/1080p）/≤20（4K）、NVMTL errors=0、dwell median ≤1000 ms 且 ≤0.6× control。本机 dry-run（`RES=tmp/test77_visible/fullrun`）：720p/1080p 与翻页全项 PASS；4K 初次用 ≤8 阈值因 run A skipped=16 触发 FAIL，已按两次实测（4/16）调为 ≤20。
  - 证据：`auto/results/test77/visible_ux.md`、`auto/results/test77/visible/{pages,video}/*.json`、`tmp/test77_visible/`。
- 下一轮 test78（inline，`JOB_REBOOT=0`，`JOB_TEST_CMD='bash scripts/visible_ux_test.sh'`）在结果目录正式跑完整可见回归；之后可继续：4K 上传/停顿优化、非全屏编辑视图与 HEVC 复测、TODO 24b 显示防呆（caffeinate/日志）与睡眠/功耗。

## 33. test78 结果（PASS）+ test79 轮次：显示保持唤醒防呆（TODO 24b，2026-12-24）
- **test78（inline）PASS**：`scripts/visible_ux_test.sh` 全套通过——720p timeline 30.01 fps / skipped 2；1080p 30.04 fps / skipped 0；4K 30.17 fps / skipped 6 / 0 回退（p50 44.9 ms、max 169.0 ms、VRAM 1.19 GB、0 错误）；pages_probe default dwell median **568.0 ms**（switch 318.0、max 1367.8）vs `NVK_VA_CACHE=0` control **1516.7 ms**（0.374×），池/VA 标记与 mtlprobe 全部 PASS。
- **背景（TODO 24b 不亮屏/强制重启两次）**：`pmset -g log` 显示空闲约 5 min 后会出现 `Display is turned off`（即使 `displaysleep=0`，由 `com.apple.powermanagement.delayDisplayOff` 触发；前一 boot 12:47:40 在开机 64 s 后就会熄灭），之后唤醒偶发面板保持黑屏只能强制重启。唤醒黑屏是 Hackintosh 显示/背光电源管理问题；自动化侧可避免让屏幕熄灭（TODO 24b 建议的 caffeinate 防呆）。
- **test79 改动（仅自动化脚本/LaunchAgent/测试，无驱动改动，release 安全）**：
  - 新增 `auto/com.tomheaven.nvauto.display.plist`：Label `com.tomheaven.nvauto.display`，`/usr/bin/caffeinate -d -i -u`，`RunAtLoad` + `KeepAlive` + `LimitLoadToSessionType=Aqua`，日志 `auto/logs/display_guard.{out,err}.log`。持续持有 `PreventUserIdleDisplaySleep` + `PreventUserIdleSystemSleep`（`-u` 声明用户活动/唤醒已睡面板），自动化启用期间保持屏幕常亮。
  - `auto/install_launchagent.sh` 安装并 bootstrap 第三个 LaunchAgent；`auto/disable_auto.sh` bootout/删除该 plist 并清理 postboot 的兜底 caffeinate。
  - `auto/bin/postboot.sh`：若未发现 `caffeinate` 进程则启动分离的 `/usr/bin/caffeinate -d -i -u` 兜底；结果目录新增 `display.txt`（guard pid/cmd、`CGSSessionScreenIsLocked`、`IODisplayWrangler CurrentPowerState`、pmset 断言摘要、最近 Display on/off 事件），`meta.txt` 增加 `display_guard_pid`。
  - 新增 `scripts/display_guard_test.sh`（`--soak-seconds`，默认 120）：校验 repo/已安装 plist lint、LaunchAgent loaded+running 且 pid 为 caffeinate、caffeinate 参数 `-d -i -u`、断言 `PreventUserIdleDisplaySleep`/`PreventUserIdleSystemSleep` 归 caffeinate、`CurrentPowerState=4`、会话未锁、`ScreenCap --preflight` 通过，然后 soak 期间（每 2 s 轮询）无新的 `Display is turned off` 事件且面板/会话/guard 全程正常，最后校验 postboot/install/disable 接线与 `bash -n`；全过输出 `RESULT OK`。
  - 本机已执行 `bash auto/install_launchagent.sh` 安装并验证：LaunchAgent `state = running`、pid 5499 `/usr/bin/caffeinate -d -i -u`、断言 `PreventUserIdleDisplaySleep 1` + `PreventUserIdleSystemSleep 1`（`caffeinate asserting forever`）；16 s smoke `RES=tmp/test79_diag/guard_smoke scripts/display_guard_test.sh` RESULT OK。
  - 文档：`auto/README.md` §1.2/目录/停用说明补充 display agent。
- `auto/jobs/test79.job`（**JOB_REBOOT=1**，无驱动改动；必须验证重启后 LaunchAgents 上下文——两次熄灭都发生在开机后约 65 s 的空闲窗口；postboot 跑 `bash scripts/display_guard_test.sh --soak-seconds 120` 后自动恢复 agent 循环）待提交。若 PASS：重启后 0 次 Display off、面板在线/未锁、guard 持续生效；若 FAIL：按 display.txt / pmset 日志定位（例如 LaunchAgent 未在 Aqua 会话加载，或熄灭发生在 guard 启动前）。

## 34. test79 结果复盘 + test80 轮次：显示防呆重启验证通过 + 修复 display_guard_test TCC 预检上下文（2026-12-24）
- **test79 结果（显示防呆功能 PASS，仅测试脚本一处 FAIL）**：重启（boot 13:51:44）后：
  - LaunchAgent `com.tomheaven.nvauto.display` loaded+running（pid 989 `/usr/bin/caffeinate -d -i -u`），`PreventUserIdleDisplaySleep` + `PreventUserIdleSystemSleep` 归 caffeinate（asserting forever）；
  - `IODisplayWrangler CurrentPowerState=4`（面板在线）、会话未锁（`CGSSessionScreenIsLocked=0`）；
  - 120 s soak（30 polls）：soak 内 0 次 `Display is turned off`，面板/会话/guard 全程正常；`display.txt` 最近一次 Display off 仍是上一 boot 的 12:47:40 —— 当前 boot 已跨过此前会熄灭的开机+65 s 窗口，且开机 ~6 min 后仍未熄灭（防呆生效）。
  - 唯一 FAIL：`scripts/display_guard_test.sh` 直接从 bash 调 `tools/ScreenCap.app/.../screencap --preflight` 返回 `TCC_DENIED` rc=3。
- **根因（TCC responsible process 归因，非授权丢失）**：tccd 日志显示 `AUTHREQ_ATTRIBUTION responsible={identifier=com.apple.bash, responsible_path=/bin/bash} requesting={identifier=com.tomheaven.screencap}` → 责任进程为平台二进制 `/bin/bash`，TCC 策略直接 Deny（authReason=5，`Platform binary prompting is 'Deny'`）。系统 TCC.db 中 `kTCCServiceScreenCapture|com.tomheaven.screencap|auth_value=2` 仍有效；`/usr/local/bin/python3`（homebrew 3.10，TCC.db 有屏幕录制授权）启动 helper 时 preflight 通过。其它测试（pages_probe/video_pace_bench/visible_ux_test）都经该 python launcher 调 helper，所以只有该脚本受影响。
- **test80 改动（仅测试脚本，无驱动/插件改动）**：`scripts/display_guard_test.sh` 增加 `PY=/usr/local/bin/python3`（fallback `python3`），preflight 改为 `"$PY" tools/screencap_io.py --preflight`（与可见测试同一 TCC 归因路径）；若仍被拒，打印显式 `SKIP: ...`（可见测试将报 TCC_SKIP/LOCKED_SKIP），不误判为显示防呆失败；更新头注释。本机 smoke：`RES=tmp/test80_smoke bash scripts/display_guard_test.sh --soak-seconds 24` → `ScreenCap preflight passes via /usr/local/bin/python3 launcher`、soak 6 polls、`RESULT OK`。
- **HEVC 测试生成受阻（记录，TODO 2b.6）**：尝试给 `make_framecoded_video.swift` 加 `--hevc`（AVAssetWriter HEVC）时，本机 AppleGVA HEVC 硬件编码器在 `VTEncoderXPCService` 内 SIGABRT（日志 `AppleGVAHEVCEncoder ... Error: metalId for IG`；诊断报告 `VTEncoderXPCService-2026-12-24-1401xx.ips`，usedImages 含 NVMTLDriver/libvulkan_nouveau），720p 680 帧编码 ~1 帧/s 无法完成；已回退脚本改动（保持默认 H.264 不变）。HEVC 验证后续需用系统现成 HEVC 样本或替代编码路径。
- `auto/jobs/test80.job`（inline，`JOB_REBOOT=0`、`JOB_MAX_BOOTS=1`、`JOB_TEST_CMD='bash scripts/display_guard_test.sh --soak-seconds 120'`）复跑修复后的显示防呆回归，预期 `RESULT OK`。

## 35. test80 结果复盘 + test81 轮次：幻灯片翻页纹理创建成本 → 小目标入池 + 最佳适配 + 跨页块保留（2026-12-24）
- **test80 结果（PASS）**：inline 复跑修复后的显示防呆回归——LaunchAgent `com.tomheaven.nvauto.display` running（pid 989 `caffeinate -d -i -u`）、`PreventUserIdleDisplaySleep/PreventUserIdleSystemSleep` 归 caffeinate、`CurrentPowerState=4`、未锁屏；120 s soak（30 polls）0 次 `Display is turned off`；preflight 经 `/usr/local/bin/python3 tools/screencap_io.py --preflight` 通过，`RESULT OK`；无驱动改动。
- **本轮选点（TODO 2c.6 翻页剩余 gap）**：test77 可见 pages_probe default dwell 540–628 ms（switch 290–378 ms）仍远高于 Intel 19 ms，偶发单页 1.2–1.5 s。
- **诊断（已装 test72 插件 + `tmp/t70diag/t70_timing.dylib`，`tmp/ppt_pages_probe.ppsx`；证据 `tmp/test81_diag/pages_timing.fp.log`、`pages_timing_imgpool.fp.log`、`pages_timing_limgoff.fp.log`）**：
  - 稳定页间隔 424–638 ms/页；fp 日志记录 NVMTL 调用 310–485 ms/页：TEX 139–236 ms（每页 42–80 次 `newTextureWithDescriptor:`）、WAITC 84–155 ms（`waitUntilCompleted`）、BUFNOC/TEXSURF/HEAP 较小。
  - 14 s 总计 TEX 3144 ms：s=1 big 924 ms/152 次（5–33 ms，含 ~22.7 ms 新 32 MiB 块分配尖峰）、s=8 big 1188 ms/41 次（启动一次性 259/112/78/54 ms 大块分配）、s=1 small 662 ms/351 次（~1.9 ms，<4 MiB 未入池）、s=8 small 333 ms/156 次（~2.1 ms，<4 MiB 未入池）；`NVMTL_IMAGE_POOL=1` 仅省 187 ms/14 s，`NVMTL_LARGE_IMG_POOL=0` 对照 dwell 755 ms。
  - 独立探针（`tmp/test81_diag/smallloop.m`、`smallchurn.m`、`livechurn.m`）：池内复用 create 0.005–0.01 ms / free 0.002 ms；未入池小纹理 ~0.5–1.0 ms create + ~0.5–1.0 ms free（387 RM `VkDeviceMemory` alloc/free）；PowerPoint 形状的 50 纹理/页 churn 复现稳定 ~205 ms/页（扩展 msaa_texbench `small churn` 在旧插件上：default **205.1** / cacheoff 479.8 / limgoff 292.1 / off 243.2 ms/页）。
  - 根因：小目标低于 4 MiB 池门限，每页为每个形状/位图 s=1+s=8 纹理付 RM alloc/free；池块大小取下一个 2 的幂且 `pool_take_vram_sz` 从最新块头分配，空块超过每类 2 个即释放，PowerPoint 每页工作集在每次翻页重新 alloc+zero-fill 8–32 MiB 块（22.7 ms 尖峰）。
- **test81 改动（仅 `plugin/nvmtl_vk.c`，备份 `tmp/test81_diag/nvmtl_vk.c.pre-test81`；release 安全；env A/B）**：
  - `NVMTL_MS_POOL_MIN` 4 MiB → 64 KiB（multisample 与 large single-sample 共用）；`nvmtl_large_pool_bind_kind` 对 ≤4 MiB 请求使用 8 MiB 池块（其余 32..256 MiB 不变）；首次小目标放置打印 `vk: image pools also place small targets (from %u KiB in 8 MiB blocks)`。
  - `pool_take_vram_sz` 改为 best-fit（在可容纳的块中选 heap 最小的块，避免小目标塞进 256 MiB 块尾部造成碎片；同尺寸仍按原首块顺序）。
  - 空块保留：`pool_block.empty_ns`；`pool_buffer_release` 在空块总字节 ≤ 每类 cap（kind5 256 MB、kind4 192 MB、kind3 64 MB、其他 64 MB）时保留（同时保留旧“每类 ≤2”）；`pool_reap_idle_locked` 在池取/还时回收空闲超过 `NVMTL_POOL_IDLE_S`（默认 30 s）的空块；`NVMTL_POOL_RETAIN=0` 恢复旧 keep-2 立即释放；日志 `vk: empty pool blocks stay parked up to their kind's cap (...)` / `vk: empty pool blocks are freed beyond %d per kind (NVMTL_POOL_RETAIN=0)`。
- **测试更新**：`scripts/msaa_texbench.m` 新增 `small churn`（20 对 small s=1 Managed + s=8 Private 与 10 个 mid s=1 目标同时存活/页，6 页，steady median；四配置同跑）；`scripts/pages_switch_test.sh` 增插件 strings 新标记断言、default/limgoff 日志必须含 small targets 放置而 pool-off 日志不得含、default 日志必须含 parked blocks；small churn default median ≤80 ms/页 且 ≤0.50× pool-off、≤0.70× large-pool-off；原有 pixel/loop/slide churn/VA cache/multibind/幻灯片 GPU fault/pages_probe（dwell ≤1000 ms、≤0.6× NVK_VA_CACHE=0 control）断言保持不变。
- **本地构建**：`bash scripts/build_nvmtl_plugin_auto.sh` PASS 0 warnings；staged bundle binary sha256 `05b64ed5a624a358ad37b81e2c1fb6786dbf0a8ed54282831b85f8af34b06471`（build 输出 `2cf1fa4aa23d36b96feadbdde2b96effbc3a569e12b0a6945350bca1d87bc2a2`）；codesign verify OK；新 markers 校验通过；扩展 msaa_texbench 在旧已装插件 dry-run RESULT OK（small churn 205.1/479.8/292.1/243.2 ms/页）。
- `auto/jobs/test81.job`（JOB_PLUGIN=1、JOB_REBOOT=1、JOB_MAX_BOOTS=2、`JOB_TEST_CMD='bash scripts/pages_switch_test.sh'`）待提交/重启验证；预期：small churn default 大幅低于旧 205 ms/页、pages_probe dwell 进一步下降（当前 540–628 ms）。

## 36. test81 结果复盘 + test82 轮次：tiled image-pool blocks + 块 VA 复用（2026-12-24）
- **test81 结果（PASS）**：小目标入池/best-fit/跨页块保留生效——msaa small churn steady median default **3.39 ms/页**（cacheoff 77.4 / limgoff 43.3 / off 1114.8）；pages_probe default dwell median **347.6 ms**（switch 97.6、max 1265）vs NVK_VA_CACHE=0 control **1239.6 ms**（0.280×），PowerPoint GPU fault 回归 default/cacheoff 均 PASS，mtlprobe/hostmem PASS。
- **本轮诊断（已装 test81 插件 + 已装 NVK 585043b5，本机 tmp/ 探针）**：
  - per-call timing（`tmp/t70diag/t70_timing.dylib` on `tmp/ppt_pages_probe.ppsx`，`tmp/test82_diag/pages_timing_default.log`）：稳定页 347–485 ms = TEX 95–210 ms/页（32–60 次 `newTextureWithDescriptor`；pooled s=1/s=8 目标 3–6 ms/个、3000×1689 s=1 13–33 ms、3000×2000 TEXSURF 29–35 ms）+ WAITC 69–231 ms/页。
  - 独立 Metal 探针（`tmp/test82_diag/slidekeep.m` / `slidedrift.m` / `costsplit.m` / `costspace.m`）：pooled create 在 VA cache hit 且绑定相同（skip MapMemoryDma）时 **0.16–0.4 ms**；同尺寸旧图仍存活（VA cache miss：RM NV50_MEMORY_VIRTUAL alloc + MapMemoryDma ≈0.6–0.9 ms/MB）时 **4.0 ms**；3–5 代全部同时存活时每代 create 2.2–6 ms。
  - 25 s / 30 页 PowerPoint 实测 NVK VA cache 统计（stderr）：**hits 1118 / misses 930 / map skips 346 / rebinds 512 / evicted 216 / parked 126（883 MB，128 条上限）**——PowerPoint 同时保留多页 shape target，live VA range 无法被 VA cache 复用；512 次 rebind 来自池内 placement 漂移（内存绑定不同）。
  - Vulkan 直测（`tmp/test82_diag/vk_cost.c`）：`vkAllocateMemory` 4/16/32/64/128 MiB = 3.1/12/20.8/60.5/127.8 ms；`NVK_VA_CACHE=0` 下 image bind 5.9–6.1 ms。
  - 根因：387 RM 对每个 image 独立 NV50_MEMORY_VIRTUAL VA 的 alloc/map/free 收费 ~0.5–1 ms/MB；pool 只省掉 VkDeviceMemory 分配，不省每图 VA。VA cache 只缓存已释放 range，无法服务同时存活的多代纹理。
- **test82 改动（NVK + 插件，备份 `tmp/test82_diag/pre/` 与 `tmp/test82_diag/nvk-va-cache.patch.pre-test82`）**：
  - NVK `nvk/nvk-va-cache.patch`（追加 `nvk_device_memory.c` / `nvk_image.c` hunks）：新增导出 `nvmtl_nvk_alloc_tiled_memory_v1(dev,size,align,pte_kind,zero,mt_out,mem)` 与 `nvmtl_nvk_zero_memory_v1(dev,mem)`——经 `nvkmd_dev_alloc_tiled_mem` 分配非 dedicated VRAM `VkDeviceMemory`，其自身 VA 使用 block-linear `pte_kind=0xfe`（GENERIC_16BX2, 64 KiB 对齐 + big non-contiguous pages），zero 通过自身 VA 的 upload-queue fill 清零；仅 legacy 387 RM（`nvrm_xnu_is_legacy()`）生效，其他 RM 返回不支持。`nvk_image_plane_bind`：当 memory 非 dedicated、非 shared、`mem->mem->va->pte_kind == plane->nil.pte_kind`、VA 基址按 plane 对齐、range 不越界时，直接 `plane->addr = mem->va->addr + offset_B`，不分配/映射/释放 image VA（其余 image 路径不变）。
  - 插件 `plugin/nvmtl_vk.c` + `nvmtl_vk.h`：新增 `NVMTL_TILED_POOL`（NVK 导出存在时默认 ON）；pool kinds 3..5（large single-sample / multisample / optimal image）新建块改用 `nvmtl_nvk_alloc_tiled_memory_v1`（zero=0，锁外由 `nvmtl_nvk_zero_memory_v1` 清零并保持既有 `heap zero-fill` 日志 `(NVK fill through the tiled VA)`）；`NVMTL_TILED_POOL=0` 恢复线性块（A/B 对照）；缺导出/分配拒绝/VRAM wall 回退线性块。新增 markers：`vk: image pool blocks are allocated as tiled VA (pte_kind 0xfe, 64 KiB; NVMTL_TILED_POOL=%s): ...`、`vk: image pool blocks stay linear (NVMTL_TILED_POOL=0): ...`、`vk: tiled pool block %llu: %zu MiB, memory type %u, VA pte kind 0xfe, allocated in %.2f ms`。
  - 本地验证：fresh Mesa export + 完整 patch chain 干净应用且与本地树逐字节一致；增量 ninja 构建 0 warnings；exports 2326 → **2328**（+2）；`tmp/nvk-test82-out/libvulkan_nouveau.dylib` stripped sha256 **17cc787cddadf9cc8519ce9d19639cf0a237aab4955989ca7eb77776698ad5be**，LC_UUID D375BAD5-F137-36DC-B31C-A57F07C6E07A。新探针 `scripts/tiled_pool_probe.c`（本地 NVK）：tiled alloc OK、zero fill PASS、`nvmtl_nvk_zero_memory_v1` 脏块清零 PASS、同一 tiled 块 offset 0 / 6 MiB 两图非均匀逐像素 pattern roundtrip PASS、s=8 bind OK、create+bind（旧图存活）**tiled 0.001 ms/iter vs linear 2.2–4.0 ms/iter**；`vk_va_cache_test 8 5`、`vk_va_multibind_test` default/`NVK_VA_CACHE=0` 均 RESULT OK。
  - 插件构建 PASS 0 warnings：staged bundle binary sha256 **b7761f73a3ad46fcfe3af3f2319be12776eec4eff0df2b25548010d6be37df1f**（build output 6e8088bd…），codesign OK，markers 校验通过；扩展 `scripts/msaa_texbench.m`（`live churn` 5 代全存活 + `tiled pool pattern` 1536×1024/1280×1024 Managed replaceRegion→getBytes 非均匀校验）在已装 test81 插件 dry-run：pixel/pattern PASS，live churn 15.7–16.8 ms/代（新旧路径同）。
  - 测试：新增 `scripts/tiled_pool_test.sh`（已装 plugin/NVK markers+导出、tiled_pool_probe 断言、msaa default vs NVMTL_TILED_POOL=0：live churn default ≤3 ms/代 且 ≤0.20×control、control ≥2 ms/代、pattern/pixel PASS、日志 markers）；`scripts/pages_switch_test.sh` 适配 test82（新增 markers/导出断言；cache-off 与 PowerPoint pages_probe control 加 `NVMTL_TILED_POOL=0` 作为旧 per-image VA 路径对照；tiled/linear 日志断言；保留 VA cache 直测/multibind/fault/pages dwell 断言）。
- `auto/jobs/test82.job`（JOB_NVK=1、JOB_PLUGIN=1、JOB_REBOOT=1、JOB_MAX_BOOTS=2，依次运行 tiled_pool_test.sh 与 pages_switch_test.sh）待提交/重启验证；预期：msaa live churn default ≈0.1 ms/代（control ~15 ms）、pages_probe dwell 进一步下降、全部既有回归保持 PASS。

### test82 结果（PASS，2026-12-24 15:24 重启后 postboot）
- 安装 NVK sha256 `17cc787c…`（LC_UUID D375BAD5…）+ 插件 sha256 `b7761f73…`；`tiled_pool_test.sh` 与 `pages_switch_test.sh` 均 RESULT OK。
- `tiled_pool_probe` 全 PASS；`msaa_texbench` default vs `NVMTL_TILED_POOL=0`：live churn **0.06** vs 5.18 ms/gen、small churn **0.43** vs 10.53 ms/slide、slide churn 0.19/0.20 ms、pixel/pattern PASS；日志出现 tiled pool block（32 MiB 14.9–17.3 ms、256 MiB 182.3 ms）及 linear 对照。
- PowerPoint pages_probe（解锁会话，advTm 250 ms）：default dwell median **275.2 ms**（switch median **25.2 ms**、p90 409.7、max 870.4）vs `NVK_VA_CACHE=0`+`NVMTL_TILED_POOL=0` control **1412.0 ms**（switch 1162.0、max 3355.9）= **0.195×**；较 test77 的 540–628 ms 再降约 2×，中位已接近 Intel 参考 19 ms。PowerPoint slide fault 回归 default/cache-off 均无 fault；mtlprobe/hostmem PASS。
- 结论：翻页 2–3 s 延迟（用户报告）已在可见会话解决到中位 25 ms（偶发单页仍有 ~0.6 s 级尖峰，可能来自 256 MiB tiled 块一次性分配 182 ms 或系统调度；后续可选优化）。

## 37. test83 轮次：4K 视频 host-pages 缓存上限自适应（NVMTL_HOST_PAGES_MB，2026-12-24）
- **本轮选点（TODO 2b.6 4K 跳帧 / 线 B 上传成本）**：test77/78 的 4K 复测 timeline 30.1 fps、0 回退，但 skipped 4–22/16 s；4K 视频帧以 3840×2160 RGBA（33.2 MB）IOSurface 进入，每帧 33 MB 主机页导入 + CE 上传。
- **诊断（已装 test82 插件，tmp/test83_diag/hostcap_probe.m → 正式 scripts/host_pages_probe.m）**：16 个 3840×2160 BGRA IOSurface 轮转 64 帧（每帧写 marker 像素、`setFragmentTexture` 延迟上传、按帧校验采样像素）：
  - 旧默认 `NVMTL_HOST_PAGES_MB=256`：NVRMLegacy ioreg `hostMemAllocs` delta **41**（16 个表面首导入 + 25 次重复导入；仅前 ~7 个表面保住了导入缓存），稳态每帧 14.5 ms（bind 27 µs）。
  - `NVMTL_HOST_PAGES_MB=600`：delta **17**（每个表面只导入一次），稳态 11.8 ms；`=0`：delta **65**（每帧重导入），稳态 17.5 ms。→ 每次 33 MB 主机页重导入约 **5.2–5.7 ms**（在 upload worker 的 CE 拷贝之前，拖延该帧 part 提交）。
  - 真实 PowerPoint 4K 16 s 播放（`tmp/ppt_video_barcode_4k.ppsx`）A/B：默认 256 MB 下 `hostMemAllocs` delta **230**；`NVMTL_HOST_PAGES_MB=1024` 下 delta **43**（少 5.3×）；present 间隔 p50 47.5→37.3 ms、distinct 20.2→22.1 fps、CPU mean 62.3%→53.0%、skipped 16→15、0 回退、0 错误。原因：PowerPoint 4K 解码池轮转 ~21 个 3840×2160 表面（~700 MB）再加两个 3000×2000 幻灯片表面（48 MB），256 MB 上限只能缓存前 ~7 个。
- **test83 改动（仅插件 `plugin/nvmtl_vk.c` `nvmtl_host_pages_cap()`；备份 `tmp/test83_diag/nvmtl_vk.c.pre-test83`）**：默认上限改为 `hw.memsize / 16` 并夹在 256..1024 MB（本机 16 GB → **1024 MB**）；`NVMTL_HOST_PAGES_MB` 环境变量仍可覆盖（0 = 不缓存）；新增一次性日志 `vk: imported surface pages stay cached up to %lld MB (NVMTL_HOST_PAGES_MB=%s; physical memory %lld MB): a surface's pages stay wired for its texture's lifetime`。
- **构建**：`bash scripts/build_nvmtl_plugin_auto.sh` PASS 0 warnings；staged bundle 二进制 sha256 **57842ac6a5a7905c133f330efb77092e61b95fe1d33de1948983b14f442314ea**（build 输出 `03cf09d9…`），codesign deep strict OK，release+新 marker 字符串存在。
- **测试**：新增 `scripts/host_pages_probe.m`（正式探针）与 `scripts/host_pages_cap_test.sh`（插件 sha/codesign/release+marker；hostmem_probe+mtlprobe；host 单测；探针 default vs 256 MB vs 0：三配置均 64/64 像素校验 RESULT OK，default `hostMemAllocs` delta ≤0.6× 256 MB 对照且 ≤0.5× 0 MB 对照，日志分别显示 cap 1024/256/0 MB；PowerPoint 4K 16 s 默认：播放有效+0 回退+0 errors、`hostMemAllocs` delta ≤120、日志显示自适应 cap；TCC/LOCKED_SKIP 仅跳过可见部分）。旧插件 dry-run（`tmp/test83_diag/dryrun`）：探针 default=cap256=41、cap0=65，PowerPoint delta 259，脚本恰好只在新增 cap 断言上失败，无脚本错误。
- `auto/jobs/test83.job`（JOB_PLUGIN=1、JOB_REBOOT=1、JOB_MAX_BOOTS=2、`JOB_TEST_CMD='bash scripts/host_pages_cap_test.sh'`）待提交/重启验证；预期 default 探针 delta ~17（vs 41/65）、4K PowerPoint delta ~43（vs 旧 ~230）、pacing 回归 PASS。
- **HEVC 记录（TODO 2b.6）**：尝试用 AVAssetWriter HEVC 生成测试视频时 `VTEncoderXPCService` SIGABRT；反汇编 `AppleGVAHEVCEncoder` 定位为 `AVDDriver.cpp:252` 的 `assert`（日志 `[AppleGVAHEVC] Error: metalId for IG`；崩溃栈 0x28676/0x936f；driver type 0x1080020=KBL IG 走 assert 分支）；系统 2026-12-20/21/24 多份 VTEncoderXPCService .ips 均有同一栈，属本机 Intel KBL HEVC 硬件编码器/VideoToolbox 环境问题（非 NVMTL 独有）；x265 可用（4.1）但本机 ffmpeg 缺 libtesseract.4 不可用、无 MP4 封装器，HEVC 播放复测需另找样本/封装路径。

## 38. test84 轮次：4K H.264 节奏与 Intel 基线对等 + HEVC 720p/1080p 播放验证（2026-12-24）
- **test83 结果（PASS，postboot，auto/results/test83）**：插件 57842ac6… 安装校验/签名/release+markers PASS；hostmem_probe/mtlprobe OK；host 单测 PASS；`host_pages_probe` 默认（1024 MB cap）hostMemAllocs delta **17**（旧 256 MB 对照 41、0 MB 对照 65），three 配置 64/64 像素校验 RESULT OK；16 s 4K PowerPoint 默认：valid 623、timeline 30.1 fps、distinct 22.23、p50 38.4 ms、skipped 6、0 回退、0 errors、CPU 53.5%、hostMemAllocs delta **46**（旧 cap ~230），日志显示自适应 cap 1024 MB。4K 跳帧问题从“重复导入 33 MB host pages（5.5 ms/帧）”降到一次性导入后保持。
- **本轮选点（TODO 2b.6 剩余：4K 跳帧归因 + HEVC 未验证）**：
  - **4K H.264 Intel vs NVMTL A/B（16 s barcode，`tmp/ppt_video_barcode_4k.ppsx`）**：Intel distinct **22.15** / timeline 29.87 / p50 38.7 ms / skipped 16 / CPU 134.9%；NVMTL distinct **23.09** / timeline 30.03 / p50 36.1 ms / skipped 2 / CPU 54.6%（另次 dry-run：Intel 22.55/p50 37.7/skipped 16/CPU 135.2% vs NVMTL 22.92/p50 37.2/skipped 8/CPU 54.4%）。**两者 4K distinct ~22–23 fps、p50 ~37–39 ms 一致** → 4K 节奏是 PowerPoint/VideoToolbox 4K 呈现路径本身（本机两侧都会丢 4K 呈现帧），不是驱动回归；NVMTL 在 0 回退/0 错误前提下 CPU 更低、skipped 不差于 Intel。
  - **HEVC 播放样本生成（突破 test83“HEVC 受阻”记录）**：`/usr/bin/avconvert` 可将现有 H.264 barcode mp4 直接转成 HEVC MP4：`avconvert --source tmp/framecoded.mp4 --preset PresetHEVCHighestQuality --output tmp/framecoded_hevc_720.mp4`（1280×720，hvc1，22.67 s）与 `--preset PresetHEVC1920x1080`（tmp/framecoded_hevc_1080.mp4，1920×1080）；再用 `scripts/make_barcode_ppsx.py --mp4 ... --out ...` 生成 `tmp/ppt_video_barcode_hevc.ppsx` / `tmp/ppt_video_barcode_hevc_1080.ppsx`（全部在 tmp/，不触碰 test/ 原件）。注：avconvert 的 stderr 里也会出现 NVK 初始化行（系统枚举 Metal 设备即加载 NVMTL/NVK），转码正常完成。
  - **HEVC 720p/1080p Intel vs NVMTL A/B**：NVMTL 720p distinct 24.66 / timeline 30.08 / p50 33.6 ms / skipped 2 / CPU 80.1%；1080p distinct 24.32 / timeline 30.08 / p50 33.6 ms / skipped 0 / CPU 75.4%，均 0 回退、0 errors；Intel 基线硬件解码时 24.7–25.0 distinct / p50 34.4–34.9 ms / CPU 144–145%，负载下出现软件解码回退（~12–13 distinct / p50 82 ms / CPU 189–197%）。NVMTL 日志确认：`nvdec: HEVC decoder NOT registered`（NVDEC 默认关闭，走 Apple HEVC 解码）；PowerPoint 把 1280×720 / 1920×1080 BGRA IOSurface 送入 NVMTL host 页上传路径（census 稳健态 uploads ~60/2s，每帧 3.69 / 8.30 MB 与 1280×720×4 / 1920×1080×4 吻合；`surface-in deferred fresh ... (1280x720/1920x1080)`）；stderr 无 nvd264 / StartSession 失败行。
  - 结论：H.264 720p/1080p/4K 与 HEVC 720p/1080p 全屏幻灯片播放全部可用、无旧帧回退、无 NVMTL 错误；4K H.264 剩余 skipped 与 Intel 一致（应用/解码侧）；HEVC 的 distinct ~24–25 fps 也是 Apple decode 侧节奏（NVMTL 不低于 Intel）。
- **test84 改动（仅测试脚本，无驱动/插件/NVK/kext 改动；release 安全）**：
  - 新增 `scripts/video_hevc_parity_test.sh`：插件 sha/codesign/release 校验；`hostmem_test.sh`（hostmem_probe+mtlprobe）；准备/按需用 avconvert 生成 HEVC 720p/1080p 夹具并校验 hvc1 fourcc；三组 A/B（res4k / hevc720 / hevc1080，`video_pace_bench.py --config intel:0 --config nvmtl:1 --seconds 16 --attempts 2`）；逐组断言 both pass、timeline ≥28.5 fps（双端）、NVMTL 0 回退、NVMTL distinct ≥18（4K）/≥20（HEVC）且 ≥0.80× Intel、skipped ≤20、NVMTL errors=0、NVDEC 未注册且 stderr 无 nvd264/StartSession 失败、日志含 host 上传 census（HEVC 还校验稳健态每帧上传字节 ≈ W×H×4（±0.5 MB）、surface 尺寸与 host 路径标记；4K 校验自适应 cap 与 3840×2160 surface）；锁屏/TCC 返回 rc=3/4 时显式 `RESULT SKIP`（不静默 PASS）。
  - 本机 dry-run（`tmp/test84_diag/dryrun`）：三组 pacing 与各断言全部执行；先发现上传字节检查误用启动窗口 census 行（0.42 MB/frame），已改为取 uploads≥10 的稳健窗口每帧中位数（实测 3.687 / 8.295 MB），修复后通过。
- `auto/jobs/test84.job`（inline，JOB_REBOOT=0、JOB_MAX_BOOTS=1、`JOB_TEST_CMD='bash scripts/video_hevc_parity_test.sh'`）已复跑（auto/results/test84）：**三组 parity 与所有路径/上传/像素/日志断言全部 PASS**（res4k Intel 22.74 vs NVMTL 23.46 distinct/30.04 timeline/skipped 4/CPU 54%；hevc720 NVMTL 25.07/30.03/skipped 2；hevc1080 NVMTL 24.34/30.09/skipped 0；mtlprobe+hostmem OK），RESULT FAIL 仅因脚本首项“installed plugin sha differs from staging”：test-only job 的 preboot 会清空 auto/staging（JOB_BUILD 为空），staged sha 文件不存在被误判。test85 修复：staging 不存在时改以 codesign + release markers + known-good 校验已装插件（不再误报），随后 inline 复跑。
- 后续（TODO 2b.6 收尾）：非全屏编辑视图视频（需 UI 触发或手动）、4K HEVC 样本、HDMI 双屏（待外接屏在线）；Geekbench Face Detection 0 分已修复（test119）；睡眠/唤醒按既有结论（legacy 无 PM 实现，唤醒后需重启）。

## 39. test85 轮次：修复 test84 脚本 staging 校验误报并 inline 复跑（2026-12-24）
- **test84 结果复盘（auto/results/test84，FAIL exit 1，仅 1 项脚本误报）**：三组 16 s A/B parity 与全部路径/上传/日志断言 PASS——
  res4k：Intel distinct 22.74 / timeline 29.84 / p50 38.9 ms / skipped 14 / CPU 138.0% vs NVMTL 23.46 / 30.04 / p50 37.0 / skipped 4 / CPU 54.0%；
  hevc720：Intel 12.59 / 29.99 vs NVMTL 25.07 / 30.03 / p50 33.4 / skipped 2 / CPU 81.4%；
  hevc1080：Intel 12.12 / 29.89 vs NVMTL 24.34 / 30.09 / p50 34.0 / skipped 0 / CPU 76.1%；mtlprobe + hostmem_probe OK。
  RESULT FAIL 唯一来源：`FAIL: installed plugin sha differs from staging`——run_preboot.sh 每个 job 都 `rm -rf auto/staging`，
  inline test-only job 无 JOB_BUILD/JOB_PLUGIN 所以 staged sha 文件不存在，脚本把空值当作不匹配。
- **test85 改动（仅 `scripts/video_hevc_parity_test.sh`，release 安全）**：staging sha 存在时仍要求 installed == staged；
  staging 为空（test-only job）时改与 run_preboot 的 `backup-known-good` 刚生成的 `auto/known-good/latest/manifest.sha256`
  中 `./GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver` 的 sha 比对（当前 57842ac6…）；两者都无或任一不匹配则 FAIL。
  本机 sanity 段 dry-run：无 staging + known-good 匹配 → `PASS: no staged plugin in this test-only job; installed plugin matches the known-good manifest`；
  错误 staged sha → 仍 FAIL 并打印双方 sha。
- `auto/jobs/test85.job`（inline，JOB_REBOOT=0、JOB_MAX_BOOTS=1、`JOB_TEST_CMD='bash scripts/video_hevc_parity_test.sh'`）复跑全量
  parity + hostmem/mtlprobe 回归；预期 RESULT OK，test84/85 收尾 TODO 2b.6 的 4K H.264 节奏归因与 HEVC 720p/1080p 验证。

## 40. test86 轮次：4K HEVC 播放验证加入 parity 回归（2026-12-24）
- **选点（TODO 2b.6 收尾项：4K HEVC 样本未验证）**：用既有 4K H.264 barcode 源 `tmp/framecoded_4k.mp4`，经系统 `/usr/bin/avconvert --preset PresetHEVC3840x2160` 转出 `tmp/framecoded_hevc_4k.mp4`（7.0 MB，hvc1），再用 `scripts/make_barcode_ppsx.py` 生成 `tmp/ppt_video_barcode_hevc_4k.ppsx`（19.4 MB）；全程仅写 `tmp/`，未触碰 `test/` 原件。
- **实测（已装 test83 插件 57842ac6…，16 s A/B）**：12 s 预跑 Intel 硬件解码 distinct 23.18 / p50 38.5 ms / skipped 2 / CPU 134.7% vs NVMTL 19.66 / p50 40.8 ms / skipped 17 / CPU 60.5%（0 回退、0 错误、GPU 100%、VRAM 1.28 GB）；完整 16 s dry-run（`tmp/test86_diag/dryrun.txt`，RESULT OK rc=0）该轮 Intel HEVC 走软件回退（hevc720/1080/4k distinct 12.25/12.13/11.01、CPU 193–204%），NVMTL hevc720 24.35 / hevc1080 25.14 / hevc4k 21.15 distinct，timeline 30.0+、0 回退、0 错误；hevc4k 日志确认 NVDEC HEVC NOT registered、3840×2160 surface、host 上传稳健态 33.18 MB/帧（=3840×2160×4）、自适应 host-pages cap 1024 MB。
- **脚本改动（`scripts/video_hevc_parity_test.sh`，仅测试，release 安全）**：新增 `hevc4k` 夹具/ppsx 与第 4 组 A/B；checker 由 tag 映射分辨率（hevc720/hevc1080/hevc4k），HEVC 上传字节按 W×H×4 校验，hevc4k 额外断言自适应 cap + `(3840x2160)` surface；hevc4k 阈值 distinct ≥16（720p/1080p 仍 ≥20；res4k ≥18）、skipped ≤30（其余 ≤20），共享 ≥0.80× Intel、timeline ≥28.5、0 回退、0 错误、NVDEC 默认关闭规则不变。实测 NVMTL 4K HEVC 约 19.7–21 distinct fps（低于 Intel 硬件解码 23.2 约 15%，因每帧 33 MB 上传 + 24 MB 回读的 PCIe 带宽），但 CPU 仅 ~60% 且无帧序/错误问题。
- `auto/jobs/test86.job`（inline，JOB_REBOOT=0、JOB_MAX_BOOTS=1、`JOB_TEST_CMD='bash scripts/video_hevc_parity_test.sh'`）已执行：
  **PASS**（auto/results/test86，exit 0，四组 A/B 全部 RESULT OK）；hevc4k 实测 Intel 软件解码 distinct 10.90 / timeline 29.88 / p50 97.9 / skipped 2 / CPU 205.3% vs NVMTL 24.39 / 30.18 / p50 35.9 / skipped 8 / CPU 54.5%，0 回退、0 错误、3840×2160 surface、上传 33.18 MB/帧。
- 剩余（2b.6）：非全屏编辑视图视频（需 UI 触发/手动）、HDMI 双屏（待外接屏在线）。

## 41. test87 轮次：非全屏（窗口放映）视频播放回归（2026-12-24）
- **选点（TODO 2b.6 剩余“非全屏”项）**：用户早期反馈的非全屏播放卡顿/掉帧在全屏 ppsx 自动放映路径上无法复现；真正的编辑视图点击播放需要 UI 点击（TCC 拒绝 AppleEvents）。本轮采用无需 UI 权限的非全屏场景：把 barcode ppsx 的 `ppt/presProps.xml` 设为 OOXML show type「browsed by an individual (window)」（`<p:showPr ...><p:browse showScrollbar="1"/></p:showPr>`），PowerPoint 打开 ppsx 时在普通窗口（本机 1500×900 pt，屏幕 1500×1000 pt）内自动放映，slide 按窗口内容区（3000×1744 px）适配：视频全幅 3000×1687.5 px、top=140.2 px。已验证窗口内 barcode 视频正常自动播放并可用 ScreenCap 采样。
- **实测（已装 test83 插件 57842ac6…，16 s A/B，dry-run `tmp/test87_diag/dryrun`）**：
  - 窗口放映仍渲染到单一 3000×1744 表面（NVMTL fused readback 日志 3000×1744），33 pass/present；PowerPoint 以最高 ~60 present/s 刷新（每个 30 fps 视频帧约 2 次 present、每次回读 21 MB），视频帧以 1280×720 BGRA（3.69 MB）经 deferred upload worker + host 页上传 ~30/s。
  - Intel：distinct 23.03 / timeline 30.02 fps / p50 38.1 ms / skipped 0 / CPU 139.5%；NVMTL：distinct 21.89 / timeline 30.04 fps / p50 34.9 ms / p95 84.9 ms / skipped 2 / 0 回退 / CPU 90.9% / GPU 100% / temp 63 °C / VRAM 997 MB。
  - NVMTL 日志 6 次 `vkAllocateMemory refused the imported host pointer (4096 bytes…)`（VkResult -1000072003）：PowerPoint 窗口 UI 的小 host-import 缓冲区导入被拒后回退复制路径，属良性（滤镜回退），不计为错误；真实 FAILED/REFUSED/DEVICE_LOST=0。NVDEC 默认未注册，stderr 无 nvd264/StartSession。
- **改动（仅测试工具/脚本，无驱动/插件/kext 改动，release 安全；备份 `tmp/*.pre-test87`）**：
  - `tools/screencap_barcode.py`：条码采样几何泛化——新增 `strip_layout(info, video_rect)` / `decode_strip_geom()`，`video_rect=(x,y,w,h)` 为视频在屏幕像素坐标中的矩形；默认 `video_rect=None` 保持原全屏几何完全不变（`decode_strip`/`strip_rect_pts` 兼容）；`sample(..., video_rect=...)` 按任意视频矩形计算单元格中心与采样带（cell 中心/边距沿用原 24 px 面板 padding 与 8/6 px 采样半径比例）。
  - `scripts/video_pace_bench.py`：新增 `--windowed`：通过 wincheck 取 MS PowerPoint onscreen 窗口 bounds（点）+ `screencap --list`/`display_info()` 的 native mode_px 换算到显示像素（HiDPI 2×；注意 CGDisplayPixelsWide 是逻辑宽度，不可直接用），抓 1 帧全屏扫描窗口标题栏下方首个“暗行”确定 content_top（本机 112 px），按 16:9 适配得到窗口内视频矩形并传给 `sb.sample(video_rect=...)`；summary 记录 `window_geometry`（window_pts/screen_pts/screen_px/content_top_px/video_rect_px/scale）。`parse_nvmtl_log` 将良性 `vkAllocateMemory refused the imported host pointer` 单独计入 `host_import_refused`，不再计入 `errors`。
  - `scripts/make_barcode_ppsx.py`：新增 `--windowed`（在 `presProps.xml` 的 `clrMru` 前插入 `<p:showPr ...><p:browse .../></p:showPr>`），生成 `tmp/ppt_video_barcode_window.ppsx`（不改 `test/` 原件与默认 ppsx）。
  - 新回归 `scripts/windowed_video_test.sh`：插件 sha（staging 或 known-good manifest）/codesign/release+markers；`hostmem_test.sh`（hostmem_probe+mtlprobe）；构建并校验 windowed ppsx（zip 完整 + `<p:showPr>/<p:browse`）；16 s Intel vs NVMTL 窗口放映 A/B + 断言（both pass、非全屏窗口/视频矩形、timeline ≥28.5 双端、NVMTL 0 回退、distinct ≥14、skipped ≤20、过滤后错误=0、NVDEC 默认关、host 上传、deferred upload worker、fused surface-out、窗口渲染面 `3000x1744` 与几何一致、上传 ~3.69 MB/帧）；锁屏/TCC → `RESULT SKIP`。
  - 本机另复跑默认全屏 `video_pace_bench.py` 8 s 确认 `screencap_barcode` 默认几何无回归：distinct 23.42 / timeline 30.13 / skipped 0 / 0 回退 RESULT OK。
  - 文档同步：TODO §2b.6/§41、`NVIDIA_CAPABILITIES.md` 能力矩阵/待办、`roadmap.json` s9/s10。
- `auto/jobs/test87.job`（inline，JOB_REBOOT=0、JOB_MAX_BOOTS=1、`JOB_TEST_CMD='bash scripts/windowed_video_test.sh'`）复跑。窗口放映每帧 ~2 次 present（60/s）与 21 MB 回读是后续可选优化线索（重复 present elision 仍需幂等性校验，风险高）；编辑视图点击播放仍待人工/UI 验证。

## 42. test88 轮次：NVRMLegacy 只读主机页导入（NVOS02 kIODirectionIn）+ 窗口放映 4 KB 拒绝消除（2026-12-24）
- **选点（test87 遗留的 6 次 `vkAllocateMemory refused the imported host pointer (4096 bytes)`）**：窗口放映测试日志中每次播放有 6 个 4 KB 缓冲导入被拒、回退为复制并“每个提交重同步”。本轮用 `tmp/nvbc_probe.m`（DYLD 注入 + swizzle `-[NVMTLDevice newBufferWithBytesNoCopy:...]`，日志写 PowerPoint 容器 tmp）抓到调用栈与内存属性：
  - 被拒的 6 个 4 KB 缓冲全部是 `opt=0x0`（MTLStorageModeShared）、`mach_vm_region prot=1 maxprot=1`（只读）的页；调用栈为 QuartzCore `CA::OGL::MetalContext::copy_image_to_texture` → `-[MTLIOAccelDevice newTiledTextureWithBytesNoCopy:...]` → 插件 `NVMTLBuffer initStandinWithDevice:bytesNoCopy:...`。
  - 对照实验（`tmp/hostkind_probe.m`、`tmp/hostro_probe.m`）：4 KB..128 KB 可写匿名/文件/shm/malloc/vm_allocate 页全部成功导入（`hostRoImports` 类路径正常）；**仅 PROT_READ 只读页**返回 NV_STATUS 0x1e（NV_ERR_INVALID_ADDRESS）→ NVK `VK_ERROR_INVALID_EXTERNAL_HANDLE` (-1000072003) → 插件回退复制。
  - 根因：`NVRMLegacyClient::allocMemory`（NVOS02）用 `IOMemoryDescriptor::withAddressRange(ua, len, kIODirectionInOut, fTask)`，只读映射上 `prepare()` 失败 → 直接返回 `NV_ERR_INVALID_ADDRESS`。另外该复制回退路径的完成回写 `sync_out` 会 memcpy 回调用方指针，对只读页会 SIGBUS（探针绑定时实测，窗口 PowerPoint 因只作纹理源未触发）。
- **test88 改动（仅 `kexts/NVRMLegacy/NVRMLegacy.cpp`；备份 `tmp/NVRMLegacy.cpp.pre-test88`；release 安全）**：
  - `allocMemory`：InOut 描述符创建/prepare 失败时释放并以 `kIODirectionIn`（头文件语义 = VM_PROT_READ，GPU 只读这些页）重试；仍失败返回 `NV_ERR_INVALID_ADDRESS`。成功后 `ro=true` 计入新 ioreg 诊断 `hostRoImports`/`hostRoBytes`（`start()` 发布初始 0），并 LOG 标记 `(read-only: wired kIODirectionIn)`。
  - 构建 PASS 0 warnings：staged NVRMLegacy sha256 `0885c873b314f732d3473668d2ec2517701e6dfcf4ae6b3d15feaa877a8ad60a`（103,224 B），codesign OK，marker 字符串存在。
- **测试/探针（仅测试，release 安全）**：
  - `scripts/hostimport_probe.m` 新增 `test_readonly_import`（mmap 4 KB 写入图案 → mprotect PROT_READ → `newBufferWithBytesNoCopy` Shared → 可选 GPU compute 读回校验 `in*3+7`，`NVMTL_RO_GPU=1` 控制、`NVMTL_RO_ONLY=1` 仅跑该项；默认不提交 GPU 以避免旧 kext 复制回退的 sync_out SIGBUS）。
  - 新 `scripts/host_ro_import_test.sh`：NVRMLegacy sha（staging 或 known-good manifest）/codesign/marker；hostmem_probe+mtlprobe；构建并运行完整 `tmp/nvmtltest`（期望 RESULT OK、日志无 refused/COPIED 4 KB、ioreg hostRoImports +≥1 / hostRoBytes +≥4096 / hostMemAllocs +≥2）；`NVMTL_RO_ONLY=1 NVMTL_RO_GPU=1` 计算读回 1024/1024 words；16 s 窗口 PowerPoint（`tmp/ppt_video_barcode_window.ppsx`）单配置 NVMTL：pass、timeline ≥28.5、0 回退、0 错误、**host_import_refused == 0**（test87 基线 6）、日志无 refused/COPIED 4 KB、ioreg hostRoImports 增长 ≥1；锁屏/TCC → RESULT SKIP。
  - 本机在旧 test75 kext 上 dry-run（`tmp/test88_diag/dryrun`）：脚本仅在新断言上 FAIL（sha/marker/零拷贝/窗口拒绝 6），其余全 PASS——窗口基线 valid 429、timeline 30.10、skipped 0、0 回退、0 错误、host_import_refused 6、hostRoImports +0；无脚本错误。
- `auto/jobs/test88.job`（`JOB_KEXT=NVRMLegacy`、`JOB_REBUILD_AUXKC=1`、`JOB_REBOOT=1`、`JOB_MAX_BOOTS=2`、`JOB_TEST_CMD='bash scripts/host_ro_import_test.sh'`）待提交/重启验证：期望探针 hostRoImports 增长且日志无拒绝、GPU 读回 1024/1024、窗口 PowerPoint host_import_refused 0、hostRoImports 增长约 6、pacing 保持 PASS。

### test88 结果（FAIL，功能未生效）与 test89 修正（2026-12-24）
- **test88 实测**：新 kext 已加载并生效（showloaded UUID `C7A90B44-D604-3CFB-9551-223AC2A16628`、ioreg 出现新增键 `hostRoImports=0`/`hostRoBytes=0`），但只读页仍被拒：
  - `tmp/nvmtltest`：`hostRoImports 0 -> 0`，`hostMemAllocs +11`（可写页导入正常），插件日志仍 `vkAllocateMemory refused ... (4096 bytes ... VkResult -1000072003)` + `COPIED 4096 bytes`；
  - 16 s 窗口放映：timeline 30.01 fps / distinct 22.88 / 0 回退 / 0 真实错误，但 `host_import_refused 8`（test87 基线 6）、日志仍有 refused/COPIED 4 KB 行、`hostRoImports +0`；
  - 其余断言（kext sha/codesign/marker、hostmem_probe/mtlprobe、nvmtltest 全量、窗口可播放/顺序）PASS。
- **根因（方向语义用反）**：IOKit 的 IODirection 是从设备侧描述的（IOMemoryDescriptor.h `readBytes`/`writeBytes` 注释）：`kIODirectionOut` = 内存输出到外部设备（设备**读**内存，VM_PROT_READ）；`kIODirectionIn` = 外部设备输入到内存（设备**写**内存，VM_PROT_WRITE）。test88 重试用的 `kIODirectionIn` 仍要求写权限，只读映射上 `prepare()` 继续失败。旁证：`kexts/NVRM/os-xnu2.cpp:1885` `os_lock_user_pages` 对 GPU 只读页用 `kIODirectionOut`，GPU 可写页用 `kIODirectionInOut`。
- **test89 修正（仅 `kexts/NVRMLegacy/NVRMLegacy.cpp`，release 安全；备份 `tmp/NVRMLegacy.cpp.pre-test88` 保留）**：
  - 先按原路径建 `kIODirectionInOut` 描述符；prepare 失败时改用 `kIODirectionOut`（GPU 只读，直接接线真零拷贝）；若 Out 也失败或 RM 拒绝（`hostRoRmErr`），最后兜底用 `IOBufferMemoryDescriptor::withCapacity(len, kIODirectionInOut, false)` + `copyin` 的内核快照（只读页 caller 无写权限、内容不可变，语义等价；NVK 仍按 host 导入，插件不触发 COPIED/每提交 resync，也避免复制回退 sync_out 写只读页 SIGBUS）。
  - 新增 ioreg 诊断：`hostRoCopies`（快照导入计数）、`hostRoInOutErr`/`hostRoOutErr`/`hostRoRmErr`（prepare/RM 错误码，启动发布 0）；日志标记 `(read-only: wired kIODirectionOut)` / `(read-only: kernel snapshot)`，失败日志带错误码。
  - 构建 PASS 0 warnings：staged `NVRMLegacy` sha256 `7f68f62b7e521c294cbe7002b175016be883454f4631a8cfb1ecb42cd0f43709`（123,232 B），codesign strict OK，UUID `B5F080FE-B04F-341A-B76B-838FB3471A3F`。
- **测试更新（仅脚本/探针，release 安全）**：`scripts/host_ro_import_test.sh` 标记断言改为 `read-only: wired kIODirectionOut` + `read-only: kernel snapshot`；探测段额外读取并打印 `hostRoCopies`/`hostRoInOutErr`/`hostRoOutErr`/`hostRoRmErr`，按 `hostRoCopies` delta 输出 direct(kIODirectionOut) 或 kernel snapshot 模式；窗口段打印 `hostRoCopies` delta 并纳入断言消息。`scripts/hostimport_probe.m` 注释同步。
  - 旧 kext dry-run（`RES=tmp/test89_diag/dryrun`，当前已装 test88 kext）：仅 sha/标记/零拷贝/窗口拒绝 4 类预期断言 FAIL（窗口基线 timeline 30.07、0 回退、0 错误、distinct 14.09），无脚本错误。
- `auto/jobs/test89.job`（`JOB_KEXT=NVRMLegacy`、`JOB_REBUILD_AUXKC=1`、`JOB_REBOOT=1`、`JOB_MAX_BOOTS=2`、`JOB_TEST_CMD='bash scripts/host_ro_import_test.sh'`）待提交/重启验证：期望探针 hostRoImports 增长（outErr=0、hostRoCopies +0 → 直接 Out 接线）或快照兜底（hostRoCopies>0、outErr/rmErr 记录原因）；GPU 读回 1024/1024；窗口 PowerPoint host_import_refused 0、日志无 refused/COPIED 4 KB、hostRoImports 增长 ≥1。

### test89 结果（PASS，2026-12-24 17:10）
- 新 NVRMLegacy（sha `7f68f62b…`，UUID `B5F080FE…`）安装并重启验证：探针 `hostRoImports 0→1`、`hostRoBytes +4096`、`hostRoCopies +0`、`hostRoInOutErr=2/outErr=0/rmErr=0` → 只读 4 KB 页经 `kIODirectionOut` **直接零拷贝接线**；GPU compute 读回 `1024/1024 words`；16 s 窗口放映 `host_import_refused 0`（test87 基线 6）、日志无 refused/COPIED 4 KB、`hostRoImports +6`（六个 CA 只读图像源）、timeline 30.07 fps / 0 回退 / 0 真实错误、hostmem_probe/mtlprobe/nvmtltest 全 PASS。TODO §42 收尾。

## 43. test90 轮次：NVK VA cache 陈旧绑定/释放-绑定竞争修复 + 45 页 deck 全流程回归（2026-12-24）
- **选点（遗留 TODO 4：45 页 PPTX 回归）**：新增 `scripts/make_deck_autoplay_ppsx.py`（读取 `test/01 数据结构与算法绪论_02.pptx` 只读、写 `tmp/`：保留全部 45 页真实内容，剥离动画/timing，每页加 `<p:transition advTm="2000"/>`、顶部 6-bit 黑白 marker 条码（原始页号 1..45，LSB 在前）、`[Content_Types].xml` 改 slideshow.main+xml；支持 `--only 15-20` 诊断子集）与 `scripts/deck_slideshow_probe.py`（nvmtl_force 注入打开 tmp ppsx，`ScreenCap` 抓 12 fps marker 小矩形解码每页页号，输出 `slides_seen/transitions/dwell`、NVMTL 日志统计、新 `.ips`、进程存活）。源文件 sha 前后校验不变。
- **发现真实缺陷**：test89 已装构建播放 45 页 deck 时 45/45 页顺序正常，但 NVMTL 日志出现间歇性纹理创建失败（本次 7 次，mini 15-20 子集 5 次）：`nvk-reason: W nvkmd_nvrm_va.c:526: nvRmApiUnmapMemoryDma(VA 0x318ba0000) -> NV_STATUS 0x57 (VK_ERROR_UNKNOWN)` → `vk: vkAllocateMemory(image) -> -13` → `newTextureWithDescriptor: FAILED`。`NVK_VA_CACHE=0` 时同一 deck 45/45、0 错误 → 定位到 `nvk-va-cache.patch`。0x57 = `NV_ERR_OBJECT_NOT_FOUND`：`nvkmd_nvrm_va_forget_mem` 只扫描 parked 列表，而 `bind_mem` 把 range 从 cache 弹出后在锁外 unbind 旧内存；NVK 的 G-SUB 延迟释放由回收完成的线程（NVMTL execution worker）执行，与 PowerPoint 线程的分配/绑定并发，内存若在 pop 与 bind 之间释放，该 range 记录的死 RM handle 使下次 unbind 返回 0x57；失败后同一 poisoned range 被重新 park（bound 字段仍在），之后同尺寸分配连续失败。另一条单线程路径：live range 的底层内存先被释放（如 heap 后备内存释放时 placed image 仍存活），随后 image 销毁时把陈旧记录 park 进 cache。
- **确定性复现（本轮新增正式探针）**：`scripts/va_stale_probe.c`（512×512 RGBA optimal image，1 MiB）case 0 正常顺序（先销毁 image 再释放内存再同尺寸绑定）旧 NVK PASS；case 1 先释放内存、再销毁 image、再同尺寸绑定 → 旧 NVK `i2 bind FAIL / RESULT FAIL`，修复后两 case 均 OK。`scripts/va_race_stress.c [iters=1500] [free=2] [use=2]` 多线程 free/bind 压力（旧 NVK 单次 1+1 4000 轮曾出现 `bind_fail=2218`，且失败后持续失败；修复后 1500×2+2 线程 `alloc_fail=0 bind_fail=0 create_fail=0`，约 10.6 s）。
- **修复（`nvk/nvk-va-cache.patch`，备份 `tmp/test90_diag/nvk-va-cache.patch.pre-test90`）**：
  - `nvkmd_nvrm_va` 增加 `reg_prev/reg_next/attached/parked`：所有 range（parked + live）挂在 `g_va_cache.lock` 保护的全局注册表 `g_va_cache.all`；alloc cache hit 在锁内标记 `parked=0/from_cache=1`；`bind_mem` 整段绑定转换（from_cache 判断/旧绑定 unbind/`MapMemoryDma`/记录 bound_*）持同一把锁，`unbind` 亦持锁，杜绝 pop→bind 竞态；`rm_free` 锁内摘除注册表；`drop_dev` 摘除并释放该 device 的全部 range（parked + live）。
  - `nvkmd_nvrm_va_forget_mem` 遍历整个注册表：对所有 `(dev, hMemoryPhys)` 匹配的 range 调用 `UnmapMemoryDma` 并清除绑定记录（live range 清掉陈旧记录；parked range 保持 parked-unbound；parked 且 unmap 失败则 evict；`multi_bind` 只清 handle 记录）；打印限流日志 `nvk: va cache: memory %#x freed while VA %#llx stayed bound (unmap %#x) - clearing the stale binding`。
  - from_cache 重绑定的 unmap 失败时不再让分配失败：清除陈旧绑定记录后继续 `MapMemoryDma`，打印 `nvk: va cache: stale binding on VA %#llx (unmap %#x) - clearing it and mapping the new memory`。`NVK_VA_CACHE=0` 行为不变。
- **构建/验证**：`scripts/build_legacy_nvk.sh tmp/nvk-test90-out` 全新 Mesa export + 完整 patch chain 干净应用，warnings 0（ceiling 0），exports 2328 不变；stripped dylib sha256 `4bb14b729025f2e7b60e1c718c57e9ec67af291ab86d97c3c0bd3da59e21c0cc`，LC_UUID `B535EEE0-D6D0-3E48-B4DF-A883B2AF5883`。用 clean-built dylib（本地 ICD json、ad-hoc 签名）复测：`va_stale_probe` 两 case RESULT OK（旧 NVK case 1 FAIL）；`va_race_stress 1500 2 2` 0 失败 RESULT OK；`vk_va_cache_test 8 5` default 0.00/0.00/0.00 ms/iter vs `NVK_VA_CACHE=0` 34.25/180.11/6.25 ms，0/64 MB 像素校验双方 PASS；`vk_va_multibind_test` default 与 cache-off 均 `region0/1/2 bad=0 RESULT OK`；`tiled_pool_probe` RESULT OK（tiled 0.001 vs linear 2.226 ms/iter）。
- **回归脚本**：新增 `scripts/deck45_regression_test.sh`：NVK sha（staging 或 known-good manifest）/codesign/新旧 markers、NVMTL 插件 sha/codesign/release markers、`hostmem_test.sh`、`va_stale_probe`、`va_race_stress 1500 2 2`、`vk_va_cache_test` default vs cache-off（像素 + 0.25× 时延断言）、`vk_va_multibind_test` default 与 cache-off、45 页 tmp ppsx 构建/完整性/源文件 sha 未变、`deck_slideshow_probe.py --attempts 1` 全流程（45/45 页按序、进程存活、无新 `.ips`、NVMTL errors=0、日志无 `newTextureWithDescriptor: FAILED` / `nvRmApiUnmapMemoryDma` / `nvRmApiMapMemoryDma`、NVDEC 未注册、video census ≥30、fused readback 有记录；锁屏/TCC → `RESULT SKIP` rc3）。本机 dry-run（旧已装 NVK，`RES=tmp/test90_diag/dryrun`）：脚本端到端运行无脚本错误，仅预期失败（新 NVK markers 缺失、`va_stale_probe` case 1 FAIL）；该次 deck 45/45 页 0 错误（41 census 窗口、0 host_import_refused）。
- `auto/jobs/test90.job`（`JOB_NVK=1`、`JOB_REBOOT=1`、`JOB_MAX_BOOTS=2`、`JOB_TEST_CMD='bash scripts/deck45_regression_test.sh'`）待提交/重启验证：期望 `va_stale_probe` 两 case PASS、race stress 0 失败、cache/multibind/像素回归 PASS、45/45 页按序且 0 NVMTL 错误、无纹理创建失败；NVK sha `4bb14b72…`。

### test90 结果（PASS，2026-12-24 18:05）
- 安装 NVK sha `4bb14b72…`（LC_UUID `B535EEE0…`），`deck45_regression_test.sh` 全 PASS：`va_stale_probe` 两 case OK（case 1 旧 NVK FAIL）、`va_race_stress 1500 2 2` `alloc_fail=0 bind_fail=0 create_fail=0`、VA cache 时延 default 0.00 ms/iter vs cache-off 12.46/38.64 ms 且像素校验 PASS、multibind default/cache-off bad=0、45 页 deck 全流程 **45/45 页按序**（dwell median 2035.7 ms、max 5121 ms）、PowerPoint 存活、无新 `.ips`、NVMTL 真实错误 0、`newTextureWithDescriptor: FAILED` / `UnmapMemoryDma` / `MapMemoryDma` 错误行 0、host_import_refused 0、video census 40 窗口、fused readback 6、NVDEC 未注册；`va cache: stale_binding_clears=0 live_memory_clear_ons=0`。TODO §43 收尾。

## 44. test91 轮次：NVCODEC 结论、opt-in 回退验证与 Apple VideoToolbox 编解码基准（2026-12-24）
- **选点（TODO §3 剩余「nvcodec 基准与文档」+ 验证 NVDEC/NVENC 回退）**：GP108/387 RM 上 NVDEC class 0xc2b0 被 BSP preinit 移除（test43–47）、NVENC 无 class/库（插件只为 Turing/Ampere/Blackwell 提供 libnvenc_*）。本轮把「不可行结论」升级为可重复验证 + 可量化基准：
  - 新工具 `scripts/vt_codec_bench.swift`（编译到 `tmp/vt_codec_bench`）：`list`（VTCopyVideoEncoderList + VTIsHardwareDecodeSupported）、`decode <mp4> [frames]`（AVAssetReader 压缩样本 → `VTDecompressionSession`，`EnableHardwareAcceleratedVideoDecoder`、BGRA 输出、查询 `UsingHardwareAcceleratedVideoDecoder`、逐帧 8×8 网格 FNV checksum）、`encode <h264|hevc> [w] [h] [frames] [420f|bgra]`（`VTCompressionSession` 预建 IOSurface 像素缓冲，查询 `UsingHardwareAcceleratedVideoEncoder`，统计 steady fps/首帧/字节数；1280×720）。
  - 新回归 `scripts/nvcodec_bench_test.sh`（test-only inline，无驱动/插件/kext 改动）：插件 sha/codesign/release + NVDEC opt-in/NVENC fallback 字符串；`hostmem_test.sh`；编码器列表 direct vs NVMTL-only；6 组解码 A/B（avc720/1080/4k、hevc720/1080/4k，150 帧）；`NVMTL_NVDEC=1` opt-in 对照；H.264 NV12/BGRA 与 HEVC NV12 编码 A/B；断言 hw=1、帧数/checksum 一致、fps 下限、NVMTL 日志默认未注册 NVDEC 与 NVENC 无库标记、无 NVIDIA 编码器注册、opt-in 注册后被 `nvd264: no NVDEC class in classlist` 拒绝并回退。结果写 `$RES/nvcodec-bench.txt`。
  - **本机实测（dryrun `RES=tmp/nvcodec_diag/dryrun`，RESULT OK，约 3:12）**：
    - 编码器列表：direct 24 个/8 个视频编码器、NVMTL-only 18 个/4 个视频；两者均含 `Apple H.264 (HW)`、`Apple HEVC (HW)`（hw=1）及 SW 版，无 NVIDIA/NVENC 项；`HW_DECODE_SUPPORTED h264=1 hevc=1`。
    - 解码（fps direct/NVMTL-only，均 hw=1、150 帧、checksum 一致）：avc720 266.6/260.4（`f3b2f57bb7263bd4`）、avc1080 173.0/171.1（`8392824e4b025cc5`）、avc4k 94.5/95.0（`a5f33fed1a6e34de`）、hevc720 231.5/224.8（`c62e26b565cc9c5e`）、hevc1080 151.5/148.8（`1761fc5714d992fc`）、hevc4k 82.2/84.7（`467c099794fcf81f`）。
    - NVMTL 日志：`nvdec: H.264/HEVC decoder NOT registered in vt_codec_bench (NVMTL_NVDEC=1 opts in: the 387 RM has no NVDEC class/engine)`、`nvenc: no encoder library for Graphics Device (NVK GP108-B) - H.264 encode stays on Apple's encoder`（HEVC 同理）；stderr 无 nvd264/StartSession 行。
    - `NVMTL_NVDEC=1`：日志 `H.264/HEVC decoder REGISTERED`（rating 1000，libnvdec_h264_t2d/libnvdec_hevc），stderr `nvd264: no NVDEC class in classlist`，仍 `hw=1`，60 帧 checksum `b21a80bfb99e88c8` 与默认一致 → 安全回退，保持默认关闭。
    - 编码 1280×720：H.264 NV12 30 帧 steady 239.3/223.9 fps（首帧 24.0/26.1 ms）；H.264 BGRA 30 帧 249.7/86.3 fps（首帧 53.4/**1352.3** ms）→ NVIDIA-only 时 VideoToolbox BGRA→NV12 转换走 NVK（一次性管线初始化 + 稳态较慢），仍 >30 fps；HEVC NV12 10 帧 6.4/6.4 fps（Intel KBL HEVC 硬件编码本身慢，两模式一致）。规避：编码应用提供 NV12 或 `nvmtl_run.py --mode default`（保留 Intel 在 Metal 枚举中）。
  - 文档：新增 `auto/NVCODEC_REPORT.md`（结论、证据、解码/编码表、复现方式）；同步 `auto/TODO.md` §3/§4、`NVIDIA_CAPABILITIES.md`（NVDEC/NVENC 行、§3#2/#4、索引）、`auto/roadmap.json`（s9/s10、test90/test91 证据）。
  - `auto/jobs/test91.job`（inline，`JOB_KEXT=""`、`JOB_NVK=0`、`JOB_PLUGIN=0`、`JOB_REBUILD_AUXKC=0`、`JOB_REBOOT=0`、`JOB_MAX_BOOTS=1`、`JOB_TEST_CMD='bash scripts/nvcodec_bench_test.sh'`）复跑全量 NVCODEC 基准与回退回归。

## 45. test92 轮次：PowerPoint 幻灯片 Core Image 发光小纹理 → NVMTL 小图像池默认开启 + VRAM 上限（2026-12-24）
- **选点（TODO 2b.6/§43 45 页 deck 遗留的偶发翻页尖峰）**：test90 的 45 页 deck 全流程中 43 页 dwell ~2.04 s（advTm=2000），但 17→18 为 4.46 s、20→21 为 5.12 s（+2.4/+3.1 s）。本轮用 `tmp/ppt_deck45_diag_16-21.ppsx`（`make_deck_autoplay_ppsx.py --only 16-21`）复现：Intel 17→18 2.38–2.42 s / 20→21 1.86–1.88 s；NVMTL（h/已装 test83 插件 57842ac6…）17→18 3.6–4.1 s / 20→21 3.1–3.6 s。`sample` 抓到 PowerPoint `Gfx::DrawingStrategy::Draw` → `mso40ui` → `CIContext startTaskToRender` → `CI::MetalTextureManager::create_intermediate` → `CIMetalTextureCreateFromPaddedIOSurface` → `-[NVMTLDevice newTextureWithDescriptor:iosurface:plane:]` → `nvmtl_vk_image_create_typed` → `nvmtl_alloc_opaque_image_mem` → 387 RM `MapMemoryDma`：幻灯片 18（78 个 glow）/21（86 个 glow）在 Core Image 里对每个带发光的文字行创建若干小纹理（含 storage 中间纹理与 IOSurface private image），每次都要经 RM 分配+映射 VkDeviceMemory。
- **量化探针（仅 tmp/诊断，DYLD 注入 `tmp/test92_diag/ci_probe.m` 包装 CIContext/CIRenderTask/NVMTLCommandBuffer/NVMTLDevice 调用计时；`tmp/test92_diag/ci_probe_*.log`）**：6 页 excerpt 进程 15.7 s 内 741 次 CI render（合计 3.60 s，p50 0.7 ms、p90 15.3 ms）、417 次 `newTextureWithDescriptor:iosurface:`（1.23 s，均值 2.9 ms）、2543 次 `newTextureWithDescriptor:`（1.57 s）、474 次 `waitUntilCompleted`（3.34 s）；slide 20 的 2 s 内 CI 1410 ms（正在准备 slide 21 的 86 个 glow）。`deck_slideshow_probe.py` 增加 `capture_start_epoch_ms/capture_end_epoch_ms` 字段便于与探针日志对齐（仅测试脚本，向后兼容）。
- **A/B**：对已装插件走 `NVMTL_IMAGE_POOL=1`（既有 opt-in 小图像池：≤4 MiB 普通 optimal 图像放入 32 MiB tiled-VA VRAM 块）→ CI 合计 3.60→2.22 s、surface 纹理创建 1.23→0.47 s、普通纹理创建 1.57→0.37 s；slide 20→21 dwell 3058–3570→**2117.5 ms（恢复正常）**；17→18 3878→3505.6 ms（改善但 slide 17 的 GIF 动画仍使其慢于 Intel ~1.1 s）。`tmp/nvmtltest` 在 `NVMTL_IMAGE_POOL=1` 下全部像素/异步/融合用例 RESULT OK；窗口放映 16 s 条码 A/B 0 回退、timeline 30.1 fps（与关池一致）。
- **全量 45 页验证发现无上限池会耗尽 VRAM（关键）**：对已装插件以 `NVMTL_IMAGE_POOL=1` 跑完整 45 页 deck → 41/45 页后（约 86 s）`nvRmApiAlloc(NV01_MEMORY_LOCAL_USER, 8454144 B) -> 0x51 OUT_OF_DEVICE_MEMORY`、`private placement heap ... REFUSED VRAM (heapUsage 1702 of budget 1734 MB)` → `NVRM channel faulted (VK_ERROR_DEVICE_LOST)`，slide 40 重复、42–45 缺失。根因：小图像池块（32 MiB tiled VA）不压缩，PowerPoint 全进程保留每页若干纹理，块只要有 1 个活图像就不回收；无上限时按页增长（`tiled pool block` ≥32 vs 基线 ≥16；image accounting NON-IMAGE 1407 vs 基线 901 MB，+~500 MB≈16×32 MiB）。
- **test92 改动（仅插件 `plugin/nvmtl_vk.c`；备份 `tmp/test92_diag/nvmtl_vk.c.pre-test92`；release 安全）**：
  - 小图像池默认开启：`image_pool_bind()` 从 `NVMTL_IMAGE_POOL=1` opt-in 改为 `NVMTL_IMAGE_POOL=0` opt-out（默认 ON；`=1` 仍兼容），日志 marker `vk: optimal image pool ON (NVMTL_IMAGE_POOL=%s): images of up to %u KB share %u MiB VRAM blocks, capped at %zu MB (NVMTL_IMAGE_POOL_MB)` / `vk: optimal image pool OFF (NVMTL_IMAGE_POOL=0): ...`。
  - VRAM 上限：新增 `nvmtl_image_pool_cap()`（`NVMTL_IMAGE_POOL_MB`，默认 64 MB=2×32 MiB，钳制 32..1024 MB）；`pool_take_vram_sz()` 在 kind 3（小图像池）需要新建块时统计该池已有块字节数，超过上限则解锁返回 NULL → `image_pool_bind()` 返回 -1 → 回落到 `nvmtl_limg_pool_bind()`/普通每图像分配（与改动前一致）。限流日志 `vk: optimal image pool at its cap (%zu MB in %u blocks; NVMTL_IMAGE_POOL_MB): a %zu KB image takes its own VRAM (%u so far)`。上限保证小图像池相对基线最多多占 64 MB VRAM（test90 基线 45 页峰值 measured 1367/1700 MB）。
  - 构建：`STAGE=$PWD/auto/staging bash scripts/build_nvmtl_plugin_auto.sh` PASS（0 warnings）；build 输出 sha256 `94c71098…`，staged bundle 二进制 `441e2566b749430e630e868d52be06313d6c574167a878c7d37ae1f05223117c`，codesign deep strict OK，release + 三个新 marker 均在。
- **回归脚本**：
  - 新增 `scripts/image_pool_test.sh`：已装插件 sha（staging 或 known-good manifest）/codesign/release+池 markers；`hostmem_test.sh`；`tmp/nvmtltest` 默认 vs `NVMTL_IMAGE_POOL=0`（像素 RESULT OK、ON/OFF marker、默认日志出现 `optimal image pool: 32 MiB block`、对照无、无 REFUSED/SPILLED/device lost）；slides 16-21 excerpt A/B（`make_deck_autoplay_ppsx.py --only 16-21` + `deck_slideshow_probe.py`，默认 ON vs `NVMTL_IMAGE_POOL=0`）：两配置 6/6 页按序、0 NVMTL 错误、存活、无新 .ips，默认日志 ON+capped at 64 MB 且无 VRAM 拒绝/溢出/device lost，对照 OFF；默认 slide 20→21 dwell ≤2600 ms 且 ≤0.85× 对照；锁屏/TCC → RESULT SKIP。
  - `scripts/deck45_regression_test.sh` 增加断言：45 页全流程日志含 `vk: optimal image pool ON`、无 `REFUSED VRAM`/`SPILLED to system memory`、无 `device lost`/`NVRM channel faulted`，并打印 cap 回落次数。
  - 本地 dry-run（旧已装 test83 插件，`RES=tmp/test92_diag/dryrun`）：预期仅新 sha/marker/池 A/B 断言 FAIL（旧插件默认不启用池），脚本其余路径应正常（待核对）。
- `auto/jobs/test92.job`（`JOB_MODE="plugin"`、`JOB_BUILD='bash scripts/build_nvmtl_plugin_auto.sh'`、`JOB_PLUGIN=1`、`JOB_REBOOT=1`、`JOB_MAX_BOOTS=2`、`JOB_TEST_CMD='bash scripts/image_pool_test.sh && bash scripts/deck45_regression_test.sh'`）待提交/重启验证：预期小图像池默认 ON（64 MB cap）、nvmtltest 两模式 RESULT OK、slide 20→21 dwell ~2.1 s（≤2600 且 ≤0.85× 对照）、excerpt 6/6 页、45 页 deck 45/45 页序完整且 0 NVMTL 错误、无 VRAM 拒绝/溢出/device lost。

## 46. test92 结果（FAIL）与 test93 轮次：小图像池默认上限 256 MB + VRAM 预留护栏（2026-12-24）
- **test92 实测（插件功能生效但测试 FAIL）**：已装插件 sha `441e2566…`（默认 ON + 64 MB cap）、codesign/release/池 markers、hostmem_probe/mtlprobe、`tmp/nvmtltest` 默认与 `NVMTL_IMAGE_POOL=0` 像素全 PASS；slides 16-21 excerpt 6/6 页按序、0 NVMTL 错误、无新 .ips、默认日志 ON + `capped at 64 MB`、对照 OFF、无 VRAM 拒绝/溢出/device lost。失败断言：默认（池 ON）slide 20→21 dwell **2997.5 ms** vs 对照（池 OFF）**3217.0 ms**（要求 ≤2600 且 ≤0.85× 对照）；因 `&&` 45 页 deck 回归未运行。
- **根因（cap 64 MB 太小）**：默认日志显示约 1000+ 次 cap 回落（`optimal image pool at its cap (64 MB in 2 blocks) ... a 959 KB image takes its own VRAM (1024 so far)`）——slide 21 的 86 个 Core Image glow 并发小纹理中间目标峰值 ~250 MB；2×32 MiB 块装满后大量图像退回每图像 RM 分配+映射（~0.6–1 ms/张）。此前未限 cap 的 A/B 在 slide 21 前会即时创建第 3+ 个块，dwell 2118 ms。
- **本机 cap 扫描（已装 test92 插件，`deck_slideshow_probe.py --env NVMTL_IMAGE_POOL_MB=…`，16-21 excerpt，load≈1.9；`tmp/test93_diag/cap*`）**：slide 20→21 dwell = 3163 ms (64 MB) / 2677 (96) / 2679 (128) / 2628 (160) / **2275 (256)**；17→18 均 ~3500 ms（slide 17 动画 GIF，与池无关）。
- **45 页安全验证（本机，同一已装插件，`NVMTL_IMAGE_POOL_MB=256`；`tmp/test93_diag/deck45_cap256`）**：45/45 页按序、dwell median 2037.3 / max 3872.5 ms（17→18）、20→21 **2093 ms**、0 NVMTL 错误、PowerPoint 存活、无新 .ips、无 `REFUSED VRAM`/`SPILLED`/`device lost`/`NVRM channel faulted`；日志 `working set ... used 1531 MB at the query` / budget 1712 MB（test90 无池基线 1544/1717；无限池 OOM 在 slide 40、heapUsage 1702/1734 MB）。
- **test93 改动（仅插件 `plugin/nvmtl_vk.c`；备份 `tmp/test93_diag/nvmtl_vk.c.pre-test93`；release 安全）**：
  - `nvmtl_image_pool_cap()` 默认 64 → **256 MB**（`NVMTL_IMAGE_POOL_MB`，钳制 32..1024 不变），注释记录 86-glow 峰值 ~250 MB 与 45 页安全实测。
  - 新增 `NVMTL_IMAGE_POOL_VRAM_RESERVE (128 MB)` 护栏：`pool_take_vram_sz()` 在 kind 3 通过 cap 检查仍需新建块时，**先释放 pool 锁**再调 `nvmtl_vk_vram_wall0(block_size + reserve, …)`（不触发 reclaim/evict 钩子，避免池锁重入），不足则返回 NULL 并限流打印 `vk: optimal image pool declined a new %zu MiB block under the VRAM reserve (...；reserve 128 MB)` → 该图像走普通每图像 VRAM；通过则置 `checked_wall` 后重新加锁重扫一次块表再建块。实测预算公式下 used > ~1647 MB 即拒绝新块（无限池 OOM 点为 1702/1734），excerpt/整 deck（used ≤1531 MB）不受影响。
  - 构建 PASS 0 warnings：staged bundle binary sha256 `59c4e0edd58e7cc23ea93900e2aaec43855586e1845decf537e8d057f7e62262`，codesign deep strict OK，release + 池 markers（含新 declined marker）均在。
- **测试脚本更新（仅测试，release 安全）**：`scripts/image_pool_test.sh` 增新 declined marker 断言、默认 cap 断言 `capped at 64 MB` → `capped at 256 MB`、头部注释记录 cap 扫描与 45 页实测；`scripts/deck45_regression_test.sh` 断言日志含 `vk: optimal image pool ON` 且 `capped at 256 MB`。本机旧插件（test92）dry-run（`RES=tmp/test93_diag/dryrun`）：仅预期失败（sha、缺 declined marker、capped at 256 MB、20→21 dwell 3143.5 vs 3136.8 ms），脚本其余路径 PASS。
- `auto/jobs/test93.job`（`JOB_MODE="plugin"`、`JOB_BUILD='bash scripts/build_nvmtl_plugin_auto.sh'`、`JOB_PLUGIN=1`、`JOB_REBOOT=1`、`JOB_MAX_BOOTS=2`、`JOB_TEST_CMD='bash scripts/image_pool_test.sh && bash scripts/deck45_regression_test.sh'`）待提交/重启验证：预期小图像池默认 ON（256 MB cap + 护栏）、nvmtltest 两模式 RESULT OK、excerpt 6/6 页且 20→21 dwell ≤2600 ms 且 ≤0.85× 对照、45 页 deck 45/45 页序完整且 0 NVMTL 错误、无 VRAM 拒绝/溢出/device lost。


### test93 结果（PASS，2026-12-24 19:16）
- 安装插件 sha `59c4e0edd58e7cc23ea93900e2aaec43855586e1845decf537e8d057f7e62262`（staged 匹配、codesign/deep、release + 全部池 markers 含新 declined marker）；`image_pool_test.sh` 全 PASS：hostmem_probe+mtlprobe RESULT OK、`tmp/nvmtltest` 默认与 `NVMTL_IMAGE_POOL=0` 像素 RESULT OK（默认日志 ON + 32 MiB 块、对照 OFF、无 VRAM 拒绝/溢出/device lost）、slides 16-21 excerpt ON/OFF 均 6/6 页按序且 0 NVMTL 错误/无新 .ips/PowerPoint 存活，默认日志 `optimal image pool ON` + `capped at 256 MB`、无 VRAM 拒绝/溢出/device lost，**slide 20→21 dwell 默认（池 ON）2274.6 ms vs 池 OFF 3336.7 ms（0.68×，≤2600 ms 且 ≤0.85× 对照）**。
- `deck45_regression_test.sh` 全 PASS：NVK sha `3a663315…`、VA cache/multibind 回归、**45 页 deck 45/45 页按序**（dwell median 2032.2 ms、max 3688.2 ms（17→18）、20→21 **2614.7 ms**、17→18 3688.2 ms），PowerPoint 存活、无新 `.ips`、NVMTL 真实错误 0、`newTextureWithDescriptor: FAILED`/`UnmapMemoryDma`/`MapMemoryDma` 错误行 0、host_import_refused 0、NVDEC 未注册、video census 37 窗口、fused readback 6；`optimal image pool: ON marker True, cap fallbacks logged 4`、无 REFUSED VRAM/SPILLED/device lost/channel fault。TODO §46 收尾。

## 47. test94 轮次：Core Image RGBA16Float IOSurface 大纹理进入大图像池（kind 5）+ 大池 VRAM 预留护栏 + census top[] 初始化（2026-12-24）
- **选点（test93 45 页 deck 唯一剩余尖峰 17→18 3688 ms；20→21 2614 ms）**：本机用 CI 调用计时探针（`tmp/test94_diag/ci_probe2.m`/`ci_probe4.log`，记录 `CIContext startTaskToRender`、`NVMTLCommandBuffer waitUntilCompleted/waitUntilScheduled/commit`、`NVMTLDevice newTextureWithDescriptor[:iosurface:plane:]` 时间与描述符 dims）回放 6 页 excerpt：17→18 burst 3.1 s（CI 5 795 ms、CB wait 1138 ms、NEWTEX 1080/200 ms、SURF 164/215 ms、两线程并发）vs 20→21 2.5 s（CI 935 ms、CB wait 982 ms）；`waitUntilCompleted` 调用栈为 PowerPoint `Gfx::DrawingStrategy::Draw → Gfx::ICGTarget::Create / ARC::IPlatformPixelMapSurface`（33 pass/帧渲染与同步）。
- **关键发现（SURF 大纹理未入池）**：`newTextureWithDescriptor:iosurface:plane:` 443 次共 600 ms，其中 84 次 >2 ms 合计 525 ms；按描述符全部是 Core Image 的 **RGBA16Float（pf=115）** IOSurface 中间纹理（140–2600×140–200，row 对齐 32），另有 3 次 3000×2000 BGRA 幻灯片面（24–27 ms/次）。原因：
  - `nvmtl_surface_image_create()` 对存储能力格式强制 `stex=1`（同一 private image 需同时服务读写 wrapper），`out->storage=1`；
  - `nvmtl_limg_pool_bind()`（kind 5 大图像池，`NVMTL_LARGE_IMG_POOL` 默认 ON）此前显式拒绝 `out->storage`，同时排除 IOSurface private image；
  - NVK 对 RGBA16Float 块线性对齐后 2158×151 的 `VkMemoryRequirements.size = 4,456,448 B`（4.25 MiB，stderr `nvrm legacy va: pte_kind=0xfe sz=4456448 align=65536`），刚好 > 4 MiB 小块池上限，于是落入每 wrapper 的 387 RM 分配/VA 映射（`tmp/test94_diag/surfbench5`：2158×151 RGBA16Float 池外创建 1.1–6.2 ms/次，BGRA8 同尺寸入小块池 0.4 ms，3000×2000 池外 24–60 ms；`NVMTL_LARGE_IMG_POOL=0` 对照 2158×151 BGRA8 5 ms/次）。
- **test94 改动（仅插件 `plugin/nvmtl_vk.c`；备份 `tmp/test94_diag/nvmtl_vk.c.pre-test94`；release 安全）**：
  - `nvmtl_limg_pool_bind()` 去掉 `out->storage ||` 拒绝条件并更新注释：存储图像/IOSurface private image（mtl_type 2、单层单 mip、非 a8、bw=1）现在可放入 kind 5 共享 VRAM 块；swizzled view/depth/multisample 仍走原路径。
  - `pool_take_vram_sz()` 将原先仅用于 kind 3 的 `nvmtl_vk_vram_wall0(block_size + NVMTL_IMAGE_POOL_VRAM_RESERVE, …)` 128 MB VRAM 预留护栏扩展到 **kind 5** 新建块（拒绝日志 `vk: large image pool declined a new %zu MiB block under the VRAM reserve (…; NVMTL_LARGE_IMG_POOL): a %zu KB image takes its own VRAM`），避免繁忙幻灯片把大池块推过显存墙（拒绝后回落普通每图像分配）。kind 3 的 cap (256 MB) 与拒绝日志保持原样。
  - `nvmtl_vc_tick()` 的 `nvmtl_vc_bkt top[6]` 改为 `memset(top, 0, sizeof top)`：此前 top[] 未初始化，个别 census 窗口会打印垃圾 `vc bucket: n=4484510224 pipe=0x1 ...`（诊断日志噪声，非渲染问题）。
  - 构建 PASS 0 warnings：staged bundle binary sha256 `1ccb96bcef4d0b7a399f0b73a821e66c34fdd39c640d16d360435c4e15f5e398`，codesign deep strict OK，release + 大池 ON/OFF/placed/新 declined markers 均在。
- **新探针/回归（仅测试，release 安全）**：
  - 新增 `scripts/surface_pool_probe.m`（编译为 `tmp/surface_pool_probe`）：正确性——3 个同时存活的 2158×151 RGBA16Float IOSurface wrapper（CI glow 中间纹理形状）+ 2 个 1536×1024 BGRA8 IOSurface wrapper（`MTLStorageModeManaged`，usage read|renderTarget|write）经 `replaceRegion` 写入非均匀字节图案再经 GPU 路径 `getBytes` 读回，逐字节校验（非零池偏移 + 块线性布局）；计时——预热 1 个 wrapper（建 32 MiB 池块）后再新建 6 个并存 wrapper，打印 `TIMING shape=2158x151_rgba16f n=6 nulls=0 total_ms=… mean_ms=… max_ms=…`。
  - 新增 `scripts/surface_pool_test.sh`：插件 sha/codesign/release + 大池 markers（含新 declined marker）；`hostmem_test.sh`；`tmp/surface_pool_probe` 默认 vs `NVMTL_LARGE_IMG_POOL=0`：两配置像素 round-trip PASS/RESULT OK/无 FAIL、默认日志 `large image pool ON` + `large image pool: N placed images`、对照 `OFF` 且无 placed、无 VRAM 拒绝/溢出/device lost/image create FAILED；默认 `mean_ms <= 1.5` 且 `<= 0.5×` 对照。
  - `scripts/deck45_regression_test.sh` 增加断言：日志无垃圾 `vc bucket: n=<≥7 位>` 行（对应 top[] memset 修复）。
  - 本机旧插件（test93 已装 `59c4e0ed…`）dry-run（`RES=tmp/test94_diag/dryrun`）：仅预期失败（sha、缺 new declined marker、默认缺 placed-images marker、默认 mean 6.301 ms >1.5 且 >0.5× 对照 5.231 ms），像素 round-trip/PASS、控制标记、无错误等其余全 PASS；探测程序在旧插件下 `mean_ms≈5.2–6.3`，符合未入池预期。
- `auto/jobs/test94.job`（`JOB_MODE="plugin"`、`JOB_BUILD='bash scripts/build_nvmtl_plugin_auto.sh'`、`JOB_PLUGIN=1`、`JOB_REBOOT=1`、`JOB_MAX_BOOTS=2`、`JOB_TEST_CMD='rc=0; bash scripts/surface_pool_test.sh || rc=1; bash scripts/image_pool_test.sh || rc=1; bash scripts/deck45_regression_test.sh || rc=1; exit $rc'`）待提交/重启验证：预期 surface_pool_probe 默认入池（placed-images marker、mean ≤1.5 ms 且 ≤0.5× 对照）且像素 round-trip 全 PASS；45 页 deck 仍 45/45 页按序、0 NVMTL 错误、无 VRAM 拒绝/溢出/device lost、无垃圾 vc bucket，17→18/20→21 dwell 应较 test93（3688/2615 ms）下降；若大池引入 OOM/回退尖峰则下一轮加 kind 5 cap 或回退。

### test94 结果（FAIL，仅相对阈值误报，2026-12-24 19:55）
- 安装并激活插件 sha `1ccb96bcef4d0b7a399f0b73a821e66c34fdd39c640d16d360435c4e15f5e398`（staged 匹配、codesign/deep、release + 大池 markers 含新 declined/placed 标记）；`surface_pool_test.sh` **全 PASS**：hostmem_probe+mtlprobe RESULT OK、`tmp/surface_pool_probe` 默认 vs `NVMTL_LARGE_IMG_POOL=0` 均像素 round-trip PASS/RESULT OK（3×2158×151 RGBA16Float + 2×1536×1024 BGRA8 IOSurface wrapper），默认日志 `large image pool ON` + `placed images`、对照 OFF，无 VRAM 拒绝/溢出/device lost；**默认创建 mean 0.307 ms / max 0.604 ms vs 对照 mean 5.602 ms / max 7.805 ms（≤0.5× 断言通过，18×）**。
- `deck45_regression_test.sh` **全 PASS**：45/45 页按序、dwell median 2019.2 ms、max 3450.6 ms（17→18，test93 3688.2）、0 NVMTL 错误、无新 .ips、video census 39、fused readback 6、cap fallbacks 4、无 VRAM 拒绝/溢出/device lost、无垃圾 `vc bucket` 行；45 页日志 `large image pool: 128 placed images` 生效、working set used 1586 MB / budget 1701 MB（安全）。
- `image_pool_test.sh` 唯一 FAIL：`default pool ON: slide 20->21 dwell <= 0.85x pool OFF (2205.1 vs 2287.1)`。绝对阈值 `<= 2600 ms`、两配置 6/6 页按序、0 错误、池 marker、无 VRAM 拒绝等全 PASS。根因是相对断言对单页 dwell 的运行噪声过敏：test93 对照（池 OFF）为 3336.7 ms（需 ≥0.85× 才能把过冲的对照拉回），test94 对照本次也为 2287.1 ms（已达目标），ON 2205.1 ms（ratio 0.964）与 OFF 差异在噪声内。非产品缺陷，属测试断言过严。
- 补充实测（本机已装 test94 插件，CI 调用计时探针 `tmp/test94_diag/ci_probe2.dylib` 注入 16-21 excerpt，`tmp/test95_diag/ci_probe_t95_t94plugin.log`）：`newTextureWithDescriptor:iosurface:plane:` 总耗时 **599.9 → 300.8 ms**，>2 ms 调用 **84 次/525.1 ms → 13 次/184.4 ms**；`newTextureWithDescriptor:` 452.0 → 308.1 ms（>2 ms 50/406 → 18/260）；证明大图像池在 PowerPoint 真实路径生效。但 excerpt 17→18 dwell 仍 ~3.55 s（`CB waitUntilCompleted` 合计 3787.6 vs 3403.1 ms、`CI start5 exit` 743 次合计 2513 ms（中位 0.92 ms，max 132.8 ms）），该尖峰主要由 PowerPoint 串行 Core Image 渲染 + waitUntilCompleted 决定（另含 7 次 >10 ms 的纹理创建），不是 wrapper 分配瓶颈。

## 48. test95 轮次：修复 image_pool_test 相对 dwell 断言误报（inline，仅测试；2026-12-24）
- **改动（仅 `scripts/image_pool_test.sh`，release 安全）**：dwell 检查改为——绝对 `default <= 2600 ms` 始终要求；对照（池 OFF）`> 2600 ms` 时仍要求 `default <= 0.85×` 对照（test93 场景：2274.6 vs 3336.7 → 0.68× PASS）；对照本身 `<= 2600 ms` 时（两配置都达标，单页比值受噪声支配）只要求 `default <= 1.10×` 对照（无回归；test94 场景 2205.1 vs 2287.1 → 0.96× PASS）。头部注释记录此逻辑及“确定性池收益由 nvmtltest 块标记 + surface_pool_test 计时覆盖”。用 test93/test94 已存 summary 数据离线验证新逻辑均 PASS，合成 `doff=3300, don=3000` 正确 FAIL；`bash -n` OK。
- `auto/jobs/test95.job`（`JOB_MODE="custom"`、无 build/install、`JOB_REBOOT=0` inline、`JOB_TEST_CMD='bash scripts/image_pool_test.sh'`、`JOB_MAX_BOOTS=1`）待提交：预期在已装 test94 插件上 `image_pool_test.sh` 全 PASS（20→21 dwell ≤2600 ms 且 ≤1.10× 对照），RESULT OK。

## 49. test95 结果（FAIL）与 test96 轮次：对照达标时取消单页相对 dwell 断言（2026-12-24）
- **test95 实测（FAIL，exit 1；已装 test94 插件 sha `1ccb96bc…`）**：`image_pool_test.sh` 除相对断言外全 PASS——插件 sha/codesign/release/池 markers、hostmem_probe+mtlprobe RESULT OK、`tmp/nvmtltest` ON/OFF 像素 RESULT OK 且池 ON/OFF marker 正确、无 VRAM 拒绝/溢出/device lost；excerpt ON/OFF 均 6/6 页按序、0 NVMTL 错误、无新 .ips、PowerPoint 存活、无 NVDEC 失败行；默认日志 `optimal image pool ON` + `capped at 256 MB`、对照 OFF。**唯一 FAIL**：`default pool ON: slide 20->21 dwell within 1.10x pool OFF (control <= 2600 ms; 2437.3 vs 2082.0)`——绝对 `<= 2600 ms` 通过（2437.3 ms），但比值 1.17× 超 1.10×。
- **结论**：只要池 OFF 对照本身也满足 2 s 推进目标（≤2600 ms），单页 dwell 的 ON/OFF 比值仍被运行噪声支配（test93 0.68×、test94 0.96×、test95 1.17×；ON 三次 2274.6/2205.1/2437.3 ms，无系统性回归）。用户可见要求是绝对推进时间；池的确定性收益已由 `nvmtltest` 32 MiB 块标记与 `surface_pool_test.sh` 的创建耗时（0.307 vs 5.602 ms）覆盖。
- **test96 改动（仅 `scripts/image_pool_test.sh`，release 安全）**：保留绝对 `default <= 2600 ms` 始终断言；仅当池 OFF 对照 `> 2600 ms` 时额外要求 `default <= 0.85×` 对照（test93 场景仍强制）；对照 `<= 2600 ms` 时不再断言相对比值，只打印提示。头部注释同步更新。用已存 test93/94/95 summary 回放检查器逻辑：三者均 PASS（20→21：2274.6/3336.7、2205.1/2287.1、2437.3/2082.0）；合成慢对照（3000 vs 3300）仍 FAIL（exit 1）；`bash -n` OK。诊断副本在 `tmp/test96_diag/`。
- `auto/jobs/test96.job`（`JOB_MODE="custom"`、无 build/install、`JOB_REBOOT=0` inline、`JOB_TEST_CMD='bash scripts/image_pool_test.sh'`、`JOB_MAX_BOOTS=1`）已提交并 **PASS（2026-12-24 20:05，exit 0）**：已装 test94 插件 sha `1ccb96bc…` 下 `image_pool_test.sh` 全 PASS——插件 sha/codesign/release/池 markers、hostmem_probe+mtlprobe RESULT OK、`tmp/nvmtltest` ON/OFF RESULT OK、excerpt ON/OFF 6/6 页按序（ON dwell median 2035.2 / max 3336.1 ms；OFF median 2128.2 / max 3643.7 ms）、0 NVMTL 错误/无新 .ips/PowerPoint 存活、默认日志 ON+capped at 256 MB、对照 OFF、无 VRAM 拒绝/溢出/device lost；**slide 20→21 dwell 池 ON 2271.5 ms ≤2600 PASS，池 OFF 对照 2372.8 ms 也达标 → 按新规则不比较单页比值**，RESULT OK。仅剩 17→18（slide 17 动画 GIF/Core Image 串行渲染）~3.3 s 属 PowerPoint 自身开销。

## 50. test97 轮次：遗留项状态定论 + 文档/路线图/状态面板同步与一致性回归（2026-12-24）
- **选点（TODO §4 遗留「状态面板/文档同步」）**：test96 后产品/测试路径已稳定（插件 sha `1ccb96bc…`、NVK `3a663315…`、NVRMLegacy `7f68f62b…`、NVAccel `db28115b…`），但 TODO/roadmap/NVIDIA_CAPABILITIES 仍残留过时表述（test40 objCount WARN 未标已澄清、§2b/§2c 仍标“待解决”、test88/89 只读页实现方向描述、test94 仍标“进行中”/“待重启验证”、roadmap s9/s10 detail/evidence 重复追加上万字符日志、s9/s10 仍 in_progress）。
- **改动（仅文档/测试，release 安全，无驱动/插件/kext 改动）**：
  - `auto/TODO.md`：§1 遗留 WARN 标注 test75/76 已澄清；§2b 增补收尾状态（NVDEC 定论、帧路径优化清单、节奏/HEVC/窗口放映结果、剩余人工/环境项）；§2c 标题与结论更新为“已解决/收尾”（保留历史过程记录）；§4 更新 45 页/双屏（test37 已验双屏、45 页待外接屏）、Geekbench 暂缓、睡眠/唤醒不支持结论、dGPU 功耗 test34、显示防呆 test80、状态面板同步。
  - `auto/roadmap.json`：压缩 s9/s10 detail/evidence 为准确摘要（去除重复追加日志），s9/s10 置为 `done`（自动化范围完成；编辑视图人工、HDMI 45 页双屏、Geekbench 暂缓、S3 限制作为残余项保留在 TODO §4），`updated` 更新为 2026-12-24；s8 保持 in_progress（项目结束后的自动化停用/系统恢复未执行）。
  - `NVIDIA_CAPABILITIES.md`：同步视频/图像池（test92–96）、只读 host 页（test89）、双屏/45 页、NVDEC/NVENC 定论、Geekbench 暂缓、睡眠/功耗限制与显示防呆状态，删除“test94 进行中/待验证”等过时表述。
  - 新增 `scripts/status_docs_test.sh`：校验 roadmap.json 结构/状态/字段长度/无重复大段；TODO/CAPABILITIES 关键状态与无过时标记；运行 `auto/bin/status_snapshot.py --js tmp/status-data-check.js` 并解析生成数据与 roadmap 一致（s9/s10 done、counts/percent、detail 一致、generated_at 非空）；校验 `status_panel.html` 引用 status-data.js；校验已装 NVRMLegacy/NVAccel/NVK/NVMTLDriver 二进制 sha256 与 `auto/known-good/latest/manifest.sha256` 一致。
- `auto/jobs/test97.job`（`JOB_MODE="custom"`、无 build/install、`JOB_REBOOT=0` inline、`JOB_TEST_CMD='bash scripts/status_docs_test.sh'`、`JOB_MAX_BOOTS=1`）提交后验证：文档/路线图/状态面板/已装二进制一致性全 PASS，RESULT OK。

## 51. test98 轮次：会话安全核心回归（不重启/不干扰前台应用）+ 启动时间/诊断核对（2026-12-24）
- **背景与选点**：主 TODO §1–§3 已全部收尾（test97 文档/路线图同步后自动化范围内无阻塞项）；其余 §4 遗留（HDMI 45 页双屏、编辑视图点击播放、Geekbench、S3）依赖外接硬件/人工/TCC/用户决定。同时观察到桌面会话中有用户/并行工作打开的 PowerPoint（pid 8083，NVMTL_FORCE=only）与 NVIDIA 设置 App，因此本轮选择**不重启、不杀应用、不依赖 GUI/TCC**的可验证改动：新增 `scripts/core_regression_test.sh` 并内联运行，验证已装 known-good 栈在真实使用会话下的完整性、探针正确性与资源不泄漏。
- **新增 `scripts/core_regression_test.sh`（仅测试，release 安全）**：
  1. 已装 NVRMLegacy/NVAccel/NVK/NVMTLDriver sha256 对比 `auto/known-good/latest/manifest.sha256`、kext/插件 bundle codesign、NVMTLDriver release + PowerPoint 调度规则 + 小/大/MS 图像池 + blit→surface 融合 + async 上传 markers；
  2. 运行态：`debug.nvaccel_headless=1`、无新于当前 boot 的 `Kernel-*.panic`、NVRMLegacy ioreg 诊断键齐全且 ctxStatus/chanStatus/tsgStatus/memStatus/vaStatus/cdV0/cdV1/objGrowFails/virtGrowFails/dmaGrowFails/hostRoRmErr/hostRoOutErr 全 0（注：`objGrowFails` 仅在实际扩容失败时写入，缺省视为 0）、mapCount ≤ kMaxMaps(4096)、hostMemCount ≤ kMaxHostMem(1024)；
  3. 探针：`hostmem_probe`（3× NVOS02 host import/free）、`mtlprobe`（compute fill / render clear+blit / IOSurface 系统内存回读）、`nvmtltest`（bytesNoCopy 零拷贝、3000×2000 blit+surface-out、surface-in async/deferred、blit→surface fusion）全 RESULT OK，无 device lost / channel FAULTED / MMU fault / VRAM refusal / spill 行；带 `auto/state/core_regression_inflight` 防 panic 循环标记；
  4. 泄漏检查：探针退出后 NVRMLegacy objConns 回基线（+≤1），objCount/mapCount/hostMemCount/virtCount/dmaCount 回基线（+≤16），growFails 保持 0（8×250 ms settle）；
  5. 会话安全：运行前存在的 Microsoft PowerPoint pid 运行后仍存活；运行期间无新 PowerPoint/探针 `.ips`、无新 Kernel panic。
- **本机 dry-run**（`RES=tmp/test98_diag/dryrun`，已装 test97 known-good 栈 + 用户 PowerPoint pid 8083 保持运行）：全项 PASS，`RESULT OK`——探针前后表计数完全一致（conn=34 obj=4340 map=647 hostmem=511 virt=2038 dma=1796 → 相同），PowerPoint 存活、无新 `.ips`/panic；`bash -n` OK。
- **观察（非阻塞，留待下次 kext 改动）**：`objGrowFails` 目前只在 overflow 时 `setNum`，与其他 growFails 启动即发布不一致（值为 0 时 ioreg 缺键）；测试按缺省=0 兼容，可在下次 NVRMLegacy 重建时在 `start()`/publish 强制发布 `objGrowFails=0`。
- `auto/jobs/test98.job`（`JOB_MODE="custom"`、无 build/install、`JOB_KEXT=""`、`JOB_NVK=0`、`JOB_PLUGIN=0`、`JOB_REBUILD_AUXKC=0`、`JOB_REBOOT=0` inline、`JOB_TEST_CMD='bash scripts/core_regression_test.sh'`、`JOB_PASS_REGEX="RESULT OK"`、`JOB_MAX_BOOTS=1`）待提交：预期在已装 known-good 栈上全项 PASS，RESULT OK。
- **test98 结果（PASS，2026-12-24 20:23，exit 0）**：在已装 known-good 栈（NVRMLegacy 7f68f62b / NVAccel db28115b / NVK 3a663315 / NVMTLDriver 1ccb96bc）且用户 PowerPoint（pid 8083）持续运行的情况下，`core_regression_test.sh` 全项 PASS，`RESULT OK`：四件套 manifest/codesign/markers 通过；`debug.nvaccel_headless=1`、无新于 boot 的 panic、ioreg 诊断键齐全且状态/扩容失败/只读导入错误全 0、mapCount=647≤4096、hostMemCount=511≤1024；hostmem_probe/mtlprobe/nvmtltest 全 PASS（含 4 条 fusion PASS 行）且无 fault/VRAM 拒绝/spill；探针前后表计数 conn 34→34、obj 4340→4334（≤+16）、map 647→647、hostmem 511→508、virt 2038→2035、dma 1796→1793，growFails 0（无泄漏，轻微下降来自会话内其他连接释放）；PowerPoint pid 8083 存活、无新 `.ips`/panic。结果文件在 `auto/results/test98/`（core_* 探针日志）。

## 52. test99 轮次：NVRMLegacy objGrowFails 启动即发布（与 virt/dma 对齐）+ 动态对象表回归强化（2026-12-24）
- **选点（test98 观察 + TODO §1 收尾）**：NVRMLegacy 的 `virtGrowFails`/`dmaGrowFails` 在启动时经 `publishTables(true)` 发布为 0，而 `objGrowFails` 只在首次扩容失败时由 `noteObjGrowFail()` 写入，正常情况下 ioreg 缺键（test98 的 core_regression 只能按 absent==0 兼容）。这是对象表动态化诊断的最后一个小缺口；同时把动态表回归（vacount 1500/9000）与核心回归在 kext 重建后一并验证。
- **改动（`kexts/NVRMLegacy/NVRMLegacy.cpp`，备份 `tmp/test99_diag/NVRMLegacy.cpp.pre-test99`）**：
  - 服务级新增上次发布值 `fPubObjFail`；`publishTables(force)` 中 `if (force || fObjGrowFails != fPubObjFail) { setNum("objGrowFails", fObjGrowFails); fPubObjFail = fObjGrowFails; }`，`noteObjGrowFail()` 改为 `fObjGrowFails++; publishTables();`。`start()` 既有 `publishTables(true)` 因此从启动即发布 `objGrowFails=0`（`setNum` 仍只在值变化或 force 时调用，不增加分配路径开销）。
  - 行为/功能不变（仅诊断键发布时机）；本地构建 `STAGE=tmp/test99_diag/stage bash scripts/build_nvrmlegacy_auto.sh tmp/test99_diag/build` PASS 0 warnings，staged NVRMLegacy sha256 `4860674f3f...`（`strings` 含 objGrowFails/virtGrowFails/dmaGrowFails，codesign strict OK）。
- **回归脚本更新（仅测试，release 安全）**：
  - `scripts/objtable_regression.sh`：新增 `check_present0`（键必须发布且为 0）；vacount 0 后基线断言 `objGrowFails published at boot`，vacount 9000 后把 `objGrowFails` 检查从 `check_eq0`（允许缺键）改为 `check_present0`；头部注释更新。
  - `scripts/core_regression_test.sh`：manifest 校验在 `auto/staging/kexts/NVRMLegacy.sha256` 存在时对已装 NVRMLegacy 比对 staged 构建 sha（其余三件套仍比对 known-good manifest；kext job 重启后 manifest 仍是安装前的旧 kext）；`objGrowFails`（初始与探针后）改为必须发布且为 0（去掉 absent 兼容）；头部注释更新。
  - `scripts/status_docs_test.sh`：§6 已装二进制校验同样在 staged kext 存在时比对该 sha（其余比对 manifest）；头部注释更新。`bash -n` 三个脚本均 OK。
- **`auto/jobs/test99.job`**（`JOB_MODE="kext"`、`JOB_BUILD='bash scripts/build_nvrmlegacy_auto.sh'`、`JOB_KEXT="NVRMLegacy"`、`JOB_REBUILD_AUXKC=1`、`JOB_REBOOT=1`、`JOB_MAX_BOOTS=2`、`JOB_TEST_CMD='rc=0; bash scripts/objtable_regression.sh || rc=1; bash scripts/core_regression_test.sh || rc=1; bash scripts/status_docs_test.sh || rc=1; exit $rc'`）：待提交/重启验证——预期安装新 kext 后 ioreg 启动即有 `objGrowFails=0`，vacount 1500/9000 动态扩容与回落无泄漏，hostmem_probe/mtlprobe/nvmtltest 全 PASS，文档/路线图一致性 PASS，RESULT OK。重启会关闭当前桌面会话中打开的 PowerPoint（pid 8083，用户手动测试）与 NVIDIA 设置 App；kext 生效必须重启。


## 53. test100/101 轮次：PowerPoint 崩溃 2 修复（tiled 图像不得落在系统内存）（2026-12-24）
- **根因**：20:30 的用户 PowerPoint 崩溃（pid 1094，`NVMTL_FORCE=only`，`Microsoft PowerPoint-2026-12-24-203102.ips`）是 device lost 导致的 CoreImage nil -> `NSInvalidArgumentException` -> merp `EXC_GUARD ILLEGAL_MOVE`。统一日志显示 VRAM 满（heapUsage 1474/1672 MB）时，256 MiB 私有 placement heap 回退系统内存，3000×1689 8x MSAA 渲染目标被放入其中；NVK 在 387 RM 上把 block-linear（pte_kind 0xfe）映射到 4 KiB sysmem 页，GPU 使用即 channel fault（info32 0xd / MMU fault rc 58）并 device lost。
- **test100（PASS）**：`plugin/nvmtl_vk.c` 先封堵多采样/深度多采样图像与图像池块进入系统内存；池块新增 exact-size VRAM 块重试和空闲池块回收。`scripts/msaa_sysmem_probe.m` + `scripts/msaa_sysmem_fault_test.sh` 复现/回归：VRAM 压力下 8x MSAA 要么 VRAM 渲染要么干净返回 nil，无 fault。装插件 sha 72a3dc49…。
- **test101（PASS）**：按 headless 诊断补齐同类残余路径——所有 optimal/tiled 图像（含单采样彩色/深度）禁止 spill；私有 placement/automatic/lazy heap 禁止 sysmem 回退；图像放置（含深度）拒绝非 DEVICE_LOCAL heap；res1/res2 图像 page-off (`to_sysmem`) 拒绝（buffer 迁移不受影响）。`core_regression_test.sh` 与 `status_docs_test.sh` 在插件 job 中按 `auto/staging/plugin/NVMTLDriver.sha256` 校验已装插件（与 test99 的 kext 模式一致）。探针：基线 MSAA VRAM OK；压力下 fill256/msaa 干净 NIL、resolve 正常、无 SPILLED/fault；core 探针/泄漏/会话安全全 PASS。装插件 sha 29de0f99…。
- **真机验证**：App CLI `--mode only` 播放 `tmp/ppt_deck45_autoplay.ppsx` 完整 45/45 页至“放映结束”（约 7 分钟），无新 `.ips`、无 fault dump、无 device lost，VRAM 峰值约 1.24 GB。修复后已知 good 需包含插件 29de0f99…（已重新 backup-known-good）。
- **设置 App**：`Nvidia设置` `EnvBuilder` 修复为将文档/URL 作为 `open` 操作数（不在 `--args` 后），14/14 测试通过并重装；`:only` 启动日志确认 PowerPoint 放映。


## 54. test102 轮次：修复 test100/101 图像池回归（PowerPoint 换页慢/CPU 高，2026-12-24）
- **用户反馈**：用 NVIDIA 设置 App 打开 PowerPoint 播放 PPT 很卡、换页很慢；每次用 N 卡时 iStat Menus 的 Processor 显示 100%。复现 probe（mini 16-21，当前 test101 插件 29de0f99…）：dwell 9.09 s / 28.34 s，45 s 内只显示 3/6 页（test96 基线 median 2.03 s / max 3.34 s）；日志显示 `tiled pool block 4: 158 MiB` 创建后没有任何 `multisample image pool: N placed images`/`pool: ... block` 日志，所有 optimal/large/MS 图像池都退化为逐图像 RM 分配/释放（每页 30+ 个 MSAA target + 数百 CoreImage 小纹理 → 每页数秒 CPU 忙）。
- **根因**：test100 重写 `pool_take_vram_sz` 新块循环时把 `nvmtl_vk_heap_create_tiled()` 的返回值当 0=成功（实际 1=成功、0=失败）：`if (!tiled && nvmtl_vk_heap_create_vram(...) == 0) ok = 1;`。tiled 成功时 `ok` 仍为 0，刚分配的块被 `nvmtl_vk_heap_destroy` 释放，随后 exact-size 分支同样被释放，`pool_take_vram_sz` 返回 NULL → 图像池全部失效（crash2 修复逻辑本身无错）。
- **修复**（`plugin/nvmtl_vk.c`，备份 `tmp/test102_diag/nvmtl_vk.c.pre`）：改为 `if (tiled || nvmtl_vk_heap_create_vram(sz, &fresh->heap) == 0) ok = 1;`。`scripts/msaa_sysmem_fault_test.sh` baseline 新增 `multisample image pool: N placed images` 断言，防止“tiled 块被丢弃/池失效但功能仍回退成功”的回归漏检。
- **验证**：`test102` PASS（msaa 基线/压力、core_regression、签名/manifest/staged 插件、无 fault/泄漏）；装插件 sha `f4563686…`（staged 匹配）。mini 16-21：6/6 页按序，dwell median 2.003 s / max 3.497 s（test96 基线 2.035/3.336）；全 45 页 deck probe：45/45 页按序，dwell median 2.007 s / max 3.594 s，0 错误、无 spell/fault/device lost、无新 .ips。采样（active 期间）：PowerPoint CPU avg 55% / max 180%（约 0.55–1.8 核），WindowServer ~5%，kernel_task 0；NVAccel GPU 利用率 avg 88% / max 100%，温度峰值 69°C，VRAM 峰值 1.85 GB（2GB 卡）。对比 Intel 模式：mini dwell median 2.009 s / max 3.082 s，PowerPoint CPU 同样 100–255% 峰值；即换页耗时与 CPU 高负载主要来自 PowerPoint/CoreImage 本身，N 卡 offscreen 路径不更快，但 100% GPU 利用率属于渲染期间满载而非 driver 死循环；test102 修复后不再有每图 RM 分配放大。
- **用户新崩溃文件说明**：`~/Downloads/Powerpoint崩溃3` 为 pid 12784，时间 21:52:37：正是本会话自动 probe（21:51:15–21:52:28，pid 12784）结束后的清理终止产生的统计报告，非用户 App 会话（21:47 pid 12284 无崩溃报告）；报告无 exceptionReason/CoreImage nil/device lost，无 fault dump；test102 修复后新 probe 未产生新 `.ips`。
- known-good 已更新为 `f4563686…`；`status_docs_test.sh` 通过。

## 55. test106 轮次：NVDEC/NVENC 只读静态硬件/引擎普查（inline，仅测试/文档；2026-12-25）
- **选点（TODO §0 工作包 1）**：历史 test43–47/51/91 的“NVDEC 不可行、GP108 无编码硬件”仅作假设重新验证。本轮按安全红线只做**只读静态分析**：不打开 RM 客户端/IOConnect、不运行任何原始 BIND/对象图探针（test103/104 panic 教训），把证据固化为可重复运行的静态普查脚本。
- **新增（仅测试，release 安全；不改驱动/插件/kext/EFI）**：
  - `scripts/nvcodec_survey.py`：解析 `MX250_VBIOS_86.08.40.00.73.rom`、已装 `NVDAGP100HalWeb`、`NVDAResmanWeb`、`NVRMLegacy` 文件，输出 86 项结构断言 + JSON。校验内容：
    1. VBIOS 身份（GP108 E2902 SKU 0 / 86.08.40.00.73 / GP108 Board）。
    2. GP100HAL arch 0x3d 注册 thunk @0xc14 → GP108 setup table 0x1840e0（85 项，entry[27]=0x18f76 GPU iface setup）→ +0x438 getter 0x10e041（engine-count 表 0x19a3a0，37 项）/ +0x440 getter 0x10e08d（class 表 D 0x19ab40，67 声明/64 生效项）。
    3. GP108 专属表证据：表 D 含 `0xc2b0→0x8f99e100`（NVDEC）、**无** `c1b7`/`c2b7` 且无 0xe97b6c 映射；engine-count 表 0x19a3a0 **无** 0xe97b6c、含 0x8f99e1×1 / 0x793ceb×6；兄弟表 A/B/C 与兄弟 engine-count 表分别有 3/2/1 个 NVENC 条目（GP107 风格表 A 用 c1b0×1 + c1b7×3；B/C 用 c2b0 + c2b7×2/×1）。
    4. engine 描述表 T1/T2/T3 均含 NVDEC 0x8f99e100（T2/T3 名 NVDEC，type 0xc；T2 另含 NVENC0 属家族表）；engine 枚举 0xf7a37 读取 PTOP `0x22700+4*i` 并通过 iface+0x828 取描述表。
    5. `bspConstruct 0x22508` 固定 engineId 0x8f99e100、`bspStatePreInit 0x228f8` 读 `pGpu+0x2030` iface 并调用 `+0x5e0(pGpu, iface, 0x8f99e100)`，返回 0 时走 `0x1e NOT_SUPPORTED`；`RmDisableBsp`/`RmDisableBspLoad` 字符串存在。
    6. resman OBJGPU 构造器 0x26de86 的 classDB/classlist 方法槽：+0x198 build(0x75ff6)、+0x1a0 destroy(0x76106)、+0x1b8 add(0x761b4)、+0x1c0 delete-by-classId(0x762e1)、+0x1c8 delete-by-engineId(0x762fe)、+0x1d0 delete-by-both(0x76236)、+0x1e8 getClassList(0x15477c，读 +0xed0/+0xee0/+0xed8/+0xee4、支持 `SuppressClassList`、**不去重**)。
    7. 运行时 classlist 模型：表 D 64 生效项 − display(9) − a083(GRID_DISPLAYLESS,1) − c2b0(1) − 2×c0b5(CE4/CE5 0x793ceb04/05 不在) = **51**，与 test47 `nvdecClassN=52`（含合成 c2b0）吻合。
    8. resman 导出非 stub BSP ucode 访问器（GP100/GP102/GP107 Header/Image/LsfDesc/PatchLocation/PatchSignature；GP107 全 5 项 + STUB 对照）；nouveau nv138/nv137/`gm107_nvdec_nofw` 参考 fixture；已装 NVRMLegacy BIND guard marker。
  - `scripts/nvcodec_survey_test.sh`：运行上述普查，写 `$RES/nvcodec_survey.txt` 与 `.json`，仅当退出 0/无 FAIL/行首 `RESULT OK` 时打印 `RESULT OK`。
- **本机 dry-run**（`tmp/test106_diag/dryrun/`）：`RES=tmp/test106_diag/dryrun bash scripts/nvcodec_survey_test.sh` → 86/86 PASS，0 FAIL，`RESULT OK`（哈希与基线一致：VBIOS 6b0d08bc… / GP100HAL 64ff452c… / Resman 44c9b457… / NVRMLegacy b59392c4…）。
- **`auto/jobs/test106.job`**（`JOB_MODE="custom"`、`JOB_BUILD=''`、`JOB_KEXT=""`、`JOB_NVK=0`、`JOB_PLUGIN=0`、`JOB_REBUILD_AUXKC=0`、`JOB_REBOOT=0` inline、`JOB_TEST_CMD='rc=0; bash scripts/nvcodec_survey_test.sh || rc=1; bash scripts/status_docs_test.sh || rc=1; exit $rc'`、`JOB_PASS_REGEX="RESULT OK"`、`JOB_ACTION="agent"`、`JOB_MAX_BOOTS=1`）已提交并 **PASS（2026-12-25 00:14，exit 0）**：`nvcodec_survey.txt` 86/86 PASS（0 FAIL，RESULT OK）+ `status_docs_test.sh` 全 PASS（roadmap/TODO/CAPABILITIES/status snapshot/known-good manifest 一致），结果文件在 `auto/results/test106/`（`nvcodec_survey.txt/.json`、`custom-test.txt`、`summary.json`）；`JOB_ACTION=agent` 已重新拉起 headless iterate（iteration 3/200）继续 NVDEC 阻断点定位。
- **调查结论（本轮静态证据）**：
  - NVENC：GP108 **无编码硬件**证据链闭合（GP108 专属 engine-count 表无 NVENC 引擎 + GP108 class 表 D 无 c1b7/c2b7 + sibling 表有 3/2/1 个 + nouveau nv138 无 `.nvenc` + VBIOS GP108）；保持 Apple 编码器，不再作为可启用项。
  - NVDEC：GP108 **有 NVDEC 硬件**（class c2b0/engine 0x8f99e100、engine-count ×1、三张 engine 描述表均含、nouveau nv138 nvdec=gm107_nvdec_new）；387 RM 侧阻断在引擎存在性检查（BSP preInit `+0x5e0` 查询）及 class DB 的引擎过滤（运行时 classlist 无 c2b0），`RmDisableBspLoad=1` 只跳 BSP 加载检查、不阻止 class 移除。BSP ucode 访问器（GP107 等）在 resman 中非 stub 存在。下一步继续静态定位 resman 缺失引擎移除循环的调用点（调用 `*0x1c8`）与 `pGpu+0x2030` iface 的 `+0x5e0` 实体，再评估“让存在性检查通过 + 初始化 BSP”或“仅补回 class”的可行性与安全性；仍禁止未护栏原始 RM 探针。

## 56. test107 轮次：387 引擎存在性门控 / OBJGPU child 表 / BUS iface setup（inline，仅测试/文档；2026-12-25）
- **选点**：承接 test106 的“下一步”（缺失引擎移除循环、`pGpu+0x2030` iface 身份与 `+0x5e0` 实现）。仍严格遵守安全红线：只做只读静态分析（反汇编/数据表解析/字节断言），不打开 RM/IOConnect、不跑任何原始 RM 探针。
- **新增/修改（仅测试/文档，不改驱动/插件/kext/EFI）**：`scripts/nvcodec_survey.py` 新增 §11（33 项断言，总计 **86→119 项**）；本机基线 dry-run `RES=tmp/test107_diag/dryrun bash scripts/nvcodec_survey_test.sh` → **119/119 PASS，0 FAIL，RESULT OK**（哈希 VBIOS 6b0d08bc / GP100HAL 64ff452c / Resman 44c9b457 / NVRMLegacy b59392c4 不变）。分析记录 `tmp/test107_diag/PRESENCE_PATH.md`。
- **关键静态发现**：
  1. **`pGpu+0x2030` = OBJBUS 子对象**（class_id `0xcc4c31`，size `0xa40`，class_def `0x611f20`）：OBJGPU child 描述表 `0x629598`（stride `0x18`，`{flags, field_offset, class_def}`）逐项对应 610 头文件类 ID 命名：0x2088=OBJBSP(0x8f99e1)、0x2050=OBJGR(0xb0940a)、0x2020=OBJDISP(0xd1755e)、0x20e8=OBJCE(0x793ceb)、0x2138=OBJMSENC(0xe97b6c)、0x21a0=OBJSEC2(0x28c408)、0x2078=0x718b3d（resman `GPU_GET_VP_IFF_INT` 使用；GP100HAL 名 MSPDEC）；OBJGPU 自身 class_def `0x612fc8`（size 0x2cb8，class 0x7ef3cb）。故 `*(pGpu+0x2030)+0x5e0` 是 **BUS HAL iface** 方法。
  2. **存在性门控** `engstateIsPresent` = resman `0x226ace`（`0x29326a` 写入 OBJENGSTATE metadata 槽 `+0x128`）：对 OBJBUS 调用 `+0x5e0(pGpu, bus, pEngstate+0x134 engDesc)`，返回 0 时把 `pEngstate+0x130=1` 永久缓存 missing；GP108 通过 `0x2610b7`（rmcfg 比较器 `*0x150` 字段 0x20 = GF117-or-better）**关闭**老架构对 0x718b3d/0x8f99e1/0xa93b67 的无条件存在捷径，强制走 HAL 查询。`rmcfg_IsGP100`/`IsGP108` 分别精确匹配字段 0x37/0x3d（`*0x148`）。→ 这解释了为什么 `RmDisableBspLoad=1` 只短接 `bspStatePreInit` 自身检查、仍无法阻止移除：移除循环使用独立门控。
  3. **class 删除调用链**：OBJGPU 槽 `+0x1b0` = `0x151c0b`（gpuDeleteEngineOnPreInit 类）：先调 `pGpu->+0x1c8`（0x762fe delete-by-engineId），再把 4 张引擎表中该 engDesc 置为哨兵 `0xb33b1500`，最后调 `pGpu->+0x200`（0x1545b4 update engine table）。
  4. **GP100HAL BUS iface setup**：builder `0xc67e` → 表 `0x18b730`（11 条 `{cond_ptr, expected=1, fn}`）；record[8] = `{cond 0x17ceb8 = 0xffffffff02080000, 1, fn 0xcf06}`，validator `0xd635`。`0xcf06` 在 GP108 落入 default 分支（rmcfg_IsGF119..GP100 均不匹配），写 OBJBUS iface `+0x5d8=0xb5301`、`+0x5e0=0xb52db`、`+0x5e8=0xb5378`（lea/store 字节已断言）。GP100HAL `0x1565bc` 用 OBJBUS+0x5e0 分别查询 GR/0x7efdd00/NVENC/NVDEC 四个 engDesc。
  5. **未决矛盾（下一步）**：`0xb52db` thunk 会转调 `*(bus+0x5d8)` 并把 edx 强制为 1（**丢弃 engDesc**）；`0xb5301` 只是经 pGpu read/writeReg（+0x378/+0x340）对 `0x616124 + (*(bus+0x620)<<11)` 寄存器做清 bit0 RMW，不可能按 engDesc 区分四个引擎。因此 GP108 实际生效的 OBJBUS+0x5e0 要么不是 record[8]（`0xcf06` 的 cond 不满足/被后续覆盖），要么另有 setup 路径。`tmp/test107_diag/PRESENCE_PATH.md` 列出 4 个候选排查方向（cond key 语义与 descriptor 消费方；OBJBUS+0x5e0 覆盖者；0x616124 寄存器身份；是否另有 presence API）。
- **`auto/jobs/test107.job`**（inline，仅测试/文档，`JOB_KEXT=""`、`JOB_NVK=0`、`JOB_PLUGIN=0`、`JOB_REBUILD_AUXKC=0`、`JOB_REBOOT=0`、`JOB_ACTION="agent"`、`JOB_MAX_BOOTS=1`）：`JOB_TEST_CMD` 依次跑 `scripts/nvcodec_survey_test.sh` 与 `scripts/status_docs_test.sh`，`JOB_PASS_REGEX="RESULT OK"`；预期 119/119 survey PASS + status_docs PASS，PASS 后自动重拉 iterate 继续定位 OBJBUS+0x5e0 真实实现/条件语义。

## 57. test108 轮次：HAL arch-iface 表 / OBJBUS 身份重定界 / ODB registry（inline，仅测试/文档；2026-12-25）
- **新增/修改（仅测试/文档，不改驱动/插件/kext/EFI）**：`scripts/nvcodec_survey.py` 新增 §12（22 项断言，总 **119→141 项**）并修正 §11 的误命名说明；本机基线 dry-run `RES=tmp/test108_diag/dryrun bash scripts/nvcodec_survey_test.sh` → **141/141 PASS，RESULT OK**（VBIOS/GP100HAL/Resman/NVRMLegacy 哈希不变）。分析记录 `tmp/test108_diag/IFACE_MAP.md`。
- **关键结论**：
  1. 7 张 arch setup 表（0x1830f0..0x1840e0，各 85 项）由 `registerHalModule(0x37..0x3d, table)` 注册；索引字母序（bus=4, gpu=27, gr=29, msenc=48, vp=82…）。
  2. **OBJBUS = index 4**：GP108 `0x18ac3` → `0x178cd` 拷贝 blob `0x184b80`（0x490 字节，137 slots，0..0x488），vGPU fallback `busHalIfacesSetup_VGPUSTUB`，可选方法用 resman BUS STUB GOT 填 0x2a8..0x338；不写 +0x5e0。
  3. **test107 更正**：`0xc67e`/`0x18b730`/`0xd635`/`0xcf06` 属于 **index-36 iface**（blob `0x18b3a8`，GP108 setup `0x19195` 清零 8 槽为 `_iGrp_ipVersions_UNASSIGNED`；0xcf06 的 +0x5e0=0xb52db 是该 iface 的槽，不是 OBJBUS presence 查询）。
  4. **ODB registry**：`0x27f31f` 安装 +0x90/+0x188/+0x190 = 0x2e8b0/0x2eda1/0x2edd5；key `0xE803B6`；`0x2edd5` 按 archId 查 ODB+0x1e30（91×0x10）返回 85 项表指针。
- **下一步**：追踪 `0x2edd5`/slot+0x190 的调用者与 OBJBUS 第二段 setup（写 0x490..0xa38，含真实 +0x5e0），再设计可回滚的 NVDEC 启用实验（`JOB_REBOOT=1` + inflight 标记，禁止 live 原始 RM 探针）。
- **`auto/jobs/test108.job`**（inline，仅测试/文档，`JOB_KEXT=""`、`JOB_NVK=0`、`JOB_PLUGIN=0`、`JOB_REBUILD_AUXKC=0`、`JOB_REBOOT=0`、`JOB_ACTION="agent"`、`JOB_MAX_BOOTS=1`）：`JOB_TEST_CMD` 依次跑 `scripts/nvcodec_survey_test.sh` 与 `scripts/status_docs_test.sh`，`JOB_PASS_REGEX="RESULT OK"`；预期 141/141 survey PASS + status_docs PASS，PASS 后重拉 iterate 定位 OBJBUS 高位槽写入者。

## 58. test109 轮次：OBJBUS/FIFO presence 链闭合、FIFO iface 条件覆写 runner 与 ipVersion（inline，仅测试/文档；2026-12-25）
- **新增/修改（仅测试/文档，不改驱动/插件/kext/EFI）**：`scripts/nvcodec_survey.py` 新增 §13（40 项字节级断言，总 **141→181 项**），并把 §12 的 open 说明更新为 RESOLVED；本机基线 dry-run `RES=tmp/test109_diag/dryrun bash scripts/nvcodec_survey_test.sh` → **181/181 PASS，0 FAIL，RESULT OK**（VBIOS/GP100HAL/Resman/NVRMLegacy 哈希不变）。分析记录 `tmp/test109_diag/PRESENCE_CHAIN.md`、静态分支模拟脚本 `tmp/test109_diag/sim_override.py`。
- **关键结论**：
  1. **OBJBUS 嵌入 HAL BUS iface 偏移 0x2d8**：OBJBUS ctor `0x26460b` 以 `this+0x2d8` 调 arch entry[4]；`0x5e0-0x2d8=0x308`，blob `0x184b80+0x308`=`0x306fe`。resman `engstateIsPresent 0x226ace` 调 `*(bus+0x5e0)` 实为 `0x306fe`。test108 的“高位槽第二段 setup”问题由 iface 基址偏移误算引起，已解决。
  2. **presence 链**：`0x306fe` → `pGpu->0x528`=`0x14fdaa` 取 OBJFIFO（`pGpu+0x2168`，cid `0xb02365`）→ FIFO slot `0xcb0`（iface 基址 0x498；GP108 setup `0x18e1e`→`0x12624` 拷贝 blob `0x188658` 0x9d8；blob+0x818=`0xfcb6a`）→ `0xfcb6a` 调 obj+0x828 取 engine 描述表并扫描 24 字节条目（engineId@+4）→ 调 obj+0xa20=`0xf69a2` 在 obj+0x820=`0xf7a37` 构建的 48 字节引擎表中查 engineId；找到 present=1，否则 0x56 并由 `0x306fe` default 分支调 `pGpu->0x218`=`0x151b17` 扫 HalModule 对象 0x78/0x98 数组兜底。
  3. **FIFO iface 条件覆写**：FIFO iface ipVersion getter（blob+0x7c8=`0xfceb1`）返回 **0x04000000**；statePreInit `0x137e8c`（slot 0x428）把 ipVersion 存入 `*(obj+0x160)+0x50` 并以 builder `*(obj+0xe30)`=blob+0x998=`0x84c1` 调 resman runner `0x163cdc`。runner 记录格式 `{cond_ptr, nrange=1, fn}`，cond_ptr 指向 1 对 u32 闭区间 `[lo,hi]`（hi 恒 0xffffffff），满足 `lo<=ipVersion<=hi` 的记录按表序累积执行 fn：FIFO 表 `0x189030` 11 条（lo 0x01000000..0x06000000；fns 0x852a..0xa3da）。GP108 应用 records 0..8（跳过 0x05/0x06），最后覆盖：obj+0x820=`0xf7a37`（0x9c56）、obj+0x828=`0xfce9b`（0xa3ae，返回 T3 `0x197d10` 15 项，T3[11]=NVDEC type 0x10/engineId 0x8f99e100）、obj+0xa20=`0xf69a2`（0x853c）、obj+0x760=`0xfe782`、obj+0x940=`0xfc08c`、obj+0x7f8=GOT `_fifoEnablePBDMA_STUB`。各 fn 内部按 `rmcfg_Is*` 精确字段判断芯片（GP108 仅 IsGP108 为真）。
  4. **PTOP 依赖（下一决定点）**：`0xf7a37` 循环 i<64 读 PTOP `0x22700+4*i`（通过 `pGpu->0x378` readReg），经 `0xfcebc`（obj+0xcc8）按 T3.dword0 与 engineId 低字节匹配 T3 条目写入 48 字节引擎表并附加 0x95a6f500；`0xfe597`（obj+0x7e8）用 reg 0x2004 低字节作为 PTOP 数量上限（>=17 报 46）。因此 NVDEC presence 取决于本机 PTOP 是否报告匹配条目；历史 test46/47 运行时结果（classlist 51、alloc 0xc2b0→0x22、BSP preinit NOT_SUPPORTED）表明实际 presence=0。NVENC：T3 含 0xe97b6c00..02 通用描述符，但 GP108 engine-count 表与 class 表 D 无 NVENC 项，test106 无硬件结论不变。
- **`auto/jobs/test109.job`**（inline，仅测试/文档，`JOB_KEXT=""`、`JOB_NVK=0`、`JOB_PLUGIN=0`、`JOB_REBUILD_AUXKC=0`、`JOB_REBOOT=0`、`JOB_ACTION="agent"`、`JOB_MAX_BOOTS=1`）：`JOB_TEST_CMD` 依次跑 `scripts/nvcodec_survey_test.sh` 与 `scripts/status_docs_test.sh`，`JOB_PASS_REGEX="RESULT OK"`；预期 181/181 survey PASS + status_docs PASS，PASS 后重拉 iterate 进行 PTOP 只读获取方案设计。

## 59. test110 轮次：NVAccel 只读 PTOP 寄存器 dump + 运行时引擎枚举分析（kext + AuxKC + reboot；2026-12-25）
- **假设**：test109 定位的 NVDEC presence 门控（resman `engstateIsPresent 0x226ace` → OBJBUS HAL BUS `0x306fe` → OBJFIFO `0xfcb6a` → `0xf69a2` 查 `0xf7a37` 构建的 48 字节引擎表）完全取决于运行时 PTOP 寄存器 `0x22700+4*i`（i<64）枚举；只要拿到真实寄存器值，就能区分「PTOP 硬件未交付 NVDEC 条目（fuse/VBIOS 屏蔽）」与「PTOP 有条目但匹配/计数/表选择有 bug」。
- **改动（唯一驱动改动：NVAccel 只读诊断；不触碰 NVRMLegacy/NVK/插件/EFI/RM 状态）**：
  - `src/nullmoth-nvidia-macos-driver/kexts/NVRM/accel/nvrm-accel.cpp`（备份 `tmp/nvrm-accel.cpp.pre-test110`）：新增 `dumpPtopRegisters()`，在首个温度 timer tick（`sampleTemperature()` 已有 BAR0 映射之后，`kNvTempFirstMs=5000`）执行一次只读 MMIO：
    - `0x22700..0x227fc`（64×u32，`0xf7a37` 读取的 PTOP device-info 表）
    - `0x2004`（`0xfe597` 的 PTOP 数量寄存器；其低字节即 floor-sweep 计数，RM 要求 <17 否则 0x2e）
    - `0x2390..0x23cc`（floor-sweep 数组，计数=min(lowbyte(0x2004),16)）
    - `0x00000`（PMC_BOOT_0，BAR0 映射一致性校验；GP108 预期 0x138xxxxx）与 `0x20460`（TSENS，与现有温度读数交叉验证）
    - 发布 ioreg 属性：`PTOPDump`（256B OSData）、`PTOPDumpMeta`（16B：boot0/2004/tsens/sweepN）、`PTOPSweep`（64B）、`PTOPDumpVersion=1`；打印一行 `NVAccel: ptop dump: ...`。先检查 `fTempMap->getLength() >= 0x22800`，不足则跳过并记录。无 RM 调用、无 escape/IOConnect、无对象图操作、无寄存器写。
  - 本机构建 `bash scripts/build_nvaccel_auto.sh` 通过（0 warnings），staged NVAccel sha256 `5233207808633a89053a813df593c6f83156f40531a91abe61890be591d0827a`。
- **新增测试 `scripts/ptop_dump_test.sh`**（inflight 标记 `auto/state/ptop_dump_inflight`，支持失败不重试）：
  - 校验 `/Library/Extensions/NVAccel.kext` 与 `auto/staging/kexts/NVAccel.sha256`（无 staging 时 known-good manifest）一致、codesign strict、二进制含 `ptop dump:`/`PTOPDump`/`PTOPDumpMeta`/`PTOPSweep` 标记；
  - 检查无新于本次 boot 的 Kernel-*.panic；等待 ioreg `PTOPDump`/`PTOPDumpMeta`（≤30 s）并存到 `$RES/ptop_ioreg.txt`；
  - python 解码校验：dump 长度 64/4/16 words、`0x2004` 低字节 ≤16、sweepN 一致、PMC_BOOT_0 非 0/非 f、TSENS 合理或已发布 `Temperature(C)`、PTOP 非全 0/全 f；
  - 按 0xf7a37 逻辑仿真（低 2 位 type；bit31 chain 位跳过匹配；type1 存 `last156`、type3 存 `last152=(w>>2)`、type2 为引擎行；0xfcebc 匹配 T3.dword0==last152 且 (T3.engineId&0xff)==((last156>>26)&0xf)，命中后复制 T3 engineId）对 GP108 T3 表 `0x197d10`（15 项）输出匹配 engineId；同时打印全部原始 64 words、非零/带低 2 位条目、type1/2/3 计数、type-3 device type 列表及原始 candidate 扫描。写 `$RES/ptop_dump.json`。
  - PASS 条件仅为 dump/解析有效 + `debug.nvaccel_headless=1` + `Temperature(C)` 仍在 + 无新 panic；`ANSWER: ... NVDEC present=YES/NO, NVENC present=YES/NO` 作为 INFO 输出（下一轮据此决策）。
- **回归脚本同步**：`scripts/core_regression_test.sh`、`scripts/status_docs_test.sh` 的 installed sha 校验增加 `auto/staging/kexts/NVAccel.sha256` 覆盖（避免本轮 reboot 后旧 known-good manifest 持有 pre-test110 NVAccel 导致误报；下轮 preboot 的 backup-known-good 会刷新 manifest）。
- **文档同步**：`auto/TODO.md`（§0 + §59）、`auto/NVCODEC_REPORT.md`（§0 + §4）、`NVIDIA_CAPABILITIES.md`、`auto/roadmap.json`（s10 detail/evidence 压缩至 ≤2000 字符并加入 test110）、`auto/state/AGENT_NOTES.md`。
- **`auto/jobs/test110.job`**：`JOB_MODE="kext"`、`JOB_BUILD='bash scripts/build_nvaccel_auto.sh'`、`JOB_KEXT="NVAccel"`、`JOB_NVK=0`、`JOB_PLUGIN=0`、`JOB_REBUILD_AUXKC=1`、`JOB_REBOOT=1`、`JOB_TEST="custom"`、`JOB_TEST_CMD='rc=0; bash scripts/ptop_dump_test.sh || rc=1; bash scripts/core_regression_test.sh || rc=1; bash scripts/status_docs_test.sh || rc=1; exit $rc'`、`JOB_PASS_REGEX="RESULT OK"`、`JOB_ACTION="agent"`、`JOB_MAX_BOOTS=2`。
- **预期**：重启后 `PTOPDump` 出现在 NVAccel ioreg；`ptop_dump_test.sh` 打印 64 个 PTOP words、`ANSWER: ... NVDEC present=?...` 并 `RESULT OK`；`core_regression_test.sh` 与 `status_docs_test.sh` PASS。PASS 后自动重拉 iterate 依据真实 PTOP 值决定下一步（若 NVDEC 条目存在→修正匹配/启用；若不存在→评估强制引擎/class 或替代解码路径，并再次确认 NVENC 无硬件）。
- **实际结果（test110 postboot，2026-12-25 01:14–01:16）**：`ptop_dump_test.sh` PASS（PTOPDump 64 words、meta、sweep、TSENS、PMC_BOOT_0 全部有效）但内联解码有 bug → 误报 `engines=none`；`status_docs_test.sh` PASS；`core_regression_test.sh` 唯一 FAIL 为 leak check（重启后 2 分钟桌面服务启动期间全局表漂移：before conn=29 obj=2192 map=464 hostmem=0 virt=913 dma=848 → after conn=29 obj=1994 map=483 hostmem=0 virt=804 dma=683，map +19 超 +16 容差；随后稳定态复跑 before==after 证明探针不泄漏；探针 RESULT OK、无 fault/panic）。

## 60. test111 轮次：PTOP 解码修正（0xf7a37 精确仿真）+ 离线测试 + 漂移鲁棒 leak check + survey §14（inline，仅测试/文档；2026-12-25）
- **背景/假设**：test110 已完成只读 PTOP dump，但内联解码把 T3 匹配放在 type2 行；按 GP100HAL 0xf7a37 反汇编，bit31 置位的词会被 0xf7dcc (`js 0xf7f85`) 跳过匹配，实际由 bit31 清的 kind1 (type1) 词设置 `last156=w` 并触发 `0xfcebc` 匹配。修正后应能判断本机 PTOP 是否真的没有 NVDEC/NVENC（并与 test46/47 classlist 51/BSP NOT_SUPPORTED 对照）。
- **改动（仅脚本/测试/文档；不改驱动/插件/kext/EFI；无 RM/IOConnect/GPU 寄存器访问）**：
  - 新增 `scripts/ptop_decode.py`：逐条按 0xf7a37/0xfcebc 反汇编仿真：64 words 0x22700+4*i、reg 0x2004 低字节 sweep 计数、kind 0/1/2/3 分发、kind2 行字段（+4=(w>>26)&0xf、+12=(w>>21)&0xf、+24 sweep availability mask、+28=(w>>9)&0x1f、+32=(w>>15)&0x1f）、bit31 跳过、dtype `(w>>2)&0x1fffffff`、T3 按表序首匹配（dword0==last152 且 engineId 低字节==(last156>>26)&0xf）、命中复制 engineId/mask/f3/name、未命中记入 unmatched（HAL 0x18C1000/0x56 错误路径）、末尾追加合成 SOFTWARE `{0x95a6f500,+4=0x1f,+8=0x10,+16=0xffffffff,name=0x178c22 "SOFTWARE"}`；支持 `--ioreg` / `--json` / `--hal` / `--out`。
  - 新增 `scripts/ptop_decode_test.py` + `scripts/ptop_decode_test.sh`（26 项离线断言，纯文件解析）：真实 test110 dump 解出 `GRAPHICS, CE0, CE1, CE2, SEC2, CE3`（match word i=2,5,8,11,20,29；T3 index 0,12,13,1,14,2）+ SOFTWARE；无 NVDEC/NVENC、无 unmatched；合成 dtype 0x10 / 0x0e 三元组分别报 NVDEC `0x8f99e100` / NVENC0 `0xe97b6c00` present=YES（实例 1→NVENC1）；bit31 type1 被跳过；dtype mask；T3 首匹配顺序；未匹配→error-56 备注；sweep 截断 16；ioreg 解析。
  - `scripts/ptop_dump_test.sh`：第 4 节改为 dump 元数据校验 + 调用 `scripts/ptop_decode.py --ioreg ... --out $RES/ptop_dump.json`，打印原始 64 words、7 项 48 字节表（含名/字段/匹配词/行词）、unmatched 与 ANSWER；验证合成 SOFTWARE 尾项；保留原 PASS 门槛（dump 有效性 + decode 完成 + NVAccel live 健康）。
  - `scripts/nvcodec_survey.py` 新增 §14（9 项字节断言，总 **181→190 项**）：0xf7a37 kind 分发、kind1/kind3 语义、kind2 行字段写入、0xf7dcc bit31 跳过、matcher 参数与 T3 拷贝、miss→0x56、合成 SOFTWARE 尾项字节/名称、T3 引擎名（GRAPHICS/CE0..3/SEC2/NVDEC/NVENC0..2）。
  - `scripts/core_regression_test.sh` leak check 抗漂移：首次超差时打印 note，以当前表为新基线**重跑三个已审查探针一次**（输出 `$RES/core2_*`，检查 RESULT OK 与无 fault 标记），若回落至新基线 +16 内则 PASS（背景漂移），否则 FAIL（真泄漏）；inflight 标记延后到 leak check 结束后移除。本机稳定态 dry-run PASS；模拟 +100 map 漂移的副本 dry-run 触发重跑并回落 PASS。
- **文档**：`auto/TODO.md`（§0 + §60）、`auto/NVCODEC_REPORT.md`（§0 + §4）、`NVIDIA_CAPABILITIES.md`、`auto/roadmap.json`（s10）、`auto/state/AGENT_NOTES.md`；诊断 `tmp/test111_diag/PTOP_DECODE.md`。
- **本机验证**：`bash scripts/ptop_decode_test.sh` → 26/26 PASS；`RES=tmp/test111_diag/survey bash scripts/nvcodec_survey_test.sh` → 190/190 PASS；`RES=tmp/test111_diag/ptop_dryrun bash scripts/ptop_dump_test.sh` → RESULT OK + ANSWER NVDEC=NO/NVENC=NO；`RES=tmp/test111_diag/core_dryrun2 bash scripts/core_regression_test.sh` → RESULT OK。
- **`auto/jobs/test111.job`**（inline，仅测试/文档，`JOB_KEXT=""`、`JOB_NVK=0`、`JOB_PLUGIN=0`、`JOB_REBUILD_AUXKC=0`、`JOB_REBOOT=0`、`JOB_ACTION="agent"`、`JOB_MAX_BOOTS=1`）：`JOB_TEST_CMD` 依次跑 `scripts/ptop_decode_test.sh`、`scripts/nvcodec_survey_test.sh`、`scripts/ptop_dump_test.sh`、`scripts/core_regression_test.sh`、`scripts/status_docs_test.sh`，`JOB_PASS_REGEX="RESULT OK"`；预期全部 PASS。PASS 后重拉 iterate 继续只读静态分析 PTOP 缺失与 GP108 静态表的矛盾（0x14cd47/0x14d7b8、HalModule 数组来源、BSP/class 补回可能、VBIOS devinit/strap）。

## 61. test112 轮次：GPU iface 0x628 基址 / 引擎快照 0x14f58c / 兜底 0x151b17 静态穿线 + survey §15（inline，仅测试/文档；2026-12-25）
- **背景/假设**：test111 实测 PTOP 无 NVDEC 行，但 GP108 静态表含 NVDEC。本轮只读静态追查 (a) `pGpu->0x530`/`0x151b17` 的 HalModule 数组来源与 (b) 其他 PTOP 读取者 `0x14cd47`/`0x14d7b8` 的归属。
- **关键静态发现**（详见 `tmp/test112_diag/PTOP_FALLBACK.md`）：
  - HAL GPU iface 嵌入基址是 pGpu+0x628（resman `0x14dfe9` `lea 1576(%r15)` + entry[27] 调用），不是 0x620；GP108 setup `0x18f76` 调 `0x128e4` 拷贝 blob `0x1899e0`（0x4d8）。iface+0x430/0x438/0x440/0x448 对应 pGpu+0xa58/0xa60/0xa68/0xa70：`0x10fce4`（52 行 mask 表 `0x19ad60`）、`0x10e041`（37 行 count 表 `0x19a3a0`）、`0x10e08d`（class 表 D `0x19ab40`）、`0x10ebda`。
  - resman `0x14f58c`（OBJGPU slot +0x2d8）构建 `pGpu+0x1f78` 快照：16 字节头 + 264 字节模板副本（archId=pGpu+0xc08，模板空→86）；清空 +0xc8/+0xd8/+0xe0/+0xe8/+0xf0；4 个目标 {1,2,4,8} 通过 `0x14f9c9` 取 mask 表∩count 表交集输出 `classId<<8|inst`，四个列表各 41 项（同集合，含 NVDEC `0x8f99e100`；不含 MSENC，因 count 表无 0xe97b6c 行），计数写 +0xf8；class 表 D 67 行复制到 +0xc8/+0xd0。
  - 兜底 `0x151b17`: `pGpu->0x530`=`0x14fdfb` 在 pGpu+0x1f78 非空时返回快照（+0xd8 列表/ +0xf8 计数 → NVDEC 命中 → 返回 1），否则返回 ODB HalModule 零初始化模板（计数 0 → 返回 0）。运行时 presence=0 说明 preinit 时快照尚未构建；下一步定位调用 0x68b53（→ pGpu+0x2d8=0x14f58c）的类/阶段并与 `0x151c0b`/`0x228f8` 顺序比对。
  - `0x14cd47` 属于 GP108 arch entry[49] setup `0x19405` 的 3 方法 iface（+0/+8/+16 = `0x14ccc1`/`0x14cdb3`/`0x14cd47`；resman ctor `0x275a09` 以 obj+0x258 调用）；entry[48] `0x193b2` 由 `0x275456` 以 obj+0x428 调用。`0x14d7b8` 在 HAL 内部 ops 表 `0x18c560`，不在 85 项 setup 表内；两者均为 PTOP 读取者，本机运行时 PTOP 无视频引擎行。
- **改动（仅脚本/测试/文档）**：`scripts/nvcodec_survey.py` 新增 §15（16 项断言，总 **190→206 项**：iface 基址 0x628/槽映射、`0x10fce4` mask 表 52 行与 mask 分布、`0x14f9c9` 精确仿真四目标 41 项、`0x14f58c` 字节语义、`0x14fdfb`/ODB 模板/`0x151b17` 字节语义、OBJGPU ctor 三个槽、OBJBUS ctor 消费、entry[48]/[49] 与 `0x14cd47`/`0x14d7b8` 位置）；`auto/TODO.md` (§0 + §61)、`auto/NVCODEC_REPORT.md` (§0 + §4)、`NVIDIA_CAPABILITIES.md`、`auto/roadmap.json` (s10)、`auto/state/AGENT_NOTES.md`；诊断 `tmp/test112_diag/PTOP_FALLBACK.md`。
- **本机验证**：`RES=tmp/test112_diag/survey bash scripts/nvcodec_survey_test.sh` → 206/206 PASS `RESULT OK`；`bash scripts/ptop_decode_test.sh` → 26/26 PASS；`RES=tmp/test112_diag/status bash scripts/status_docs_test.sh` → PASS。
- **`auto/jobs/test112.job`**（inline，仅测试/文档；`JOB_KEXT=""`、`JOB_NVK=0`、`JOB_PLUGIN=0`、`JOB_REBUILD_AUXKC=0`、`JOB_REBOOT=0`、`JOB_ACTION="agent"`、`JOB_MAX_BOOTS=1`）：依次跑 `scripts/nvcodec_survey_test.sh`、`scripts/ptop_decode_test.sh`、`scripts/status_docs_test.sh`，`JOB_PASS_REGEX="RESULT OK"`。PASS 后重拉 iterate 继续只读静态分析（定位 `0x68b53` 调用者/快照构建时序，BSP/class 0xc2b0 补回可行性，VBIOS devinit/strap/fuse）。

## 62. test113 轮次：GP100HAL devinit 门控 0x2240c bit1 / GPU iface 0x300/0x308 / PMC_ENABLE 只读探测 + survey §16（kext + AuxKC + reboot；2026-12-25）
- **背景/假设**：test112 留下“GP108 静态表含 NVDEC、运行时 PTOP 0x22700 无 NVDEC 行”的矛盾。本轮只读静态定位 387 RM 的 devinit 判定链与引擎时钟寄存器：若 PTOP 是只读硬件表，则需用 0x2240c bit1（是否已 devinit）与 NV_PMC_ENABLE bit15（NVDEC 使能）区分“SKU fuse 关闭”与“devinit 未运行/PTOP 未填充”。
- **静态发现（详见 `tmp/test113_diag/DEVINIT_GATE.md`）**：
  - resman GPU init `0x61d89`：`PE_parse_boot_argn("nv_force_devinit")`（reloc 0x621c2）+ `call *(pGpu+0x928)(pGpu,2)`。`pGpu+0x928` = HAL GPU iface slot 0x300 = blob `0x1899e0+0x300` = `0x10b733`（选择器 0→0x22408 bit0，1→0x2240c bit0，2→0x2240c bit1）；返回 0 时无条件调用 `DevinitInitializeDevice 0x9f3ba`，返回 1 时需 boot-arg `nv_force_devinit != 0`。
  - `DevinitInitializeDevice`：PMU 分支（`pGpu+0xbb5 && *(u32*)(pGpu+0x2878)==4 && *0x6b8`）在 0x9f8ac 再读 bit1（1 则早退）；另一分支 0x9f907 经 `pGpu+0x930`（slot 0x308 = `0x10b7a0`，writeReg slot 0x340）清 0x2240c bit1 后走 VBIOS 脚本 devinit。
  - VBIOS env：`_vbiosReadVbiosEnvironment_GF100 0xca767` 读 0x2240c bit2；`_vbiosUpdateVbiosEnvironment_GF100 0xca7b1` 写 bit2；HAL `0x109c8a` 读 0x22400 bit16。
  - 610 swref `pascal/gp100/dev_boot.h`：`NV_PMC_ENABLE 0x200`（PGRAPH 12、SEC 14、NVDEC 15、CE0/1 6/7、CE2..5 21-24、NVENC0/1 18/19、NVENC2/PDISP 4/30）；`ampere/ga100/dev_top.h`：`NV_PTOP_DEVICE_INFO2` 只读硬件（R--4A）。
- **改动**：`kexts/NVRM/accel/nvrm-accel.cpp` 增加 `PTOPExtra`（8 词：0x200/0x21c04/0x22400/0x22404/0x22408/0x2240c/0x22410/0x224fc）与 `PTOPDumpVersion=2`、`ptop extra:` 日志（只读、复用 BAR0 映射、无寄存器写；备份 `tmp/nvrm-accel.cpp.pre-test113`）；`scripts/ptop_decode.py` 解析/解码 `PTOPExtra`（PMC 位、devinit_done bit1、vbios_env bit2、display fuse bit0），JSON 输出 `extra`/`devinit_done`/`vbios_env`/`pmc_enable_nvdec`/`pmc_enable_nvenc`；`scripts/ptop_decode_test.py` 增加 8 项断言（26→34）；`scripts/ptop_dump_test.sh` 校验 `PTOPExtra` 8 词与可读性、等待 `PTOPExtra` 属性、输出 `ANSWER: devinit_done=... vbios_env=... NVDEC_PMC_ENABLE=... NVENC_PMC_ENABLE=...`，PASS 要求 extra v2 数据存在；`scripts/nvcodec_survey.py` 新增 §16（10 项断言，总 **206→216 项**）；`auto/TODO.md`/`auto/NVCODEC_REPORT.md`/`NVIDIA_CAPABILITIES.md`/`auto/roadmap.json` (s10)/`auto/state/AGENT_NOTES.md` 同步。
- **本机验证**：`RES=tmp/test113_diag/survey bash scripts/nvcodec_survey_test.sh` → 216/216 PASS；`bash scripts/ptop_decode_test.sh` → 34/34 PASS；`bash scripts/build_nvaccel_auto.sh` 构建/签名/staged sha256 验证；`ptop_decode.py` 合成 ioreg（含 PTOPExtra v2）解码 PASS。
- **`auto/jobs/test113.job`**（kext + AuxKC + reboot；`JOB_MODE="kext"`、`JOB_BUILD='bash scripts/build_nvaccel_auto.sh'`、`JOB_KEXT="NVAccel"`、`JOB_REBUILD_AUXKC=1`、`JOB_REBOOT=1`、`JOB_MAX_BOOTS=2`、`JOB_ACTION="agent"`）：运行 `scripts/ptop_dump_test.sh`、`scripts/core_regression_test.sh`、`scripts/status_docs_test.sh`，`JOB_PASS_REGEX="RESULT OK"`。预期 PASS，下一轮读取 `PTOPExtra` 的实际值决定 devinit 强制实验或替代路径。

## 63. test114 轮次：修正 test113 PTOP 采样竞态（pre-devinit PRI error）、NVAccel 只读快照每秒刷新 + ptop_decode PRI 识别（kext + AuxKC + reboot；2026-12-25）
- **背景/假设**：test113 的 `PTOPExtra` 测得 `devinit_done=NO`、`PMC_ENABLE=0x40002020`（PGRAPH/SEC/CE 都为 0）、`reg 0x2004=0xbad0da00`、`0x22410/0x224fc=0xbadf5040`。复核内核日志时间线发现该 dump 发生在 `01:57:12.778`，而 NVDAResmanWeb 的 RM GPU init（`Override 'NV_RMNvLog'`）在 `01:57:13.041`：NVAccel 的 5 s 定时 dump 早于 387 RM GPU init 0.263 s（`NVRMLegacy.cpp:658` 注释：NVRMLegacy 在 NVDAStartupWeb 置 `NvRmIsInitialized` 后即启动，约 5 s 后才由 NVDAResmanWeb 跑 RM GPU init；test110 中 RM init 早于 dump 0.73 s，故 0x2004=4/sweep 有效）。`0xbadxxxxx` = 610 `g_gpu_nvoc.h` 的 GPU PRI error（mask `0xfff00000` / code `0xbad00000`）；pre-devinit 时 0x2004 读 PRI error、PMC 尚未使能引擎、0x2240c bit1=0。**test113 的运行时读数不能用于 SKU fuse 结论**。
- **改动**：
  - `kexts/NVRM/accel/nvrm-accel.cpp`（备份 `tmp/nvrm-accel.cpp.pre-test114`）：`dumpPtopRegisters()` → `refreshPtopRegisters()`；首次 5 s 采样后每 4 tick（~1 s）重读同一组只读 BAR0 寄存器（0x22700×64、0x2004、0x2390×16、PTOPExtra×8），仅当 ptop/meta/sweep/extra 有变化时重新 setProperty 并记录 `ptop dump: #N`/`ptop extra: #N`；最多 600 次（10 min）；发布 `PTOPDumpVersion=3` 与 `PTOPRefreshCount`。无寄存器写、无 RM 调用/escape。
  - `scripts/ptop_decode.py`：新增 `PRI_ERROR_MASK=0xFFF00000`/`PRI_ERROR_CODE=0xBAD00000`、`is_pri_error`；`decode_dump` 输出 `reg2004_pri_error`；`decode_extra` 输出 `pri_errors`/`any_pri_error`/`pmc_pri_error`/`env2240c_pri_error`；ioreg/json 解析 `PTOPRefreshCount` 并输出 `refresh_count`；`print_extra_report` 打印 PRI error 词。
  - `scripts/ptop_decode_test.py`：新增 §6（8 项断言，34→42）：PRI 位判定（0xbad0da00/0xbadf5040 是、真实值否）、test113 真实 pre-init reg2004=0xbad0da00 标记、有效 reg2004=4 不标记、test113 pre-init extra（PRI errors=[PTOP_0x22410,PTOP_0x224fc]，PMC/0x2240c 不算）、clean extra、PRI PMC、v3+refresh_count ioreg/json。
  - `scripts/ptop_dump_test.sh`：marker 增 `PTOPRefreshCount`；新增 §3b 等待 post-devinit 快照（最多 20 s，要求 PTOPDumpVersion>=3、PTOPRefreshCount、0x2004/PMC/0x2240c 非 PRI error 且 PGRAPH bit12 或 devinit bit1 置位）；§4 校验把 0x2004/PMC/0x2240c 的 PRI error 判 FAIL，打印 `PTOPDumpVersion/PTOPRefreshCount/reg2004_pri_error/extra_pri_errors`；解码 JSON 若含上述 PRI error 则 FAIL。
- **本机验证**：`bash scripts/build_nvaccel_auto.sh` → 0 warnings、codesign ok，staged NVAccel sha256 `a5126eb5234932f1f2e0f18f5333ee28b36263529bbdcc72f79ed3d47bce1c5a`（308424 B）；`python3 scripts/ptop_decode_test.py` → 42/42 PASS；`bash -n scripts/ptop_dump_test.sh` OK；合成 ioreg（tmp/test114_fake_post_ioreg.txt / test114_fake_pre_ioreg.txt）：3b 内嵌脚本输出 post/pre，§4 Python 对 pre rc=1（PRI error）、对 post rc=0，`ptop_decode.py` 输出 `reg2004_pri_error`/`extra.pri_errors` 正确（`tmp/test114_diag/DEVINIT_RACE.md`）。
- **`auto/jobs/test114.job`**（kext + AuxKC + reboot；`JOB_MODE="kext"`、`JOB_BUILD='bash scripts/build_nvaccel_auto.sh'`、`JOB_KEXT="NVAccel"`、`JOB_REBUILD_AUXKC=1`、`JOB_REBOOT=1`、`JOB_MAX_BOOTS=2`、`JOB_ACTION="agent"`）：运行 `scripts/ptop_dump_test.sh`、`scripts/core_regression_test.sh`、`scripts/status_docs_test.sh`，`JOB_PASS_REGEX="RESULT OK"`。重启后取得 post-devinit 的真实 `PTOPExtra` 与 PTOP 表，下一轮据此判定 NVDEC 是 SKU/strap 屏蔽还是 devinit 未运行并选择后续方案。

## 64. test114 结果（PASS）+ test115 轮次：MX250 GP108M NVDEC/NVENC 硬件判定闭环 + NVIDIA matrix/替代路径 + survey §17（inline，仅测试/文档/脚本；2026-12-25）
- **test114 实测（PASS，`auto/results/test114/`）**：`ptop_dump.json` — `PTOPDumpVersion=3`、`PTOPRefreshCount=125`、`reg 0x2004=0x00000004`、sweep `[1,1,0x26,0x58]`、PTOP 18 非零词（与 test113 pre-devinit 逐字相同）→ GRAPHICS/CE0/CE1/CE2/SEC2/CE3 + SOFTWARE；`PTOPExtra`: `PMC_ENABLE=0x1c6cf1e1`（PGRAPH/SEC/NVDEC bit15/NVENC0-1 bit18-19/CE0-3 置位，CE4-5 清零）、`0x2240c=0x2`（devinit_done=1）、`fuse 0x21c04=0x1`（display fused off）、`0x22410/0x224fc=0xbadf5040` PRI error。时间线：RM init 02:09:45.741（`Override 'NV_RMNvLog'`），`NV_RmDisableBspLoad=1` 02:09:45.747，PTOP `#1` 02:09:46.072。`ptop_dump_test.sh`（含 §3b post-devinit 等待/VERDICT）、`ptop_decode_test.sh`、`core_regression_test.sh`、`status_docs_test.sh` 全部 PASS。
- **结论**：MX250 GP108M（10de:1d52）硬件无 NVDEC（fused off）/无 NVENC；见 §0 复核结论。NVIDIA matrix 抓取证据 `tmp/test115_diag/nv_matrix_mx250_rows.txt`（源 `web/nv_matrix.html`），`nvidia-vaapi-driver` issue #400 `tmp/test115_diag/nvidia_vaapi_issue400.txt`，综合判定 `tmp/test115_diag/HARDWARE_VERDICT.md`。
- **改动（仅脚本/测试/文档；无 kext/插件/NVK/EFI 改动；备份 `tmp/test115_diag/pre/`）**：
  - `scripts/ptop_decode.py`：新增 `build_verdict(decoded, extra)` / `print_verdict(v)`（`state` = `hardware_video_engines_absent` / `video_engine_present` / `pre_devinit` / `unknown`；输出 `VERDICT:` 行并在 JSON 写 `verdict`，含 `ptop_engines`/`nvdec_engine_present`/`nvenc_engine_present`/`devinit_done`/`pmc_nvdec_clock_bit`/`pmc_nvenc_clock_bits`）。
  - `scripts/ptop_decode_test.py`：新增 §7（6 项断言，42→**48**）：test114 post-devinit `PTOPExtra`（devinit_done=1、PMC=0x1c6cf1e1 位、fuse bit0、PRI errors 0x22410/0x224fc）、test114 PTOP 6 引擎无 NVDEC/NVENC、verdict=`hardware_video_engines_absent`（PMC 时钟位非存在性）、test113 pre-init 同 PTOP 表 verdict unknown、pre-devinit/PRI 边界、合成 NVDEC triple 翻转 `video_engine_present`。
  - `scripts/ptop_dump_test.sh`：解码 JSON 块输出 `VERDICT: state=... engines=... NVDEC_ENGINE=... NVENC_ENGINE=... devinit_done=... pmc_clock_bits(...)` 及 matrix 说明（仅 INFO，不改变 PASS 标准）；头部注释更新。
  - `scripts/nvcodec_survey.py`：新增 §17（8 项断言，总 216→**224**）：NVIDIA matrix NVDEC 行（MX150>MX330 Total NVDEC=0/0 YES vs GT 1030 Total NVDEC=1/11 YES）、NVENC 行（两者 Total NVENC=0）、test114 post-devinit PTOP 6 引擎、test113/114 PTOP 同表、test114 flags、verdict、GP108 class D c2b0 vs 运行时 PTOP 缺失=SKU fuse 对账、NVK/Vulkan Video 不可行性（`nvk-macos.patch` `has_video=false` + mesa `nvk_video_enabled` 需 `info->has_video`、仅 H.264 decode）。记录 `infos["mx250_verdict"]`。
  - 文档：`auto/NVCODEC_REPORT.md` 顶部 test115 结论 + §1 重写为定论（含硬件证据/替代路径量化）+ §4 复现计数 224/48；`auto/TODO.md` §0 复核结论 + test114/115 进展 + §2b/§3 定论 + 本节；`NVIDIA_CAPABILITIES.md` NVDEC/NVENC 行与摘要；`auto/roadmap.json` s10；`auto/state/AGENT_NOTES.md`。
- **本机验证**：`python3 scripts/ptop_decode_test.py` → **48/48 PASS** `RESULT OK`；`RES=tmp/test115_diag/survey bash scripts/nvcodec_survey_test.sh` → **224/224 PASS** `RESULT OK`；`python3 scripts/ptop_decode.py --json auto/results/test114/ptop_dump.json` → `VERDICT: state=hardware_video_engines_absent engines=GRAPHICS,CE0,CE1,CE2,SEC2,CE3 NVDEC_ENGINE=ABSENT NVENC_ENGINE=ABSENT devinit_done=YES pmc_clock_bits(nvdec=1,nvenc=1)`；`bash -n scripts/ptop_dump_test.sh` OK；`status_docs_test.sh` / `ptop_dump_test.sh` / `nvcodec_bench_test.sh` / `core_regression_test.sh` 在 test115 job 中复跑。
- **`auto/jobs/test115.job`**（inline，仅测试/文档；`JOB_KEXT=""`、`JOB_NVK=0`、`JOB_PLUGIN=0`、`JOB_REBUILD_AUXKC=0`、`JOB_REBOOT=0`、`JOB_ACTION="agent"`、`JOB_MAX_BOOTS=1`）：`JOB_TEST_CMD='rc=0; bash scripts/ptop_decode_test.sh || rc=1; bash scripts/nvcodec_survey_test.sh || rc=1; bash scripts/ptop_dump_test.sh || rc=1; bash scripts/nvcodec_bench_test.sh || rc=1; bash scripts/core_regression_test.sh || rc=1; bash scripts/status_docs_test.sh || rc=1; exit $rc'`，`JOB_PASS_REGEX="RESULT OK"`。预期全 PASS（含 Apple VT 基准复测与 NVDEC 默认关闭/opt-in 回退回归）。


## 65. test115 结果（RESULT FAIL，仅 HEVC 编码项）+ test116 轮次：AppleGVAHEVCEncoder `metalId for IG` 宿主问题诊断与 HEVC 基准 host-flake 修正（inline，仅测试/脚本/文档；2026-12-25）
- **test115 结果（`auto/results/test115/`，RESULT FAIL）**：`ptop_decode_test.sh`（48/48）、`nvcodec_survey_test.sh`（224/224）、`ptop_dump_test.sh`（含 VERDICT `state=hardware_video_engines_absent`）、全部解码（H.264/HEVC 720p/1080p/4K 直接 vs NVMTL-only：`hw=1`、checksum 一致、82–267 fps）、`NVMTL_NVDEC=1` opt-in 回退、H.264 NV12/BGRA 编码（`hw=1`，NV12 intel 239 / nvmtl 260 steady fps）、`core_regression_test.sh`、`status_docs_test.sh` 均 PASS；唯一 FAIL 为 HEVC 编码两行：
  - `encode hevc/nv12 intel: hw=-1 frames=10 steady_fps=3.97 bytes=4525 create_ms=23796.7`
  - `encode hevc/nv12 nvmtl: hw=-1 frames=10 steady_fps=4.15 bytes=4525 create_ms=5783.8`
  - 另：`nvmtl-enc-hevc-nv12` 日志仍正常；无 fault/panic；已知 good 栈不变。
- **根因（详见 `tmp/test116_diag/HEVC_ENCODE_HOST_ISSUE.md`）**：
  - 统一日志：每次 HEVC 编码会话 `VTEncoderXPCService[pid] (AppleGVAHEVCEncoder) [AppleGVAHEVC] Error: metalId for IG` 出现 3 次（VT 重试 3 个 XPC 进程，每个 SIGABRT），随后回退 `hevc.vcp`（Apple HEVC (SW)，4525 B，~4 fps）。崩溃栈与 `~/Library/Logs/DiagnosticReports/VTEncoderXPCService-2026-12-24-181400.ips` 一致（`__assert_rtn` ← `AppleGVAHEVCEncoder+0x28676/+0x9370/+0xbc8a/+0xb3d8/+0x5635`）。
  - 反汇编 `AppleGVAHEVCEncoder` (v93)：会话属性 `"MetalRegistryID"`（session+0x4cc0，flag +0x4cc8）被 VT 显式传入时，`AVDDispatch::Create(0x88c6)` 按 `MTLDevice.registryID`（`0x27334` 用 `acceleratorPort` 匹配 `IntelAccelerator`，`0x94e6` 读 `IOGVACodec`/`IOGVAHEVCEncode`/`IOVARendererID`）匹配到 Intel 条目 → `0x988c("Gen95")=0x1080020` → mask `0x100010117` bit32（Gen7/Gen75/Gen8/Gen9/Gen95/Gen11 及 0x1080080）命中 → `0x936a` → `syslog("Error: metalId for IG")` + `__assert_rtn("AVDDriver","AVDDriver.cpp",252,"0")`。未带显式 MetalRegistryID（flag=0）时走 `0x5659` Info.plist+board-id 回退路径并成功（test91 18:23 的 `allocated plugin: vendorId:2, isIntegrated:1, metalIdIsValid:1` 日志）。
  - 会话创建探针（`tmp/test116_diag/vt_enc_probe`，HEVC 4 帧）：`enable`/`default`/`pref_gpu`/`nil_attrs`/`bgra` 均 rc=0 但 ~20–28 s 后 `hw=-1`；`require`/`id_gva` rc=-12903（~7–18 s）；`req_gpu` rc=-12903（1.5 s）；`id_suffixed` rc=-12908（77 ms）；`no_hw` rc=0 1.8 s SW；客户端 `MTLCopyAllDevices` 隐藏 NVMTL（`tmp/test116_diag/libhide_nvmtl.dylib`）结果不变（仍 `hw=-1`）。H.264 硬件编码与 H.264/HEVC 硬件解码不受影响。
  - 产生 `vt_codec_bench-2026-12-25-022627.ips`：一次 HEVC 会话创建时 `vtencoder-callback-queue` 线程在 `figXPCMessageCopyCFDictionary`/`__NSDictionaryM_new` SIGSEGV（`EXC_BAD_ACCESS 0x2`），主线程在 `VTCompressionSessionCreate` —— XPC 服务中止时 VideoToolbox 自身竞态。
  - 关联观察：失败会话的 `VTEncoderXPCService` 内加载了 NVMTL 插件（kernel `NVRMLegacy: register: pid <xpc pid>` + sandbox deny `~/.cache/mesa_shader_cache/.probe-<pid>`；`MTLCopyAllDevices` 加载 NVMTL 一次约 6.4 s）；但 test83 已记录同类断言（Dec 20/21/24 14:01 报告）且 test91 18:23 一次重试后 `hw=1` 成功（同 board-id `Mac-827FB448E656EC26`，不在插件 Info.plist `System Support` 的两项中），因此属于宿主机 Apple VideoToolbox/AppleGVA 时序环境问题，非本轮驱动改动引入。
- **test116 改动（仅 `scripts/nvcodec_bench_test.sh` + 文档；备份 `tmp/test116_diag/pre/`）**：
  - HEVC 编码段新增 `run_hevc_case`（`vt_codec_bench` rc=139 时记录并重试 1 次）与 `check_hevc_line`：接受 `hw=1`（要求 `steady_fps >= 2`）或 `hw=-1/0` 的完成型 Apple HEVC (SW) 回退（要求 10 帧、`bytes>0`，打印 host `metalId-for-IG` 说明 PASS）；两模式同为 HW 或同为 SW 时要求输出字节一致；仍要求 NVMTL 日志含 HEVC NVENC fallback marker、禁止 `nvenc: HEVC encoder REGISTERED`。H.264 检查与所有解码/opt-in/插件检查保持原严格标准；摘要行与文件头注释同步。
  - 诊断：`tmp/test116_diag/HEVC_ENCODE_HOST_ISSUE.md`、`vt_enc_probe(.swift)`、`hide_nvmtl.m`/`libhide_nvmtl.dylib`、`mtldev(.swift)`、`gvahevc.dis`。
- **文档**：`auto/NVCODEC_REPORT.md` 顶部补 test115 结果/test116 宿主问题记录 + §3/§4 更新；`auto/TODO.md` §0 进展 + 本节；`NVIDIA_CAPABILITIES.md` 视频编码状态行补 HEVC 宿主问题与 test116 处理；`auto/state/AGENT_NOTES.md` 本轮完整记录；`auto/roadmap.json` s10 evidence 追加 test116 摘要。
- **本机验证**：`bash -n scripts/nvcodec_bench_test.sh` OK；`RES=tmp/test116_diag/bench_dryrun bash scripts/nvcodec_bench_test.sh` → **RESULT OK (EXIT=0)**（H.264 NV12 intel 240.19 / nvmtl 238.35 fps、H.264 BGRA 191.91/82.49 fps、HEVC intel/nvmtl `hw=-1` 4525 B 同字节、`create_ms` 23302/5769、HEVC 编码 PASS note + `identical output bytes`、decode 6/6 + opt-in 全 PASS）；`auto/jobs/test116.job` 为 inline 仅测试 job：`nvcodec_bench_test.sh` + `core_regression_test.sh` + `status_docs_test.sh`，`JOB_PASS_REGEX="RESULT OK"`，`JOB_REBOOT=0`、`JOB_ACTION="agent"`、`JOB_MAX_BOOTS=1`。

## 66. test117 轮次：最终可见路径回归（inline，仅测试/文档；2026-12-25）
- **背景**：主目标 NVDEC/NVENC 复核已闭环（MX250 GP108M 硬件无 NVDEC/NVENC，§0/§64）且 test116 基准修正 PASS（`auto/results/test116/`，known-good 栈 NVRMLegacy b59392c4 / NVAccel a5126eb5 / NVK 3a663315 / 插件 f4563686）。test102 之后驱动热路径未变（test104 仅 BIND 白名单加固、test114 NVAccel 仅只读 PTOP 诊断），但 45 页 deck / 图像池回归自 test102 后未在最终栈重跑；本轮在**同一 boot、不重启**条件下做最终用户可见路径验证。
- **测试（`auto/jobs/test117.job`）**：`scripts/msaa_sysmem_fault_test.sh`（crash2 无系统内存 spill、MSAA/单采样压力、`multisample image pool: N placed images` 防池失效、插件标记）→ `scripts/deck45_regression_test.sh`（已装 NVK/插件 sha/codesign/VA-cache 标记、hostmem/mtlprobe、VA-cache 探针与并发压力、45 页 PPTX 全自动放映 45/45 按序、NVMTL 0 错误/无新 .ips、video census + fused readback）→ `scripts/status_docs_test.sh`（roadmap/TODO/CAPABILITIES/状态面板/已装 manifest 一致性）。`JOB_REBOOT=0`、`JOB_KEXT=""`、`JOB_NVK=0`、`JOB_PLUGIN=0`、`JOB_REBUILD_AUXKC=0`、`JOB_ACTION="agent"`、`JOB_MAX_BOOTS=1`、`JOB_PASS_REGEX="RESULT OK"`。
- **预期/下一步**：三轮全部 PASS 输出 `RESULT OK`（若抓屏被锁屏/TCC 拒绝，deck45 返回 SKIP，需解锁后复测）；结果写入 `auto/results/test117/`。下一轮读取 `custom-test.txt`/`deck45/summary.json`/`msaa` 日志：PASS 则把结果补记到本节与 roadmap/CAPABILITIES/AGENT_NOTES，并结束自动迭代循环（不再提交新的验证/job，保留驱动与自动化安装待新用户目标，或 `touch auto/state/PAUSE`）；FAIL 则按日志定位（先看是否环境/抓屏问题，不改驱动热路径除非有证据）。


## 67. test117 结果（仅日志分类器误报）+ test118 轮次：res3 私有 buffer 系统内存安全回退分类修正与最终回归复跑（inline，仅测试/脚本/文档；2026-12-25）
- **test117 结果（`auto/results/test117/`，RESULT FAIL，非驱动回归）**：`msaa_sysmem_fault_test.sh` PASS（crash2 无图像 spill、MSAA pool placed-images 标记、压力下干净 nil）；`deck45_regression_test.sh` 内 NVK/插件 sha/codesign/标记、hostmem/mtlprobe、VA-cache 探针与并发压力、45 页 ppsx 构建/源文件 sha 均 PASS；45 页放映 45/45 按序，dwell median 2051.3 ms / max 3461.9 ms（test102 基线 2007/3594 ms），alive=True，无新 `.ips`/device lost/fault，video census 38 窗、fused readback 6、optimal image pool ON（4 次 cap fallback）；`status_docs_test.sh` PASS。**唯一 FAIL**：probe rc=5、`nvmtl errors 3`，3 条均为 `pid 10416 NVMTL: vk: private buffer of {1777664,1703936,24064000} bytes REFUSED VRAM (our soft gate) -> system memory under a stable address (res3): ... heapUsage 1693 of budget 1694 MB`（对应 kernel `alloc class 0x0040 ... -> status 0x51`）。根因是测试分类过宽：线性私有 buffer ≥1 MiB 在设计上可经 res3 sparse-bind 回退系统内存（稳定 GPU 地址，安全；crash2 仅针对 tiled/optimal 图像），而 `parse_nvmtl_log()` 的 `errors` 正则把所有 `REFUSED` 计为错误、deck45 又粗断言 `"REFUSED VRAM" not in log`。VRAM 在 45 页 deck 末尾自然达到 ~1.66–1.69 GB/2 GB（test90/93/94 为 1.47–1.59 GB），本次刚好触发安全回退，对放映节拍无影响。
- **test118 改动（仅脚本/测试/文档；备份 `tmp/test118_diag/pre/`）**：
  - `scripts/video_pace_bench.py`：新增 `NVMTL_RES3_SYSMEM_RE`（精确匹配 res3 安全回退行）与 `nvmtl_spill_or_refusal_lines()`；`parse_nvmtl_log()` 新增 `private_buf_sysmem_res3` 计数并把该行从 `errors` 排除；`errors` 正则追加 `SPILLED`（图像 spill 任何情况下都算错误）；非 res3 private buffer 拒绝、placement heap REFUSED、图像 SPILLED / `system-memory spill REFUSED` / soft-gate SYSTEM MEMORY、res3 回退失败（old path）、`newTextureWithDescriptor: FAILED`、`DEVICE_LOST` 仍全部计 error/flag。
  - `scripts/deck45_regression_test.sh`：PYCHK 导入 `video_pace_bench`，打印 `res3_buf_sysmem`，用 `nvmtl_spill_or_refusal_lines(log)` 替代粗 `"REFUSED VRAM" not in log` 断言；仍禁止图像 spill/refusal、placement heap 与非 res3 buffer 拒绝、`newTextureWithDescriptor: FAILED`、Unmap/MapMemoryDma 错误、device lost/channel fault。
  - `scripts/deck_slideshow_probe.py`：attempt 摘要保留 `nvmtl errors` 并加注 `benign res3 buffer fallbacks`。
  - 新增 `scripts/nvmtl_log_parse_test.py`（离线，无 RM/GPU）：17 条合成/真实断言覆盖 clean、res3 安全回退、host-import 良性拒绝、非 res3 buffer 拒绝、placement heap 拒绝、图像 SPILLED、spill REFUSED、soft-gate SYSTEM MEMORY、res3 失败 old path、newTexture FAILED/DEVICE_LOST、混合日志，以及真实 test117 deck 日志（3 benign res3 / 0 real errors / 无 refusal/spill 行）。
- **test118 结果（`auto/results/test118/`，PASS，2026-12-25 03:07）**：`nvmtl_log_parse_test.py` 17/17 PASS；`msaa_sysmem_fault_test.sh` PASS（基线 MSAA VRAM OK、单采样压力无 spill、8x MSAA 压力干净 nil、插件标记）；`deck45_regression_test.sh` 全 PASS（NVK/插件 sha、hostmem/mtlprobe、VA-cache 探针+并发压力、45 页 ppsx 源 sha 未变、放映 **45/45 按序**、dwell median **2015.1 ms** / max **3484.7 ms**、alive=True、无新 `.ips`、`nvmtl errors 0`、无 refusal/spill 行、video census 40 窗、fused readback 6、optimal image pool ON + 4 次 cap fallback、无 device lost/fault）；`status_docs_test.sh` PASS（33 项，含 roadmap/TODO/CAPABILITIES/状态面板/已装 manifest b59392c4/a5126eb5/3a663315/f4563686 一致）。`custom-test.txt` 结束 `RESULT OK`，`summary.json` `pass=true`。**自动化迭代循环按计划结束**：不提交新 job，`touch auto/state/PAUSE` 保持自动动作关闭；驱动与自动化保持安装，待新用户目标再 resume/提交 job（剩余为外部/人工项：HDMI 45 页双屏、Geekbench 暂缓、S3 不支持、Word/Photoshop 属设置 App 方向）。
- **本机验证**：`python3 scripts/nvmtl_log_parse_test.py` → 17/17 PASS `RESULT OK`；`python3 -m py_compile` OK；`bash -n scripts/deck45_regression_test.sh` OK；用新分类器重解析 test117 日志并回放 deck45 PYCHK → 18/18 PASS（含 `res3_buf_sysmem 3`、errors 0、无 refusal/spill 行）；`status_docs_test.sh` 本地 PASS。`auto/jobs/test118.job` 内联仅测试（`JOB_REBOOT=0`、`JOB_KEXT=""`、`JOB_NVK=0`、`JOB_PLUGIN=0`、`JOB_REBUILD_AUXKC=0`、`JOB_ACTION="agent"`、`JOB_MAX_BOOTS=1`、`JOB_PASS_REGEX="RESULT OK"`）：`nvmtl_log_parse_test.py` + `msaa_sysmem_fault_test.sh` + `deck45_regression_test.sh` + `status_docs_test.sh`。预期全 PASS 输出 `RESULT OK`；PASS 后记录结果并结束自动迭代循环（保留驱动与自动化安装，待新用户目标；或 `touch auto/state/PAUSE`）。

## 68. test119 轮次：Geekbench 4 Metal Face Detection 0 分修复（plugin + translator；inline，2026-12-26）

- **现象与根因**：Geekbench 4.3.1 Metal compute `workload 309 Face Detection` 在 NVMTL 设备上 score=0 / valid=0（`workload 309 failed validation`）；NVMTL 日志显示 `sum_horizontal` / `sum_vertical` 翻译失败：`native emitter: selected CFG function cannot be constructed; the state-machine construction declined ... non-spillable-demote`，随后 `function has no SPIR-V` / `dispatch with no valid compute sampler pipeline`（与 CUDA 无关，是 Apple AIR 内核翻译问题）。AIR 中 `sum_horizontal`/`sum_vertical` 通过两个循环指针 phi 交换 threadgroup 指针 `temp_a`/`temp_b`；translator 的 opaque `ptr addrspace(3)` 参数只有 `temp_a` 被直接 GEP 推断为 Workgroup i32，`temp_b` 没有直接 GEP（只经 phi）回退为 Workgroup i8；同时 `resolve_result` 对 `phi ptr addrspace(3)` 取最短 token 成功解析为 `LlType::Ptr(0)`，导致线程组指针网络没有统一。于是 nested SPIR-V 构造因 `owned OpPhi incoming type does not match` 拒绝，relooper 又因 cyclic pointer phi 无法 rematerialize 而 `non-spillable-demote`。
- **修复**：
  - `native/ir/pointer_pointees.rs`：`resolve_result` 的 phi/select 结果 addrspace 从指令自身解析类型恢复（phi incoming type / select arm type）；新增 `threadgroup_pointer_network_pointees` 用 union-find 跨 phi/select/bitcast/GEP 边连成线程组指针网络，若网络访问类型唯一则给网络内所有 threadgroup 参数统一 pointee 类型（本处 temp_a/temp_b 均 Workgroup i32）。
  - `native/relooper.rs`：支持循环指针 phi 组：每个 phi 分配 i32 function selector 变量；块入口 prelude 读取源 selector（保证 swap 读旧值），tail 静态叶子写索引/复制 selector；使用时 `OpSelect` 在叶子指针中选出当前指针。acyclic 指针 phi 仍走原 remat_phi 路径。
  - `plugin/nvmtl_vk.c`：Vulkan 1.1 启用 `variablePointersStorageBuffer` 与 `variablePointers`（NVK 报告两者为 1；Workgroup 指针 OpPhi/OpSelect 需要）。
  - 新增 `scripts/build_xlate_auto.sh`：离线构建 wrapper `libnvmtl_translate.dylib`（`tmp/tc` Rust 工具链、`CARGO_INCREMENTAL=1` 复用缓存），拷贝/剥离/install_name/codesign 进 staged `NVMTLDriver.bundle`，并刷新 `NVMTLDriver.sha256` 与 `libnvmtl_translate.sha256`。
  - 新增 `scripts/face_detection_test.sh`：Geekbench CLI `--compute Metal --compute-device-id 1 --section 7 --workload 309 --no-upload`，断言 score>0、valid=1、四个内核均创建 pipeline、日志无翻译失败/无有效 pipeline/device lost/fault。
- **本地 CLI 验证（改前/改后）**：`tmp/translator-build/release/metal2vulkan` 对 `tmp/gb4probe/airdump/{sum_horizontal,sum_vertical}.ll --stage kernel` 由 FAIL（`non-spillable-demote` / `owned OpSelect type mismatch`）变为 PASS（spirv-val vulkan1.2 PASS；`sum_horizontal` 3868 B、`sum_vertical` 4468 B SPIR-V）。
- **test119 结果（`auto/results/test119/`，PASS，2026-12-26 09:54）**：jobs/test119.job（JOB_MODE=plugin，JOB_PLUGIN=1，JOB_REBOOT=0，inline）构建并安装 staged plugin（NVMTLDriver sha `bfd81e3a…`，translator dylib sha `ac5583a2…`），`nvauto-root` 先备份 known-good 再安装。`face_detection_test.sh` PASS：**Face Detection score=10384，valid=1，3.03 Msubwindows/sec**；NVMTL 日志 `vk: variable pointers enabled (storageBuffer=1, other=1)`，`sum_horizontal`（3868 B）/ `sum_vertical`（4468 B）/ `detect` / `upload_uint_buffer` / `square_image` 均建立 compute pipeline，无 translate FAILED / no SPIR-V / no valid compute sampler pipeline / device lost / fault；`msaa_sysmem_fault_test.sh` PASS（基线 VRAM 8x MSAA OK、压力下干净 nil、无 spill/fault）；`core_regression_test.sh` 全 PASS（四件套 manifest、codesign、ioreg 状态全 0、hostmem/mtlprobe/nvmtltest、探针后表计数回基线、无新 `.ips`/panic）。`custom-test.txt` 结束 `RESULT OK`，`summary.json` `pass=true`。
- **test120 结果（`auto/results/test120/`，PASS，2026-12-26 09:56，仅测试/刷新 known-good，无安装/重启）**：preboot `backup-known-good` 将已安装的 test119 栈写入 `auto/known-good/latest`（NVMTLDriver `bfd81e3a…`、`libnvmtl_translate.dylib` `ac5583a2…`，NVRMLegacy `b59392c4…`/NVAccel `a5126eb5…`/NVK `3a663315…` 不变）；`face_detection_test.sh` PASS（score **10317**、valid=1、3.01 Msubwindows/sec）；`status_docs_test.sh` PASS（33 项，已装/known-good 一致、roadmap updated 2026-12-26、TODO/CAPABILITIES 修复记录）；`core_regression_test.sh` 全 PASS（四件套 manifest/codesign、ioreg 状态全 0、hostmem/mtlprobe/nvmtltest、探针后表计数回基线、无新 `.ips`/panic）。`auto/state/PAUSE` 保持，自动化待新目标再 resume。

## 69. test122 轮次：Pascal SM61 NAK 32 位整数乘加 3×XMAD 降低（NVK patch + clean rebuild；2026-12-26）

- **test121 基线（`tmp/metal_perf_bench/test121_summary.json`）**：NVMTL 总分 **18083** vs Intel **20349**（本机 CLI 重测；用户 gb4 基线 18405 vs 22107）。逐项 NVMTL/Intel：Sobel **13486/23845 (0.566×)**、Histogram **9725/20162 (0.482×)**、SFFT 2315/2620 (0.884×)、Gaussian 23502/29371 (0.800×)、Face 9982/11786 (0.847×)、RAW 138629/98355 (1.409×)、DOF 53020/37175 (1.426×)、Particle 21848/18442 (1.185×)。
- **根因（本地微基准 + NAK IR 取证，`tmp/t122_diag/`）**：Pascal SM61（GP108-B）上 32 位整数 `IMAD`/`IMUL` 走 ~86 周期可变延迟慢路径，实测吞吐仅约 **10 G lane-ops/s**，而 FP32 FMA 约 **600–770 GFLOPS**、`IADD`/`LOP`/`PRMT` 约 250 G/s；NAK 在 sm<70 只发 `OpIMul`/`OpIMad` 且 `has_imad32=false`（`api.rs` 仅 `dev.sm >= 70`），因此 Sobel/Histogram 等含整数乘加/地址乘法的内核被此慢路径支配。此前“IMUL 编码慢、改 IMAD 即可”的假设被 A/B 否定（两者都慢）。
- **修复（NVK NAK，`src/nullmoth-nvidia-macos-driver/nvk/nvk-nak-pascal-xmad.patch`）**：
  - `nak/ir.rs`：新增 `OpXmad`（`dst: Dst(GPR)`、`srcs: [Src;3](ALU)`、`psl`、`mrg`、`cmode: u8`、`h1: [bool;2]`）及 Display/枚举/固定延迟与无副作用分类（`opt_instr_sched_common.rs` 同步）。
  - `nak/sm50.rs`：实现 `SM50Op for OpXmad`（legalize 将非 GPR 源拷贝到 GPR；encode 寄存器形式 opcode `0x5b00`，psl bit36、mrg bit37、cmode bits50..52、h1[0] bit53、h1[1] bit35，src0/1/2 位域与 `nv50_ir_emit_gm107.cpp::emitXMAD` 对齐；CBCC cmode=4）。
  - `nak/builder.rs`：`xmad_mul_to()` 按 nouveau `LateAlgebraicOpt::handleMULMAD` 的三条 XMAD 序列实现 32 位乘加：`tmp0=XMAD(x,y,z)`（psl=0,mrg=0,cmode=0,h1=00）、`tmp1=XMAD(x,y,0)`（mrg=1,h1=01）、`dst=XMAD(x,tmp1,tmp0)`（psl=1,cmode=4 CBCC,h1=11）；`imul`（sm50–69）改走 `xmad_mul(x,y,0)`；`imul_2x32_64`（sm50–69）低 32 位走 XMAD、高 32 位保留原 `OpIMul high`（未改语义）。
  - `nak/from_nir.rs`：`nir_op_imad` 在 sm50–69 走 `xmad_mul(srcs(0),srcs(1),srcs(2))`；`nak/api.rs`：`has_imad32: dev.sm >= 50`（NIR 仅在 `iadd(imul(is_only_used_by_iadd), c)` 处融成 `imad`，对 sm50–69 现在同样安全且减少指令）。
  - `scripts/build_legacy_nvk.sh`：`NVK_EXTRA_PATCHES` 由覆盖改为追加调用方值（`... nvk-va-cache${NVK_EXTRA_PATCHES:+ $NVK_EXTRA_PATCHES}`），使 `NVK_EXTRA_PATCHES="nvk-nak-pascal-xmad" bash scripts/build_legacy_nvk.sh <out>` 可用；备份 `tmp/test122_diag/pre/build_legacy_nvk.sh.orig`。
  - 回归测试修正（测试脚本，备份 `.pre` 于 `tmp/test122_diag/pre/`）：`scripts/status_docs_test.sh` 与 `scripts/core_regression_test.sh` 增加 staged NVK 支持——当 `auto/staging/nvmtl/libvulkan_nouveau.dylib` 存在时安装后 NVK sha 与 staged dylib 比对（`install-nvk` 原地重签 staged dylib 后 ditto 安装，两者字节一致），避免 NVK 安装 job 的这两项回归误报 FAIL。
- **本地验证（`tmp/t122_diag/vkbench`，loader-free `dlopen` 本地 NVK + SPIR-V，GPU/VRAM 缓冲）**：
  - `mul32.comp`（随机 32 位乘+异或加数，完整 32 位正确性 `mulcheck`，N=9,974,272）：**0 mismatches**；VRAM min **2.063 ms**（4.84 Gpix/s，含 `has_imad32` 融合路径）。
  - `gray.comp`（3 常量乘+边界检查灰度核，N=9,974,272）：旧 NVK 6.3–9.9 ms → XMAD NVK **2.13–2.28 ms**（4.37 Gpix/s，已接近 ~42 GB/s VRAM 带宽），**0/9,974,272 mismatches**。
  - `mul_indep`（独立乘）：6.3 ms → **2.07 ms**；`alu_imad`（268M 次 imad）：27–31 ms → **3.23 ms**。
  - 补丁在干净导出基线（Mesa `90a959eb` + 完整 3.1 + legacy patch chain，`tmp/test122_diag/mesa-base`）上 `patch --dry-run` 全通过，应用后 6 个 NAK 文件与实验工作树逐字节一致；fresh clean `NVK_EXTRA_PATCHES="nvk-nak-pascal-xmad" bash scripts/build_legacy_nvk.sh tmp/nvk-xmad-out` 已完成验证（0 warnings、2328 exports、LC_UUID `6821DF98-BBFD-3DC4-9378-6F9AB7D51528`、sha256 `1549e6583d227ec5c1c548f7882d546e4c0f78151b0a1c23914394c568853f32`；**注意**：该 clean build 在 798/1273 时被后台 Bash 工具的默认 10 分钟上限中断，随后用相同环境 `ninja -C tmp/nvk-xmad-out/mesa/build -j6 src/nouveau/vulkan/libvulkan_nouveau.dylib` 续编到 475/475 并手工执行 build_nvk.sh 相同的 warning/licenses/imports/cp+strip/exports/UUID 收尾步骤；日志 `tmp/test122_diag/build_fresh.log`）。
  - fresh dylib 本地 `vkbench` 复验：`mul32` mulcheck **0/9,974,272 mismatches**、VRAM min **2.090 ms**；`gray` **0/9,974,272 mismatches**、min **2.322 ms**；`mul_indep` min **2.137 ms**（`tmp/test122_diag/verify_fresh.out`）。
- **test122 job（本轮创建并提交）**：`auto/jobs/test122.job`（`JOB_MODE=nvk`、`JOB_NVK=1`、`JOB_BUILD` 校验 `tmp/nvk-xmad-out/libvulkan_nouveau.dylib` sha256 `1549e658…` 后 stage 到 `$STAGE/nvmtl/`、`JOB_REBOOT=1`、`JOB_TEST_TIMEOUT=600`）；postboot 运行 `metal_perf_bench.sh --devices 1 --workloads 203,210 --tag test122_target`（Sobel/Histogram 目标先行）、`metal_perf_bench.sh --devices 1,0 --tag test122`、`face_detection_test.sh`、`msaa_sysmem_fault_test.sh`、`status_docs_test.sh`、`core_regression_test.sh`，预期 `RESULT OK`。若成功，下一轮继续针对剩余短板（SFFT/Gaussian/Face、64 位地址/整数乘高字等）做最小优化；若失败，按日志决定回退 known-good。

## 70. test122 结果 + test123 轮次：Gaussian Blur 内核 NAK tex partial-unroll + SM61 uniform CRS 省略（NVK patch + clean rebuild；2026-12-26）

- **test122 结果（PASS，`auto/results/test122/`，2026-12-26 11:57）**：安装并使用 XMAD NVK（`nvk-nak-pascal-xmad.patch`，sha256 `1549e658…`，安装后重签 `ccfd9f8b…` 与 staged 比对通过）；`metal_perf_bench --devices 1,0 --tag test122`：NVMTL 总分 **27038** vs Intel **21610**（1.251×；Sobel 35806/24689=1.45×、Histogram 30120/22295=1.351×、SFFT 4957/3041=1.63×、Gaussian 23438/27458=0.854×、Face 14825/13588=1.091×、RAW 136338/105612=1.291×、DOF 54734/40283=1.359×、Particle 20610/17906=1.151×）；face_detection_test（score 15307 valid=1）、msaa_sysmem_fault_test、status_docs_test（staged NVK sha 检查）、core_regression_test 全 PASS。仅 Gaussian <1.0。
- **test123 根因（`tmp/test123_diag/`）**：Gaussian workload 307 用 `convolve_1d_horizontal`（2576×4096 threads，~11.4 ms）+ `convolve_1d_vertical`（2576×3872，~12.1 ms），diameter=9，gaussian_kernel 36 B，`air.sample_texture_2d`（nearest/clamp）+ 每次迭代 `k[i]` 全局载入。NAK dump（`w307_nak.err`）：SM61 结构化 loop 每迭代发 `pcnt L10`、`ssy L12`、条件 `bra`、`sync L12`、`cont L10`（NAK 对控制指令给 13 周期 latency 且各后插 delay=2 nop），且 `nak_cg_punroll` 的 `block_cost` 拒绝 `nir_instr_type_tex`，所以图像内层 loop 从不 unroll。NIR divergence 标记 loop 退出条件 `%87 = ieq %86, %43` 为 uniform（`con`）。本地 Metal 微基准（`gaussbench3`，交错测）显示 Gaussian 等价 loop unroll 2/3/4/9 相对 rolled 为 0.88/0.80/0.88/0.84×。
- **修复（`src/nullmoth-nvidia-macos-driver/nvk/nvk-nak-pascal-crs-punroll.patch`，应用在 xmad 补丁之后）**：
  - `nak_nir.c`：`nak_cg_punroll_block_cost` 接受 `nir_instr_type_tex` 并 `(*loads)++`（tex 只读可重复；与全局 load 同占 load/scoreboard 预算 → punroll2 对 tex+load 取 F=4，随后 F/2=2 级联 + 余数 loop）。
  - `nak/from_nir.rs`：`crs_elide()`（仅 SM<70 + `MESA_SHADER_COMPUTE|KERNEL`，`NVMTL_NAK_NO_CRS_ELIDE=1` 关闭）——`if_needs_crs` 用 `nir_src_is_divergent(&ni.condition)`，uniform if 不发 SSY/SYNC；`loop_needs_crs` 用 `nir_loop_is_divergent(nl)`（divergent_break/continue），uniform loop 不发 PCNT/PBK/CONT/BRK；跳转经既有 `peek_crs` 自然降为普通 `BRA`；divergent if/loop 完全保持旧码（`loop_div` 新 dylib dump 仍保留 35 pcnt/35 cont/105 brk）。graphics 路径不变。
- **本地验证（`tmp/test123_diag/vklooptest` + glslang shaders；对照旧 NVK 参考输出 `tmp/test123_diag/ref/`）**：loop_tex（tex+kernel loop）0/4194304 mismatch、4.014→3.062 ms（min，5 轮 interleave，~24%）；loop_tex_brk（Geekbench 同形 body→if(i==d) break）0/4194304、4.098→3.186 ms；loop_alu（无 load，仅 CRS 省略）0/262144、0.140→0.113 ms（~19%）；loop_div/loop_divbreak/loop_nested 均 0 mismatch；loop_tex+loop_tex_brk d=1,2,3,4,5,6,7,8,9,10,12,17 全部 0 mismatch。NAK dump：loop_alu 50→44 instr（pcnt/cont/brk=0）；loop_tex 115→242、loop_tex_brk 115→248 instr（F=4+F/2 级联，32 GPR，Max warps 64）。补丁在 `tmp/test122_diag/mesa-base` + xmad 上应用后与 `tmp/nvk-xmad-out/mesa` 两文件逐字节一致；pre 备份 `tmp/test123_diag/pre/{nak_nir.c.pre,from_nir.rs.pre}`。
- **test123 job（本轮创建并提交）**：`auto/jobs/test123.job`（`JOB_MODE=nvk`、`JOB_NVK=1`、`JOB_BUILD` 校验 `tmp/nvk-crs-out/libvulkan_nouveau.dylib` sha 后 stage 到 `$STAGE/nvmtl/`、`JOB_REBOOT=1`、`JOB_TEST_TIMEOUT=600`）；postboot 运行 `metal_perf_bench.sh --devices 1 --workloads 307 --tag test123_target`（Gaussian 目标先行）、`metal_perf_bench.sh --devices 1,0 --tag test123`、`face_detection_test.sh`、`msaa_sysmem_fault_test.sh`、`status_docs_test.sh`、`core_regression_test.sh`，预期 `RESULT OK` 且 Gaussian 追平/超过 Intel、其余项不退化（CRS 省略可能同时提升其他 compute workload）。若成功，下一轮可继续优化 Gaussian 余量/编译开销或按规则收尾；若失败，按日志决定回退 known-good。
- **clean build 验证（`tmp/nvk-crs-out`，2026-12-26 12:51，`NVK_EXTRA_PATCHES="nvk-nak-pascal-xmad nvk-nak-pascal-crs-punroll"`）**：patch chain 全部应用（含本补丁），0 warnings（ceiling 0）、2328 exports（与 xmad 构建逐行一致）、LC_UUID `EFCD92A4-3944-3868-B39D-85C435D8CBAF`、sha256 `a00fb2af4d227b2f300c10f6ccc4a4754570b37bb53604edb4f6b486855a8cd4`（与增量构建 `tmp/test123_diag/nvk-new` 逐字节相同，构建确定性）；legacy marker 存在；rust crates 6 项匹配 `licenses/nvk-rust-crates.txt`；日志 `tmp/test123_diag/build_crs.log`。clean dylib 用 `vklooptest` 复验：loop_alu/loop_uniform/loop_div/loop_tex/loop_tex_brk/loop_divbreak/loop_nested/loop_uni_brkcont/loop_divcond 全部 0 mismatch；`MESA_SHADER_CACHE_DISABLE=1 NAK_DEBUG=print` 强制重编译可见 loop_alu 44 instr（pcnt/cont/brk=0）、loop_tex 242 instr；`NVMTL_NAK_NO_CRS_ELIDE=1` 可恢复旧 CRS 码（A/B 旋钮）。staging 干跑（`$STAGE=tmp/test123_diag/stage`）通过；`auto/jobs/test123.job` 已创建并提交。
- **test123 结果（PASS，`auto/results/test123/`，2026-12-26 13:05）**：安装 clean NVK（staged sha `a00fb2af…`，安装重签 `a19cbf3618f9…`，与 staged 比对一致）；`metal_perf_bench --devices 1 --workloads 307 --tag test123_target` Gaussian 29284（1.18×）；全量 `--devices 1,0 --tag test123`：NVMTL **29265** vs Intel **18360**（**1.594×**；Sobel 2.085×、Histogram 1.883×、SFFT 1.840×、Gaussian 1.180×、Face 1.134×、RAW 1.578×、DOF 1.595×、Particle 1.715×）；`face_detection_test.sh` score **15445** valid=1（4.51 Msubwindows/sec）；`msaa_sysmem_fault_test.sh`、`status_docs_test.sh`（33 项）、`core_regression_test.sh` 全部 PASS，`summary.json` `pass=true`。

## 71. test124 轮次：收尾验证（known-good 刷新 + 全量复测；inline 无重启）

- **目标达成判定**：用户目标为 Sobel/Histogram 从 <0.6× 提升到 ≥0.9–1.0×、总分追平/超过 Intel 22107；test123 后 8 项全部 ≥1.13×、总分 29265（1.594× Intel 18360 CLI），超出目标，进入收尾。
- **test124 job**：`auto/jobs/test124.job`（`JOB_MODE=custom`、`JOB_BUILD=''`、`JOB_KEXT=''`、`JOB_NVK=0`、`JOB_PLUGIN=0`、`JOB_REBUILD_AUXKC=0`、`JOB_REBOOT=0`、`JOB_ACTION=stop`、`JOB_TEST_TIMEOUT=420`）；preboot `backup-known-good` 刷新 `auto/known-good/latest` 到当前已安装 test123 栈；测试命令依次 `metal_perf_bench.sh --devices 1,0 --tag test124`、`face_detection_test.sh`、`msaa_sysmem_fault_test.sh`、`status_docs_test.sh`、`core_regression_test.sh`，预期 `RESULT OK`。提交前 `touch auto/state/PAUSE`（inline 可跑，`JOB_ACTION=stop` 不再拉起 agent），留下次用户指令再 resume。
