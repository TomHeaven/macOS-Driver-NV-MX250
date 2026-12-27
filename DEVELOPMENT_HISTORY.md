# NVIDIA MX250（GP108）驱动开发全过程总结

> 更新时间：2026-12-27
> 当前状态：**test174 PASS，路线图 s1–s6 全部完成（100%），自动化已按规则 PAUSE**
> 机器：Huawei MateBook X Pro 2020，macOS 15.7.5（Darwin 24.6.0），Intel Iris Plus Graphics 655/UHD 620 + NVIDIA MX250（GP108M，`10de:1d52`，2GB VRAM，displayless 3D controller）

关联文档：

- [README.md](README.md)：环境、构建、自动化、测试命令与恢复方法
- [NVIDIA_CAPABILITIES.md](NVIDIA_CAPABILITIES.md)：能力矩阵、限制、各测试里程碑索引
- [auto/TODO.md](auto/TODO.md)：完整开发日志（§0 当前目标，§68–§118 最近轮次）
- [auto/roadmap.json](auto/roadmap.json)：最终路线图与证据
- [auto/NVCODEC_REPORT.md](auto/NVCODEC_REPORT.md)：NVDEC/NVENC 结论与 Apple VideoToolbox 基准
- [auto/VIDEO_EFFICIENCY_PLAN.md](auto/VIDEO_EFFICIENCY_PLAN.md)：视频效率两条线方案与结果
- [auto/state/AGENT_NOTES.md](auto/state/AGENT_NOTES.md)：逐轮 agent 诊断与实现记录
- `auto/results/<job_id>/`：各测试结果、日志与报告
- `src/nullmoth-nvidia-macos-driver/nvk/`：可复现 NVK/NAK 补丁链

---

## 1. 最终架构与设计边界

```text
应用（PowerPoint / Chrome / Geekbench / MPS 等）
  → Metal API（NVMTLDriver.bundle / libnvmtl_translate.dylib）
  → Metal → Vulkan 翻译（Rust metal2vulkan fork）
  → legacy NVK（libvulkan_nouveau.dylib，Mesa 90a959eb + nvk-legacy-rm + patch chain）
  → NAK Pascal SM61 代码生成
  → NVRMLegacy（610→387 ABI 桥 + 对象/VA/DMA/host memory 管理）
  → NVIDIA 387.10.10.10.40.140 Legacy RM（NVDAStartupWeb / NVDAResmanWeb / GP100HAL / GM100HAL）
  → MX250 GP108M
```

显示路径始终由 Intel iGPU + WindowServer 负责：NVIDIA 只作为**离屏 Metal/Vulkan 加速与计算设备**，结果经 IOSurface/系统内存交给 WindowServer 显示。

**硬件边界（已确认）**：

- 显示引擎被 fuse 关闭（displayless/floorswept），不能点亮 NVIDIA framebuffer，也不能通过 NVIDIA 输出内屏/HDMI；
- MX250 GP108M SKU **硬件无 NVDEC、无 NVENC**（NVIDIA 官方矩阵 `MX150 > MX330` Total NVDEC=0/NVENC=0；运行时 PTOP 表无 dtype 0x10/0x0e；387 RM 移除 NVDEC class 是正确行为）；
- Pascal 无 Tensor Core / RT Core / AV1 硬件；
- legacy 387 RM 无 PM 实现（NVAccel/NVRMLegacy PM 符号 0），**S3 睡眠/唤醒不支持**；
- 现代 macOS 无 NVIDIA CUDA/OpenCL 驱动接入，NVIDIA 原生 OpenGL 加速未提供。

系统引导方面：内部磁盘 EFI 已由用户要求手动替换为 U 盘 EFI 的 **OpenCore-Mod 1.0.7** 多系统配置，保留内盘 `EFI/Microsoft`（Windows）与 `EFI/deepin`（Deepin），并显式设置 `ACPI->Quirks->EnableForAll=false`、`Booter->Quirks->EnableForAll=false`、`Misc->Boot->SkipCustomEntryCheck=true`、`UpdateSMBIOSMode=Custom`、`CustomSMBIOSGuid=true`，使 ACPI/Booter/SMBIOS 注入仅对 macOS 生效。**自动化脚本本身不得修改内部 EFI**；EFI 的 OpenCore-Mod 配置由用户手动维护。

---

## 2. 最终结果速览

### 2.1 Metal 性能（Geekbench 4.3.1 Metal Compute）

| 对比 | MX250 分数 | 说明 |
|---|---:|---|
| 用户最初实测（`MX250 benchmark.gb4`） | 18405 | vs Intel 22107（0.833×） |
| 本地 CLI 优化前基线（test121） | 18083 | vs Intel 20349（0.889×） |
| 第二轮优化起点（test126 repeat3 中位数） | 29472 | vs Intel 22182（1.329×） |
| **最终（test174 repeat3 中位数）** | **34269** | **8 项 valid=1，CV 0.74%，range 1.39%** |

- 相比用户最初基线：**+86.2%（1.86×）**
- 相比本地 CLI 基线 test121：**+89.5%（1.90×）**
- 相比第二轮优化起点 test126：**+16.3%（1.16×）**
- 与 Intel 最近同轮对比：test170 33948 vs 22064 = **1.539×**；test155 33771 vs 21860 = **1.545×**（test174 只测 MX250 设备，Intel 未同轮配对）
- test174 最终中位数分项：Sobel 37729、Histogram 36898、SFFT 5547、Gaussian 36832、Face 14281、RAW 191268、DOF 80188、Particle 29843；全部 `valid=1`
- 最终 `factory_sum` 3.078 s、完整流程 elapsed 约 48–50 s；空闲温度 55–58 °C，负载 GPU 温度 59–60 °C

### 2.2 稳定性与回归

- test174 full regression tier：**14/14 步 PASS，462 s**
  - power：read-only 温度/电源快照，PreventSystemSleep=0、PM 符号 0
  - fast：status_docs、core_regression、face_detection、msaa_sysmem_fault
  - compat：metal3_features、indirect_compute、mps_corpus **42/42**
  - stress：pool_idle、pressure_reclaim、xproc_reclaim、core_stress、lifecycle_stress（并发编译、SIGKILL/SIGTERM）
  - perf：repeat3，8 项 valid=1、CV 0.74%、无 fault
- 无新 Kernel panic、无 NVMTL fault dump、无新 `.ips` 崩溃报告
- test174 后自动化 PAUSE，无 pending job，headless Claude 已停止

### 2.3 当前 known-good 栈（test174）

- `NVRMLegacy`：`2a2f64e38beb8cc1148547f635d83fd0de11ec837a4413f69645f1f32e564afb`
- `NVAccel`：`64000b74ba8f4158e55d43b80f6a043d22b336ee11b3efaa4b0d03523ae6cb5b`
- `libvulkan_nouveau.dylib`：`8924e158890820be24bf59d642961a3065dd85e00418c5c91d155f5f75873379`
- `NVMTLDriver`：`1c38eaac1b17df8dc96fa6c0bea8cd561820d85b114759cf2fc4978e25b2a1bc`
- `libnvmtl_translate.dylib`：`68a1b8dc7e03e4e0fcce48ac7f230af658251ae4e1db98968bb4a2e44edef7a7`

---

## 3. 开发全过程时间线

### 阶段 0：硬件确认与平台准备（test1–12）

- 确认 MX250 为 GP108 / PCI `030200` 3D controller，显示引擎 fuse 关闭（displayless/floorswept）；寄存器返回 `0xBADF1301`；提取 VBIOS；
- 准备 OpenCore-Mod 1.0.7、SMBIOS/WhateverGreen、自动登录测试环境；
- **关键决策**：放弃“点亮 NVIDIA framebuffer”路线，转向“离屏 Metal/IOSurface 加速”路线。

### 阶段 1：387 Legacy RM 内核套件（test7–15）

- 引入 NVIDIA 10.13 Web Driver 387.10.10.10.40.140 的 RM kexts（NVDAStartupWeb、NVDAResmanWeb、NVDAGP100HalWeb、NVDAGM100HalWeb）与 NVRMLegacy 桥；
- 打通 AuxKC 构建/签名/发布流程与 KextPolicy 同步；
- RM `rmStart`/`osInit` 成功；
- 识别并绕过 RM 与 610 头文件之间的 ABI 差异（调用方预选 handle、`GPU_GET_NAME_STRING` 132B 旧布局、GR info 索引偏移 -3 等）。

### 阶段 2：自建工具链、legacy NVK 与 NVAccel/NVMTL 桥（test14–37）

- 本机自建 x86_64 macOS 15 工具链：LLVM 22.1.8 + Clang、SPIRV-Tools、SPIRV-LLVM-Translator 22.1.9、Rust 1.100、bindgen/cbindgen、glslang、meson/ninja；
- 基于 Mesa `90a959eb` + 3.1 patch chain + `nvk-legacy-rm` 编出 `libvulkan_nouveau.dylib`；
- NVAccel headless IOAccelerator 与 NVMTLDriver.bundle 加载 legacy NVK；
- 修复 `NVRMLegacy` 610→387 对象/控制翻译：`FERMI_VASPACE_A`、`NV_CHANNEL_ALLOC_PARAMS` 128B 布局、TSG 8B 参数、VA 注入、classlist/分配/control 翻译；
- 首次离屏 Metal 计算（test28）与渲染 + IOSurface 回读（test28）；
- 解决 Chrome/WebGL 深度模板 `pte_kind` 问题：387 RM 对 depth/stencil 传 `NVOS32_TYPE_STENCIL` 返回 `0x1f`，改为 `NVOS32_TYPE_DEPTH` 后 `0x2a/0x11/0x46` 均被接受；
- 通用 per-app 启动器 `nvmtl_force`/`nvmtl_run`，Chrome `--gpu-launcher`、PowerPoint 注入路径、窗口呈现、双屏 HDMI 投影（test37）；
- 设备身份/统计完善：`NVIDIA GeForce MX250`、ROM `86.08.40.00.73`、VRAM 2 GiB、iStat 利用率/温度/内存统计。

### 阶段 3：日常应用、PowerPoint 视频与稳定性（test38–118）

- **对象表/连接配额**：45 页 PPTX 打开时 per-connection 1024 对象耗尽；扩展并动态化对象表（`fObjs`/`fVirts`/`fDmas` 动态堆表，初始 1024/256、按需倍增至 65536），test75/76/99 补充服务级表动态化与诊断；
- **headless 60 s 等待**：原 `headlessCheck` 等待不存在的 `NVRMDisplay` nub 到 60 s；改为检测其他 GPU 已显示桌面且无 NVIDIA 显示栈后提前恢复 6 s（test45/46），最终 test171 缩短到 2 s；
- **PowerPoint 旧帧回退**：根因是 PowerPoint 将放映帧写入单平面 3000×2000 IOSurface 的 private image，并在 copy-out/写入前即报告 Scheduled；默认 mode 3 只延迟双平面 NV12。修复：`nvmtl_schedule_policy.h` 将 PowerPoint 归入 mode 1（surface write 后再报 Scheduled），0 回退/30 fps（test40–42）；
- **视频帧路径优化**：`VK_EXT_external_memory_host` 主机页零拷贝（含 `NV_ESC_REGISTER_FD`、NVOS02 `ownerConn`、只读页 `kIODirectionOut`、IOSurface 分配大小向上取整）、async surface upload、blit→surface 融合、fresh surface 延迟上传、host-pages 导入缓存按物理内存/16 自适应、管线/元数据缓存；
- **翻页/VRAM 管理**：MSAA 池、小/大图像池、tiled 图像块 VA 复用、VRAM 预留护栏；修复 VRAM 满时 8× MSAA/private placement heap spill 到 4 KiB sysmem 导致 channel fault/device lost（test100/101）；修回池块重构回归（test102）；45 页 deck 45/45 按序、dwell median ~2.0 s、0 NVMTL 错误、无崩溃；17→18 ~3.3 s 确认为 PowerPoint Core Image/GIF，非驱动瓶颈；
- **NVK VA cache**：全 VA 注册表 + 绑定转换持锁 + forget_mem 清理 live/parked 绑定 + 陈旧 unbind 清除后重映射（test71–73/90），修复 multi-bind/释放-绑定竞争；
- **NVDEC/NVENC 重新立项与最终判定**：test106–115 只读静态/寄存器分析 + 运行时 PTOP 实测 + NVIDIA 官方矩阵确认 MX250 SKU 无 NVDEC/NVENC；保持 NVMTL NVDEC 默认关闭，改用 Apple VideoToolbox on Intel UHD 620 Quick Sync（H.264/HEVC 720p–4K 解码 82–267 fps，H.264 NV12 编码约 224–239 fps）；HEVC 编码宿主 `metalId for IG` 断言按 host-flake 处理；
- **自动化体系**：LaunchAgents、受限 root helper `/usr/local/sbin/nvauto-root`、job → preboot → 安装 → AuxKC → 重启 → postboot → 测试 → 结果/known-good → headless Claude 闭环；Wi-Fi 自愈；状态面板；自动化停用/系统恢复文档。

### 阶段 4：Geekbench Face Detection 0 分修复与第一轮 Metal 计算优化（test119–124）

- **Face Detection 0 分（test119）**：根因不是 CUDA，而是 AIR 翻译失败：
  - `sum_horizontal`/`sum_vertical` 的循环指针 phi 交换线程组指针 `temp_a`/`temp_b`；
  - `temp_b` 无直接 GEP，opaque `ptr addrspace(3)` 回退成 Workgroup i8；`resolve_result` 把 `phi ptr addrspace(3)` 解析成 `LlType::Ptr(0)`；嵌套构造报 `owned OpPhi incoming type does not match`，relooper 报 `non-spillable-demote`；
  - 修复：`pointer_pointees.rs` 线程组指针网络 union-find 统一访问类型；`relooper.rs` 循环指针 phi selector lowering（i32 selector 变量 + `OpSelect` 叶子指针）；`nvmtl_vk.c` 启用 Vulkan 1.1 `variablePointersStorageBuffer`/`variablePointers`；
  - 结果：Face Detection 从 0 → 10384+，valid=1，后稳定约 14k，test174 为 14281；
- **第一轮 Metal 计算性能**：
  - 初始 18405 vs Intel 22107；根因定位到 SM61 32-bit `IMUL/IMAD` 走 ~86 周期慢路径（约 10 G lane-ops/s，而 FFMA ~600–770 GFLOPS）；
  - test122：`nvk-nak-pascal-xmad.patch`（SM61 32-bit imul/imad → 3×XMAD；`has_imad32` sm≥50）；
  - test123：`nvk-nak-pascal-crs-punroll.patch`（NAK tex punroll F=4 + SM<70 compute uniform if/loop CRS 省略）；
  - test124：收尾复测、known-good 刷新；SAT 阶段达到 28121–29265，全部 valid=1；
  - test121–124 之后用户要求继续“通用性 × 收益优先”的第二轮优化。

### 阶段 5：通用性优先的自动化优化（test125–174）

#### s1 基准稳定化

- test126：`metal_perf_bench.sh` 支持 `--repeat/--settle/--cache-mode/--dispatch-time/--noise-threshold/--require-noise`，输出 schema v2（median/mean/stdev/CV/range/MAD 离群值、环境快照、dispatch 汇总）；重复基线 CV 0.7%，确定 <5% 噪声阈值。

#### s2 通用编译/管线/翻译开销优化（test135–152）

面向所有经 NVMTL 使用 NVIDIA 的 Metal App，不依赖特定 shader：

- test136：>4 MiB Managed shadow 改 mmap + host import（32 MiB 创建 152.3→67.9 ms）
- test137：首个 host buffer-pool 块自适应 1 MiB（首 pipeline 315.8→118.7 ms）
- test138–139：descriptor pool 首块 256 sets 自适应 + 后续渐进（每进程省 55–65 ms）
- test140：dummy 图像绕过 image pool
- test141：shader_heap VA 4 GiB→256 MiB（create+destroy 4.9→0.49 s）
- test142：NVK 弱导入消除（dlopen 433–683→7–15 ms）
- test143：translator tag 摘要缓存（130→8 ms）
- test144：>4 MiB host-visible buffer（Shared/staging）host import（40 MiB Shared 146–181→68–95 ms；上传 179→83 ms）
- test145：NVK fence wait yield-poll（1.36→0.12 ms）
- test146：bindless heap 131072→16384（prefill 16.1→2.1 ms）
- test147：compute pipeline state cache（325→27 次真实创建，命中约 9 µs）
- test148：日志 `FILE*` 复用 + 小 AIR memo
- test149：replaceRegion 异步上传 + 有界 staging 池（2357→738 ms）
- test150：compute encoder tgmem 数组化 + threadgroup-only variant key（setter 11→0.3 µs；dispatch 36.7→22.4 µs）
- test151：并行主机拷贝/清零（replaceRegion 743→398.6 ms；newBufferWithBytes 325→261 ms；newBufferWithLength 378→345 ms；pcopy 明显改善）
- test152：pcopy/cpipe 等测试断言收尾；s2 完成，转入 s3

**结果**：test126 29472 → test155 33771（约 +14.6%），同时通用启动/创建/上传开销大幅下降；Geekbench 完整 elapsed 由 ~52 s 降到 ~48–50 s。

#### s3 Metal 4 / 特性兼容性与 MPS/AIR 语料（test152–162）

- test153：建立 `mps_corpus_probe.m` + `mps_corpus_test.sh`（25 个 MPS 算子）；修复 `MPSImageHistogram` workgroup GEP 双重基址偏移（`gep_provenance.rs` composed helper 重复应用 provenance，导致 `lid+(lid+i)`）；
- test154：Metal 3 特性回归 4/4（binary archive、dynamic library、function pointer/visible function table、sparse texture）；修复 sparse texture unmap `nvRmApiUnmapMemoryDma 0x33 -> device lost` 与 sparse capability 一致性；
- test155：MPSMatrix LU/Cholesky + 4 字节 SSBO 偏移修复（`nvk-ssbo-align-4.patch` + 插件动态读取 `minStorageBufferOffsetAlignment`）；MPS 语料扩至 34/34；
- test156：新增 `nvk-nak-pascal-predload.patch` 修复 NAK `sm50.rs:2644 assert self.pred.is_true()`（NDArrayVectorMatrixMultiply_5_8）；但新增 ndarray 用例超时导致 job FAIL；
- test157：修复 linked MPSNDArray AIR 冷翻译超时/类型错误（`owned IAdd operands do not match result type`），MPSNDArray matmul 通过；
- test158：恢复与诊断（无驱动改动）；
- test159：translator 文本级 reachability pruning（AIR normalize/parse/reflection 前裁剪不可达函数），降低通用冷翻译/反射开销；
- test160–161：MPSGraph 语料（matmul/FFT/conv2d/maxpool/reduce_sum/softmax/relu+transpose）扩至 42/42，修复 nvconv cooperative-matrix candidate skip、测试/文档问题；
- test162：indirect compute 支持 `MTLIndirectCommandBuffer concurrentDispatchThreads` + per-command threadgroup memory，回归通过；
- 限制：Metal 4 源码层缺口（`MTL4 dispatchThreadsWithIndirectBuffer`、MTL4 `setImageblockWidth`/`setColorAttachmentMap`、queue sparse mappings、suspension/resume）需要 macOS 26 + 新 SDK，在 macOS 15.7.5 + 14.4 SDK 下 `NVMTLMetal4_stub.m` 替换，记录待将来平台验证；Tensor/RT/AV1/NVDEC/NVENC 不做。

#### s4 资源管理、稳定性与长时压力（test163–169）

- test163：NVRMLegacy map/host-import 表动态扩容（`kMapInit=1024→kMaxMaps=16384`、`kHostInit=256→kMaxHostMem=4096`，普通用户 3/4 配额）；ioreg `mapCap/hostMemCap/mapLimitHits/hostMemLimitHits/growFails` 与 75%/90% 高水位日志；新增 `core_stress_test.sh`；
- test164：图像/MSAA/大图像池 parked 空块后台 idle reaper（默认 30 s，大小上限 64/192/256 MB），空闲 App 不再长期占 VRAM；
- test165–166：VRAM 压力下优先回收 parked image/MSAA/large/private 池块（`NVMTL_NO_PRESSURE_RECLAIM=1` 对照），避免直接回退 sysmem；修复测试控制组断言问题；
- test167–168：Darwin 通知跨进程 VRAM 压力回收（其他进程可触发回收空闲块）；修复 xproc 测试断言；
- test169：并发生命周期压力 + 异常退出清理（4 线程 × 6 轮、并发 unique shader compile、多 wave、SIGKILL/SIGTERM、表回基线），全 PASS；
- 保护约束：不恢复 tiled 图像 spill 到 sysmem 等已知不安全路径。

#### s5 剩余高通用 NAK/Translator 代码生成（test170–171）

已完成 12 个 Pascal NAK 补丁（形成最终 45-patch NVK chain）：

- `nvk-nak-pascal-xmad.patch`：SM61 32-bit imul/imad→3×XMAD
- `nvk-nak-pascal-crs-punroll.patch`：tex punroll F=4 + SM<70 compute uniform if/loop CRS 省略
- `nvk-nak-pascal-addr-fold.patch`：punroll 仿射 load 偏移折叠
- `nvk-nak-pascal-imad-fuse.patch`：单使用 imul+iadd→imad（不复制共享乘法）
- `nvk-nak-pascal-load-hoist.patch`：NIR 只读 load 依赖重排（compute/kernel）
- `nvk-nak-pascal-immhoist-cond.patch`：条件块 imm 提升
- `nvk-nak-pascal-mulhi.patch`：SM50–69 `umul_high` 4×XMAD + ALU
- `nvk-nak-pascal-jumpthread.patch`：SM<70 CRS-aware `opt_jump_thread`
- `nvk-nak-pascal-mulu16.patch`：u16 乘法特化
- `nvk-nak-pascal-xmad-imm16.patch`：XMAD imm16 + 单侧 16-bit 常量 2-XMAD
- `nvk-nak-pascal-predload.patch`：谓词 load 降级（`OpLd`+`OpSel`）
- `nvk-nak-pascal-lea.patch`：SM50–69 `ISCADD/LEA` 融合（test170，通用地址计算）

低通用 workload 特化（affine load fold 仅 2 kernel、sdiv-pow2 clamp 仅 3 处、convolve par_copy、test135 if-conversion 等）按通用性×收益原则暂缓。

#### s6 启动延迟、功耗、构建与测试效率（test171–174）

- test171：legacy RM headless `MetalPluginName` 恢复 **6 s→2 s**（legacy RM 识别：PCI 无 `nvrm-probe` + NVRMLegacy client；保留 6 s 兜底）
- test172：PTOP 遥测去抖（变更判定排除每 250 ms 变化的 TSENS；只发布真实 PTOP 状态变化，保留 600 次扫描预算）
- test173：canonical 45-patch NVK chain + `NVK_INCREMENTAL=1` 增量构建缓存（`build/nvk_inc.py` + state manifest + subproject crate cache；同链增量 10.5 s，改一处约 4 步编译）
- test174：`scripts/regression_tiers_test.sh` 分层回归（fast/compat/stress/power/perf/full）；full 14/14 步 PASS，462 s；read-only 温度/电源快照（idle 55–58 °C、PreventSystemSleep=0、PM 符号 0）；最终 perf median **34269**，CV 0.74%，8 项 valid=1，无 fault
- 路线图 s1–s6 全部 done，自动化按规则 PAUSE。

---

## 4. 关键问题与正确解决思路

| 问题 | 根因/证据 | 正确的解决思路 | 代表测试 |
|---|---|---|---|
| 显示引擎不可用 | GP108 display engine fuse 关闭，寄存器 `0xBADF1301` | 不点亮 framebuffer；改为离屏 Metal + IOSurface 回读，Intel 负责显示 | test1–12、test28 |
| 387 RM 与 610 ABI 不兼容 | 旧 RM handle/字符串/GR info/TSG 布局不同 | 在 NVRMLegacy 做精准翻译与兼容层，逐项静态核对布局 | test14–25 |
| 启动后 60 s 才出现 NVIDIA Metal 设备 | headless 等待不存在的 `NVRMDisplay` nub | 无显示栈检测 + 其他 GPU 已显示桌面；6 s→2 s，保留兜底 | test45/46、test171 |
| 45 页 PPT 打开崩溃 | per-connection 对象表 1024 耗尽；VRAM 写时分配/池问题 | 对象/虚拟/ DMA/ map/hostMem 动态表 + 高水位诊断；池化与护栏 | test38/40/75/76/163 |
| Chrome 深度/模板纹理失败 | 387 RM 不接受 `NVOS32_TYPE_STENCIL` | 改传 `NVOS32_TYPE_DEPTH` 并核对 pte_kind 返回 | test37 |
| PowerPoint 旧帧回退 | 单平面 surface private image 在 copy-out 前报 Scheduled | `nvmtl_schedule_policy.h` 对 PowerPoint 用 surface-write-publish 后报 Scheduled（mode 1） | test40–42 |
| 视频卡顿/帧间隔 | 每帧 RGBA 上传 + 同步 readback + 重复分配 | host 页零拷贝、异步上传、blit→surface 融合、图像池、管线缓存、导入缓存 | test53–89 |
| 页面切换 2–3 s / crash2 | MSAA/大图像/小图像池缺失；tiled sysmem spill | MSAA/大/小/tiled 池 + 128 MB VRAM 预留 + 禁止 tiled spill；VA 缓存 | test70–102 |
| NVK VA cache 崩溃/旧绑定 | multi-bind/释放-绑定竞争 | 全 VA 注册表 + 持锁转换 + forget_mem 清理 + 陈旧 unbind 重映射 | test71–73/90 |
| NVDEC/NVENC 是否可启用 | GP100HAL 静态表有 NVDEC class；运行时 PTOP 无视频引擎；NVIDIA 矩阵 MX150>MX330=0 | 先证伪硬件：静态表 + 只读 PTOP + 官方矩阵 + 外部佐证，最终定论 SKU fuse 关闭；保持默认关闭改用 Intel Quick Sync | test106–115 |
| Geekbench Face Detection 0 分 | 循环指针 phi 交换 + opaque ptr 类型统一失败 + relooper cyclic phi | translator 指针网络 union-find 类型统一 + relooper selector lowering + Vulkan 1.1 variablePointers | test119 |
| SM61 整数乘法性能差 | 32-bit IMUL/IMAD 走 ~86 周期慢路径 | 用 3×XMAD 序列实现 32-bit 乘法/乘加；后续 mulhi/u16/imm16/LEA 等通用扩展 | test122–134/170 |
| Gaussian/tex loop 慢 | NAK loop 每迭代 pcnt/ssy/bra/sync；tex loop 不 punroll | SM<70 compute uniform CRS 省略 + tex partial-unroll + jumpthread | test123/132 |
| 完整 benchmark 提升有限 | 单 kernel 特化收益递减，编译/创建开销大 | 转向通用性×收益：编译/管线/翻译缓存、启动与资源开销优化 | test135–152 |
| MPS/Metal 3 兼容缺口 | histogram GEP 双重基址、sparse unmap、predload、MPSNDArray 冷翻译等 | 建 MPS/AIR/Metal3 语料 + 逐项根因修复（translator/NVK/plugin） | test153–162 |
| 高 VRAM 压力/长时稳定性 | 表上限固定、parked 池块不释放、private sysmem 回退 | 动态表 + idle reaper + 单/跨进程 VRAM 回收 + 生命周期/异常退出压力 | test163–169 |
| 启动/遥测/构建效率 | headless 6 s、PTOP 每秒重发布、NVK clean build 10+ 分钟 | legacy 2 s 恢复、PTOP 去抖、增量构建缓存、分层回归 | test171–174 |
| OpenCore 多系统/注入隔离 | 内盘 EFI 需同时引导 macOS/Windows/Deepin 且注入只影响 macOS | OpenCore-Mod 1.0.7；保留 Microsoft/deepin；`EnableForAll=false` + `UpdateSMBIOSMode=Custom`/`CustomSMBIOSGuid=true` | 手动 EFI 替换校验 |

---

## 5. 走过的弯路与教训

1. **试图让 NVIDIA 显示引擎/ framebuffer 工作**
   本机显示引擎 fuse 关闭，早期方向不可行。教训：先做硬件能力确认，再决定路线；displayless device 应聚焦离屏加速。

2. **尝试强行启用 NVDEC/NVENC**
   静态 GP100HAL 表确实包含共享 GP108 的 NVDEC class `c2b0`/engine `0x8f99e100`，容易误判为“只差 class 过滤”；于是花了 test106–115 多轮静态/运行时寄存器分析。最终通过 PTOP 只读实测、NVIDIA 官方矩阵（MX150>MX330 Total NVDEC=0）和外部佐证确认 **MX250 SKU 制造时 fuse 关闭**，无法通过 RM/驱动补丁恢复。教训：硬件能力必须同时看“硅片参考表”和“本 SKU 运行时枚举/fuse 表”，不要用强制 BSP/BIND 绕过存在性检查。

3. **在 live kernel 上跑裸 RM 对象/通道探针的两次 kernel panic**
   test103 的 raw `bindprobe` 在退出时触发 `NVRMLegacyClient::clientClose -> NvRmFree -> NVDAResmanWeb` 的 `kfree` panic；test104 的旧版 `bind_engine_guard_probe` 即使 BIND 被本地拒绝，仍因退出时销毁裸 channel/ctxdma/memory 对象图而 panic。教训：**禁止在 live kernel 上创建/销毁未受护栏的原始 RM 对象图**；只允许已审查探针（root-only、带 `*_inflight` 标记、白名单校验）；只读静态分析优先。随后 NVRMLegacy BIND 白名单 + root-only guard probe + 自动化 inflight 防重试/暂停机制将风险收敛。

4. **把 IMUL 改成 IMAD 认为能加速**
   实测两者都走 Pascal SM61 慢路径（~10 G lane-ops/s）；真正的解决思路是用 **3×XMAD** 合成 32-bit 乘法/乘加。教训：不要只按“指令名字/直觉”优化，要用微基准测真实吞吐。

5. **只看单次 Geekbench 分数/追特定 workload 微优化**
   第二轮早期做了大量局部 kernel 优化（addr-fold、immhoist、load-hoist 等），静态周期明显下降，但完整 Geekbench 中位数长期在 28.8–29.6k 波动，收益递减。后来按用户要求重排为 **通用性 × 收益优先**，把重点转向编译/管线/翻译/启动开销（test135–152），才把最终分数推到 34.3k。教训：优先做所有 App 都受益、可测量且低风险的通用路径；对单 workload 特化要设置门槛（如 71-kernel corpus 受影响数量/收益证据）。

6. **把 PowerPoint 17→18 的 3.3 s 当成驱动 bug 追**
   定位为 PowerPoint 的 Core Image 串行渲染 + 动画 GIF（Intel 也 ~2.4 s），不是驱动缺陷；后续以 45/45 页按序、dwell ~2.0 s、0 错误作为验收并停止无意义优化。教训：先用 Intel 对照和分阶段时间线确认瓶颈归属，再决定是否继续。

7. **试图实现 S3 睡眠/唤醒**
   legacy 387 RM 没有 PM 符号，唤醒后无法恢复，最终确定为不支持；只保留自动化显示防呆（caffeinate）和空闲温度检查。教训：硬件/旧栈缺失的能力不要用高风险 hack 硬补。

8. **不稳定的绝对时间断言造成假失败**
   pcopy/cpipe/xproc/pressure/lifecycle 等测试早期用绝对耗时或过窄断言，出现 test151/152/165/167 等 FAIL，但功能/性能本身正常；后改为 `repeat3` 中位数、相对控制组比值、明确失败根因与 host-flake 处理。教训：性能/并发测试要有统计稳定性，区分“驱动回归”和“测试脚本缺陷”。

9. **把“测试断言要求”当成功能问题**
   test156 的 ndarray matmul 用例超时最终是 MPSNDArray 冷翻译/类型问题（test157 修复），而非 predload 修复无效；test160 等也有测试/文档侧问题。教训：按日志/最小复现拆分“驱动失败/测试脚本失败/宿主 flake”。

10. **试图把设置 App/真实 App 覆盖继续作为优化目标**
    自动化后期按用户要求移出 PowerPoint/HDMI 与设置 App/真实应用覆盖，集中做驱动通用能力；设置 App 仅在需要时独立维护。教训：路线图要围绕当前用户目标收缩范围，避免资源分散。

---

## 6. 可复用的正确方法论

1. **先证硬件能力，再写驱动**：静态表/寄存器/官方矩阵/运行时 PTOP 多方交叉；对 fuse/displayless/NVDEC 等先下确定性结论。
2. **只读优先、最小改动、可回滚**：高风险 RM 状态不做裸探针；每次只提交 1 个 job；preboot 自动备份 known-good；失败可 `rollback-known-good`。
3. **先测量、后优化**：`metal_perf_bench --repeat 3 --settle 10` 中位数/CV/离群值；`NVMTL_DISPATCH_TIME=1` 内核级拆分；Intel 同条件基线；冷/热缓存对照。
4. **正确性优先于性能**：每项 NAK/translator 修改都做 71-kernel corpus、微基准逐位/bit-exact、kill switch A/B；Geekbench 8 项 valid=1 是硬门槛。
5. **通用性 × 收益排序**：优先所有 App 生效的编译/管线/翻译/资源管理；低通用 workload 特化设置高门槛或暂缓。
6. **自动化闭环 + 可观测性**：job → 构建校验 → 安装 → 重启 → postboot → 回归 → 结果归档 → 状态面板/agent progress → 下一轮；LaunchAgent/helper/Wi-Fi 自愈/known-good/PAUSE。
7. **文档与回归同步**：`TODO/roadmap/NVIDIA_CAPABILITIES/AGENT_NOTES/status_panel` 一致；`status_docs_test`、`core_regression`、`msaa_sysmem_fault`、`face_detection`、`metal3_features`、`mps_corpus`、`indirect_compute`、`regression_tiers` 分层验证。
8. **安全边界明确**：不修改内部 EFI（自动化）、不绕过 `rebuild_auxkc.sh`、不泄露 WiFi/API 凭证、不移动系统 panic 报告、不注入系统进程、不请求 TCC/AppleEvents 权限。

---

## 7. 自动化与恢复

常用命令：

```bash
cd ~/sys/Nvidia驱动
NV=auto/bin/nvauto
$NV status                  # 当前状态 / pending / helper / PAUSE / iteration
$NV resume                  # 删除 PAUSE（当前已暂停）
$NV submit auto/jobs/<job>.job --run
$NV results [job_id]
sudo -n /usr/local/sbin/nvauto-root rollback-known-good
bash auto/restore_system.sh # 取消自动化并恢复测试前系统状态
```

当前 `auto/state/PAUSE` 存在；最新 job `test174` PASS，所有路线图阶段 done。恢复时删除 PAUSE 并读取 `auto/prompts/iterate.md` / `auto/roadmap.json` 中的新目标。

关键安全文件与状态：

- `auto/known-good/latest/manifest.sha256`：当前 test174 栈哈希
- `auto/jobs/test125.job`–`test174.job`：第二轮自动化所有 job 记录
- `auto/results/test174/`：最终 full regression 与性能结果
- `auto/state/AGENT_NOTES.md`：每轮验收记录
- `tmp/`：诊断、构建树与临时产物（gitignore，不提交）
- `work/`、`dist/`、`test/`：本地备份/分发/原测试素材（gitignore）

---

## 8. 已知限制与非目标

- NVIDIA 无显示输出（display engine fuse off），内屏/HDMI 始终由 Intel iGPU + WindowServer 驱动；
- **无 NVDEC/NVENC**、无 CUDA/OpenCL/原生 OpenGL 加速、无 Tensor/RT/AI 张量硬件、无 AV1 硬解；
- **S3 睡眠/唤醒不支持**（legacy 387 RM 无 PM 实现）；
- Metal 4 部分 API（MTL4 dispatchThreadsWithIndirectBuffer、setImageblockWidth、setColorAttachmentMap、queue sparse mappings、suspension/resume）需 macOS 26 + 新 SDK 才能验证/启用，当前 macOS 15.7.5 + 14.4 SDK 使用 `NVMTLMetal4_stub.m`；
- 设置 App/真实应用覆盖、PowerPoint/HDMI 剩余优化与验证已按用户要求移出当前路线图（设置 App 另目录维护，不修改系统进程/应用包/WindowServer GPU）；
- 低通用 NAK workload 特化（affine load fold 等）暂缓；
- test174 最终 perf 层只测 MX250 设备，Intel 最新同轮对比为 test170（1.539×）/test155（1.545×）。

---

## 9. 证据索引

| 主题 | 文件/测试 |
|---|---|
| 架构/环境/构建 | [README.md](README.md) |
| 能力矩阵/限制/里程碑 | [NVIDIA_CAPABILITIES.md](NVIDIA_CAPABILITIES.md) |
| 完整日志与每轮记录 | [auto/TODO.md](auto/TODO.md)、[auto/state/AGENT_NOTES.md](auto/state/AGENT_NOTES.md) |
| 路线图状态 | [auto/roadmap.json](auto/roadmap.json) |
| NVDEC/NVENC 最终判定 | [auto/NVCODEC_REPORT.md](auto/NVCODEC_REPORT.md)、`tmp/test115_diag/HARDWARE_VERDICT.md` |
| 视频优化两条线 | [auto/VIDEO_EFFICIENCY_PLAN.md](auto/VIDEO_EFFICIENCY_PLAN.md) |
| Face Detection 修复 | `auto/TODO.md` §68、`auto/results/test119/`、`auto/results/test120/` |
| Metal 性能第一轮 | `auto/TODO.md` §69–§71、`auto/results/test121`–`test124` |
| 通用编译/管线优化 | `auto/TODO.md` §72–§97、`auto/results/test126`–`test152` |
| MPS/Metal3/Metal4 兼容 | `auto/results/test153`–`test162`、`scripts/mps_corpus_*`、`scripts/metal3_features_*` |
| 资源/稳定性压力 | `auto/results/test163`–`test169`、`scripts/core_stress_test.sh`、`scripts/lifecycle_stress_test.sh` |
| 最终验收 | `auto/results/test174/`、`tmp/metal_perf_bench/test174_tier_perf_summary.json` |
| NVK 补丁链 | `src/nullmoth-nvidia-macos-driver/nvk/nvk-*.patch` |
| 自动化工具 | `auto/README.md`、`auto/bin/`、`auto/root/nvauto-root`、`auto/prompts/iterate.md` |
