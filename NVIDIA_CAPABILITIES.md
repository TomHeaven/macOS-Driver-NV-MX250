# NVIDIA MX250（GP108）能力与功能状态总览

> 设备：华为 MateBook X Pro 2020，NVIDIA MX250（`10de:1d52`，GP108BM，PCI class `030200` 3D controller，显示引擎 floorswept/被屏蔽）。
> 系统：macOS 15.7.5（Darwin 24.6.0），Intel iGPU + WindowServer 负责内屏与 HDMI 显示。
> 驱动栈：NVIDIA 387.10.10.10.40.140 legacy RM → NVRMLegacy → NVAccel（headless IOAccelerator）→ NVMTLDriver.bundle → legacy NVK（`libvulkan_nouveau.dylib`）。
> 更新时间：2026-12-24。关联文档：[README.md](README.md)、[auto/TODO.md](auto/TODO.md)、[auto/VIDEO_EFFICIENCY_PLAN.md](auto/VIDEO_EFFICIENCY_PLAN.md)。
>
> **下一步主要目标（2026-12-24 用户指定）**：NVDEC 硬解 / NVENC 硬编重新立项并作为自动化开发首要目标（`auto/TODO.md` §0）；下文历史“不可行/无硬件”结论需重新验证，若硬件确实不支持则给出确定性证据与替代路径。

---

## 1. 已解决 / 已可用的能力

| 能力 / 问题 | 状态 | 验证与说明 |
| --- | --- | --- |
| 387 legacy RM 初始化 | ✅ 已解决 | 通过注入 VBIOS、`NVDA,BMP` 等完成 `rmStart`；确认本机 GPU 为 displayless（显示熔丝关闭），不再尝试点亮 framebuffer |
| NVRMLegacy 610→387 ABI 桥 | ✅ 已用 | 运行 387 RM 并翻译新版 610 对象/控制；支撑 NVRMLegacy 客户端、通道、VA、ctxdma、FIFO 等 |
| NVAccel headless IOAccelerator | ✅ 已用 | 提供离屏 Metal/加速器设备；`headless check` 保持 WindowServer 在 Intel iGPU 上 |
| Metal 设备枚举与基础能力 | ✅ 已用 | `MTLCopyAllDevices` 返回 Intel + `Graphics Device (NVMTL over Graphics Device (NVK GP108-B))`，`api 1.3.363` |
| Metal 计算（compute） | ✅ 已用 | compute fill 4096/4096 words match（test28 起稳定） |
| 离屏渲染 + blit 回读 | ✅ 已用 | BGRA `191 127 64 255` PASS（test28 起） |
| IOSurface 系统内存回读 | ✅ 已用 | headless copy-out，BGRA `127 0 255 255` PASS（test28 起） |
| 进程退出 / RM 资源释放 / 反复运行 | ✅ 已用 | test30 起 `mtlprobe rc=0`、ioreg 状态全 0；test32/33 顺序/并发多轮全部 `rc=0 RESULT OK`，无 kernel fault |
| GUI 呈现（Cocoa / CAMetalLayer） | ✅ 已用 | `presentprobe` 选 NVIDIA Metal 渲染并呈现，drawable IOSurface 中心像素 `[127 0 255 255]`，窗口 `onscreen=1`（test33） |
| 窗口化 Chrome + WebGL2 | ✅ 已用 | NVK depth/stencil pte_kind 修复后，Chrome 窗口模式 WebGL magenta 截图中心像素 `[254,2,127,255]`，退出干净（test37） |
| NVK 深度/模板格式分配 | ✅ 已解决 | 387 RM 接受 `NVOS32_TYPE_DEPTH` 返回请求 pte_kind（`0x2a/0x11/0x46`），修复 D24S8 depth texture 分配 `0x1f` 失败（test37，NVK sha `62b11761…`） |
| Chrome WebGL 性能对比 | ✅ 已验证 | headless benchmark NVIDIA 中位约 49–63 ms vs Intel 90–125 ms（1.74–1.97×），renderer 为 NVMTL/NVK，`gl_error=0`，像素一致 |
| per-app NVIDIA 设备选择 | ✅ 已用 | `scripts/nvmtl_force.m` + `scripts/nvmtl_run.py`（`NVMTL_FORCE=only/default`），interpose `MTLCreateSystemDefaultDevice`/`MTLCopyAllDevices`/`WithObserver`；支持 `--chrome`、`--app`、`--make-wrapper` |
| PowerPoint 加载 NVMTL/NVK | ✅ 已用 | PowerPoint 16.79.1 经注入加载 NVMTLDriver + NVK；窗口化/放映均可经 NVIDIA 渲染 |
| PowerPoint 多屏投影（HDMI） | ✅ 已验证 | test37：HDMI 1080p60 扩展桌面下，HDMI 显示幻灯片、内屏显示 Presenter View（窗口 id699/700），日志无 NVK 错误 |
| 45 页 PPTX 打开与全屏放映 | ✅ 已解决 | test38：32MB `01 数据结构与算法绪论_02.pptx` 可在 NVMTL/NVK 下打开并转 `.ppsx` 全屏放映 |
| NVRMLegacy 连接配额 | ✅ 已解决 | 表扩为 512 槽（每进程 64、用户可用 384）；test36 压测 3×30=90 连接仍 `mtl_default_dev`/`mtlprobe` PASS，无 `0xe00002c7` |
| NVRMLegacy 对象表容量 | ✅ 已解决 | test38：固定 1024→8192；test40：改为动态堆表（初始 1024，按需倍增至 65536），诊断 `objCount/objCap/objHighWater/objGrowFails`；回归 vacount 1500/9000 均成功（test40 PASS）；test99：`objGrowFails` 与 virt/dma 一致改为启动即发布 0（ioreg 键不再缺失） |
| iStat Menus GPU 统计 | ✅ 已用 | 内存（`vramUsedBytes`/`vramFreeBytes`/`inUseVidMemoryBytes`）、温度、GPU 利用率链路可用（test36：负载 98%、空闲 2 s 衰减 0） |
| 系统信息设备身份 | ✅ 已解决 | GFX0/NVAccel 显示 `NVIDIA GeForce MX250`、ROM `86.08.40.00.73`、VRAM 2 GB（test35 起） |
| PowerPoint 视频旧帧回退 | ✅ 已解决 | test40 定位：PowerPoint 将放映帧写入单平面 3000×2000 IOSurface 的 private image，等 Scheduled 回调即交 WindowServer；默认 mode 3 只延迟双平面 NV12，导致 copy-out 前合成旧帧。修复：`plugin/nvmtl_schedule_policy.h` 将 PowerPoint 归入 mode 1（先发布 surface 写入再报 Scheduled）；test42 验证 30.2 fps、0 次回退；test69 可见 barcode 复测 0 回退/0 stall（30.0 fps，span 426） |
| PowerPoint 视频全屏播放节奏 | ✅ 已解决（全屏 + 窗口放映） | 线 B 优化（test53–68：host 页零拷贝导入、async surface upload、blit→surface 融合、首帧延迟、管线/元数据缓存）后，test69 可见 80 Hz 基准：distinct 29.84 / timeline 30.12 fps、p50 33.4 ms、p95 50.5 ms、p99 63.5 ms、skipped 0、stutter>66ms 4、0 回退（test50 基线 distinct 22–24、skipped 14–27）；CPU mean ~81%、GPU 100%（PowerPoint 每帧 ~33 个 3000×2000 合成 pass）。test83：host-pages 导入缓存 cap 自适应（物理内存/16，16 GB→1024 MB），4K 轮转 ~21 个 3840×2160 表面只导入一次（探针 hostMemAllocs delta 41→17，4K PowerPoint delta 230→46，p50 47.5→37.3 ms）。test77/test84 分辨率与编解码复测（NVMTL 默认，16 s 80 Hz）：720p skipped 0–2；1080p timeline 30.0 fps / skipped 0 / 0 回退 / p50 33.3 ms；4K H.264 timeline 30.1 fps / 0 回退 / 0 错误，distinct 22–23 fps 与 Intel 基线（22.15–22.55 fps / skipped 16 / CPU 135%）一致 → 4K 剩余 skipped 为 PowerPoint/VideoToolbox 呈现侧节奏而非驱动瓶颈（NVMTL CPU 54%）；HEVC 720p/1080p 经 avconvert 生成的 hvc1 夹具验证：NVMTL distinct 24.5–24.6 / timeline 30.0–30.1 fps / p50 33.4–33.8 ms / skipped 0–2 / 0 回退 / 0 错误 / CPU 75–80%，NVDEC 默认关（Apple HEVC 解码），帧以 1280×720/1920×1080 BGRA IOSurface 走 host 页上传（3.69/8.30 MB/帧）；Intel 基线亦受 Apple HEVC 解码节奏限制（硬件 ~25 fps，负载下软件回退 ~12–13 fps）。非全屏编辑视图、4K HEVC 与 HDMI 双屏复测待做 → **test86**：4K HEVC（3840×2160 hvc1 夹具）全屏幻灯片已验证，NVMTL distinct 19.7–24.4 / timeline 30.0–30.2 fps / 0 回退 / 0 错误 / CPU ~55–60%（Intel 硬件解码 ~23 fps / CPU 135%，软件回退 ~11 fps），33.18 MB/帧 host 上传与 3000×2000 回读受 PCIe 带宽限制；**test87**：非全屏自动化覆盖——重建 ppsx 为 PowerPoint「browsed by an individual (window)」窗口放映（`<p:showPr><p:browse/>`），窗口 1500×900 pt 内 slide 3000×1687.5 px、渲染面 3000×1744（非 3000×2000），80 Hz 采样：NVMTL timeline 30.04 fps / distinct 21.89 / p50 34.9 ms / skipped 2 / 0 回退 vs Intel timeline 30.02 / distinct 23.03 / p50 38.1 / skipped 0，CPU 90.9% vs 139.5%、GPU 100%、0 真实错误（6 次 4 KB host 导入拒绝为良性回退）、host 上传 3.69 MB/帧；窗口放映约 60 present/s（每视频帧约 2 次 present）。编辑视图内点击播放仍需 UI/人工触发 |
| PowerPoint 幻灯片翻页 2–3 s | ✅ 已解决 | test70–73：MSAA 显存块池 `NVMTL_MS_POOL` + 大尺寸单采样池 `NVMTL_LARGE_IMG_POOL` + NVK VA 缓存 `nvk-va-cache.patch`（含 test73 multi-bind 修复）；test81 小目标入池/最佳适配/跨页块保留；test82 tiled image-pool 块（block-linear pte kind 0xfe, 64 KiB VA，图像复用块 VA，免除每图 NV50_MEMORY_VIRTUAL alloc/MapMemoryDma/free）。test82 可见 pages_probe（解锁，advTm 250 ms）：default dwell median **275.2 ms**（switch median **25.2 ms**、max 870.4）vs `NVK_VA_CACHE=0`+`NVMTL_TILED_POOL=0` control **1412.0 ms**（switch 1162.0、max 3355.9）= **0.195×**；较 test69 池化前 2524 ms 快约 9×、test77 的 540–628 ms 再快约 2×，中位已接近 Intel 参考 19 ms；msaa live churn 0.06 vs 5.18 ms/gen、small churn 0.43 vs 10.53 ms/slide；slide GPU fault 回归无 fault |
| 自动化开发/测试循环 | ✅ 已用 | LaunchAgents `com.tomheaven.nvauto`/`.status`、root helper `/usr/local/sbin/nvauto-root`、job 系统、状态面板、WiFi 自愈、headless Claude 迭代；test39–test87 已运行；iStat/irog/telemetry 探针体系齐备；test77 新增 `scripts/visible_ux_test.sh`（720p/1080p/4K 条码节奏 + 可见翻页 default/control + mtlprobe）；test84/86 新增 `scripts/video_hevc_parity_test.sh`（4K H.264 Intel/NVMTL 对等 + HEVC 720p/1080p/4K 播放验证，avconvert 夹具自动生成）；test87 新增 `scripts/windowed_video_test.sh`（非全屏窗口放映 barcode 节奏/帧序回归，`tools/screencap_barcode.py` 支持任意视频矩形几何、`video_pace_bench.py --windowed`） |

---

## 2. NVIDIA 显卡重要能力现状矩阵

| 能力 | GP108 硬件是否具备 | 当前状态 | 影响 / 说明 | 后续方向 |
| --- | --- | --- | --- | --- |
| **Vulkan 图形/计算（NVK）** | 是 | ✅ 已用 | NVK 经 legacy RM 完成计算、渲染、IOSurface 合成支撑 | 持续优化性能与特性覆盖 |
| **Metal 离屏渲染（NVMTL）** | 是 | ✅ 已用 | 通过 NVMTLDriver 插件向系统暴露 Metal 设备；应用可经 per-app 注入选卡 | 优化帧路径与资源复用（见下） |
| **硬件拷贝引擎（CE）/ DMA** | 是 | ✅ 已用于关键路径 | NVK copy-engine 快速路径（test55）走 CE channel（`0x10000011`）；video census host 零拷贝 readback/upload（test53–68）；剩 PowerPoint 自身每帧 ~33 个 3000×2000 合成 pass 仍占 GR | 进一步减少 PowerPoint 合成的 pass 数/临时目标（受应用行为限制） |
| **NVDEC 硬件视频解码** | 是（H.264/HEVC/VP9 等） | ❌ 387 RM 路线不可行 | 387 RM classlist 51 项无 NVDEC class（0xc2b0）；GP100HAL BSP preinit 返回 NV_ERR_NOT_SUPPORTED，`RmDisableBspLoad=1` 覆盖后 classlist 仍 51 且 BIND engine 0x13 仍 0x1f（test43–47）；NVMTL 自 test51 起默认不注册（`NVMTL_NVDEC=1` opt-in），回退 Apple/VideoToolbox 解码。test91：默认日志 H.264/HEVC decoder NOT registered；opt-in 注册后 `nvd264: no NVDEC class in classlist` 并自动回退 Apple 硬件解码（60 帧 checksum 一致）；解码基准 H.264/HEVC 720p/1080p/4K 直接 vs NVMTL-only 帧逐位一致、hw=1、82–267 fps（[NVCODEC_REPORT.md](auto/NVCODEC_REPORT.md)） | 387 RM 路线已结论；若换 610 ABI/NVK NVDEC 再 opt-in 验证 |
| **NVENC 硬件视频编码** | ❌ GP108 无 NVENC（387 RM GP108 class 表无 NVENC class） | ❌ 不可用 | 日志 `no encoder library for Graphics Device (NVK GP108-B)`；387 RM GP100HAL GP108 class 表只含 NVDEC 0xc2b0；test91：direct/NVMTL-only 的 VideoToolbox 编码器列表均无 NVIDIA 项，编码走 Apple H.264/HEVC (HW)。H.264 1280×720 NV12 输入 steady ~224–239 fps（两模式等价），HEVC KBL ~6.4 fps（两模式一致）；**BGRA 输入在 NVMTL-only 下** VideoToolbox 的 BGRA→NV12 转换走 NVK（首帧一次性 ~1.35 s + steady ~86 fps vs 直接 ~250 fps）→ 编码应用建议 NV12 输入或 `nvmtl_run.py --mode default`（[NVCODEC_REPORT.md](auto/NVCODEC_REPORT.md)） | 文档明确仅提供 Apple 编码器回退，不计划补齐 |
| **零拷贝 / 跨 GPU 共享（IOSurface、NV12/YUV 直采）** | 是（系统/硬件支持） | ⚠️ 部分实现（host 页零拷贝） | test53–68：`VK_EXT_external_memory_host` 主机页导入、IOSurface host 零拷贝 readback/upload（video census host==readbacks、copy 0 ms、wait 0 ms）、async surface upload、blit→surface 融合、fresh IOSurface 首传延迟；test83：host-pages 导入缓存默认上限改为物理内存/16（256..1024 MB，本机 1024 MB）；test88/89：只读主机页经 `kIODirectionOut` 直接零拷贝导入（窗口放映 host_import_refused 0）；test92–96：小/大图像池默认开启（256 MB 上限 + 128 MB VRAM 预留护栏；RGBA16Float IOSurface 中间纹理入大池，创建 mean 0.307 vs 5.602 ms）；视频输入仍由 PowerPoint 以 RGBA buffer/IOSurface texture 提供、渲染到 3000×2000 合成面（GPU 100%） | 可选：NV12/YUV 直采需 PowerPoint 提供对应纹理，当前受应用路径限制 |
| **显示引擎 / 扫描输出 / 硬件叠加层** | ❌ 本机被熔丝关闭（floorswept） | ❌ 不可用 | 无 NVIDIA 显示头，不能输出内屏/HDMI，也不能做硬件 overlay；必须由 Intel iGPU/WindowServer 合成显示 | 不点亮 framebuffer；优化离屏合成与共享路径降低开销 |
| **GPU 功耗 / 时钟 / 睡眠管理** | 是 | ⚠️ 限制已确认 | legacy 387 RM 路径无 PM 实现（NVAccel/NVRMLegacy 定义 PM 符号 0），S3 睡眠/唤醒不支持（唤醒后需重启）；自动化不触发 S3。dGPU 功耗/热检查 test34 PASS（idle 58–60°C、无 PreventSystemSleep 断言；当前 ioreg idle 54°C、util 0%、IOPowerManagement state 2）。另：本机空闲约 5 min 后显示器会自动熄灭（即使 displaysleep=0），唤醒偶发面板黑屏只能强制重启（TODO 24b）；test79/80 增加并验证自动化显示保持唤醒防呆（LaunchAgent `com.tomheaven.nvauto.display` 常驻 `caffeinate -d -i -u`，`scripts/display_guard_test.sh` test80 PASS：120 s soak 0 次 Display off、面板 power=4、未锁屏） | 保持显示防呆；不实现 S3 睡眠/唤醒（硬件/legacy RM 限制，如需支持需迁移 RM 或重建 PM 路径） |
| **部分 Metal 计算 / MPS 特性** | 是 | ⚠️ 有缺口 | Geekbench 4 Face Detection 仍为 0、进程退出挂起（按用户要求暂缓）；45 页 PPT 曾因对象表/纹理问题触发 MPSImage 崩溃（对象表 test40/75 已修，45 页 deck test90/93/94/96 0 NVMTL 错误） | 后续若需处理：定位 Face Detection=0 与退出挂起，补齐 MPS/计算路径兼容性（当前暂缓） |
| **CUDA / OpenCL** | 是（硬件支持 CUDA） | ❌ 不可用 | 现代 macOS 无 NVIDIA CUDA/OpenCL 驱动栈，本项目 legacy RM 路线也不提供；依赖 CUDA/OpenCL 的应用无法用 MX250 加速 | 非目标能力；应用走 Metal/Vulkan 或 CPU/Intel |
| **原生 OpenGL 加速** | 是 | ❌ 未提供 | 没有 NVIDIA 侧系统 OpenGL 驱动接入，图形加速走 Metal（NVMTL）与 Vulkan（NVK） | 非目标能力；老 OpenGL 应用走 Intel/软件 |
| **Tensor Core / DLSS / 张量加速** | ❌ Pascal 无 Tensor Core | ❌ 硬件不具备 | 无法启用 DLSS/张量计算；部分效果只能软件回退 | 不计划支持 |
| **RT Core / 硬件光线追踪** | ❌ Pascal 无 RT Core | ❌ 硬件不具备 | 无硬件光追；Vulkan/Metal 光追特性最多软件回退或不可用 | 不计划支持 |
| **AV1 编解码** | ❌ Pascal 无 AV1 硬件 | ❌ 硬件不具备 | AV1 只能软件解码/编码 | 不计划支持 |
| **NVDEC/NVENC 之外的视频处理（缩放/去隔行/色彩转换固定功能）** | 部分随视频引擎提供 | ❌ 未暴露 | 随 NVDEC/NVENC class 未暴露而不可用；当前靠通用 GPU/CPU 处理 | 随线 A 一并评估 |

---

## 3. 尚未解决的问题清单（与 TODO 对应）

1. **视频播放效率（TODO 2c / [auto/VIDEO_EFFICIENCY_PLAN.md](auto/VIDEO_EFFICIENCY_PLAN.md)）**
   - 全屏放映：test69 可见节奏 PASS（30 fps 源，skipped 0，0 回退；p95 50.5 ms）；test77 复测 720p/1080p skipped 0–2、timeline 30.0 fps；test83 host-pages 导入缓存 cap 自适应（1024 MB）后 4K hostMemAllocs delta 230→46；test84 4K H.264 Intel vs NVMTL A/B 两者 distinct 22–23 fps / p50 37–39 ms（Intel skipped 16 / CPU 135% vs NVMTL skipped 2–8 / CPU 54%，0 回退/0 错误）→ 4K 剩余 skipped 属 PowerPoint/VideoToolbox 4K 呈现节奏而非驱动瓶颈；HEVC 720p/1080p 经 avconvert hvc1 夹具验证 NVMTL distinct 24.5–24.6 / timeline 30.0–30.1 fps / p50 33.4–33.8 ms / skipped 0–2 / 0 回退 / 0 错误 / CPU 75–80%（Intel 同样受 Apple HEVC 解码节奏限制）。PowerPoint 自身每帧 ~33 个 3000×2000 合成 pass 使 GPU 100%，属应用负载。
   - 非全屏窗口放映（test87，`scripts/windowed_video_test.sh`）：用 `<p:showPr><p:browse/>` 让 ppsx 在普通非全屏窗口内自动放映（无需 UI 点击），窗口内容 3000×1744 渲染面，NVMTL 30 fps timeline / 0 回退 / skipped 2 / 0 真实错误（6 次 4 KB host 导入拒绝为良性回退），与 Intel 基线（distinct 23.03 vs 21.89、CPU 139.5% vs 90.9%）基本对等；窗口放映约 60 present/s（每视频帧约 2 次 present，单次回读 21 MB）。真正编辑视图（Normal view）内点击播放仍需人工/UI 触发，未自动化覆盖。 test88/test89（2026-12-24，NVRMLegacy NVOS02 只读页：kIODirectionOut 直接零拷贝接线 + kernel snapshot 兜底）修复窗口放映中 QuartzCore 只读 4 KB 图像页导入被拒；test89 验证 host_import_refused 0（基线 6）、hostRoImports +6、hostRoCopies 0、GPU 读回 1024/1024、timeline 30.07 fps。
   - 4K HEVC（test86）：已纳入 `scripts/video_hevc_parity_test.sh`（3840×2160 hvc1；upload 33.18 MB/帧；distinct 19.7–24.4 / timeline 30 fps / 0 回退 / 0 错误）。HDMI 双屏（TODO 4）仍待外接屏在线。
   - 幻灯片翻页 2–3 s：test70–73 修复（MSAA 块池 + 大尺寸单采样池 + NVK VA 缓存含 multi-bind 修复），test81 小目标入池/跨页块保留，test82 tiled image-pool 块 + 块 VA 复用；test82 可见 pages_probe default dwell median **275.2 ms**（switch median **25.2 ms**）vs control 1412.0 ms（0.195×），较修复前 2524 ms 快约 9×，中位接近 Intel 19 ms；偶发单页仍有 ~0.6 s 级尖峰。**test92–93**（2026-12-24，plugin，test93 已重启验证 PASS）：45 页 deck 的 17→18/20→21 尖峰定位为 PowerPoint 对每行文本 glow 走 Core Image 创建大量小纹理（每张走 387 RM alloc+map）；小图像池 `NVMTL_IMAGE_POOL` 默认开启、`NVMTL_IMAGE_POOL_MB` 默认 256 MB（无上限池会在第 40 页耗尽 VRAM → device lost）+ 新建块 128 MB VRAM 预留护栏；test93 验证 excerpt slide 20→21 dwell **2274.6 ms**（池 OFF 对照 3336.7 ms = 0.68×）、45/45 页按序、dwell median 2032 ms / max 3688 ms（17→18）、0 NVMTL 错误、无 VRAM 拒绝/溢出/device lost。**test94–96**（2026-12-24，已完成）：CI 计时探针发现 Core Image 的 RGBA16Float IOSurface 中间纹理（2158×151 等 NVK 需求 4.25 MiB，>4 MiB 小块池上限）因 surface private image 被强制 storage 而被 kind 5 大图像池拒绝，每 wrapper 支付 1–6 ms RM 分配（3000×2000 面 24–60 ms）；插件改为大图像池接受 storage/IOSurface（kind 5 加同样的 128 MB VRAM 预留护栏）并修复 census top[] 未初始化垃圾行。test94 验证 `surface_pool_test.sh` 全 PASS（默认创建 mean 0.307 / max 0.604 ms vs 对照 5.602 / 7.805 ms = 18×；像素 round-trip bad=0），45/45 页按序、max dwell 3450.6 ms（17→18）、20→21 1998.1 ms、0 NVMTL 错误、无 VRAM 拒绝/溢出/device lost；`image_pool_test.sh` 仅相对断言误报（对照也达标）。test95/96 修正该断言（绝对 ≤2600 ms 始终断言；仅对照 >2600 ms 时要求 ≤0.85×；对照达标时不比较单页比值），test96 PASS（excerpt ON/OFF 6/6 页按序、0 错误、池 ON capped at 256 MB；20→21 dwell 2271.5 ms ≤2600）。CI 探针复测：`newTextureWithDescriptor:iosurface:plane:` 599.9→300.8 ms、>2 ms 调用 84→13 次；17→18 ~3.3–3.5 s 由 PowerPoint Core Image 串行渲染 + 动画 GIF 决定（Intel ~2.4 s），非驱动瓶颈。
   - 线 A NVDEC/NVENC 已形成结论（见下）；线 B 剩余可选：减少 PowerPoint 合成 pass / NV12 直采（受应用路径限制）。
2. **NVDEC / NVENC（TODO 3，已完成结论与基准）**：NVDEC 在 387 RM 上不可行（BSP preinit 拒绝，RmDisableBspLoad 覆盖后 BIND 仍 0x1f），NVMTL 默认不注册；test91 验证 `NVMTL_NVDEC=1` opt-in 注册后被 `nvd264: no NVDEC class in classlist` 拒绝并回退 Apple 硬件解码。NVENC：GP108 无硬件编码器且 387 RM 无 class，保持 Apple 编码器；test91 基准见 [auto/NVCODEC_REPORT.md](auto/NVCODEC_REPORT.md)（解码 H.264/HEVC 720p/1080p/4K 82–267 fps 逐位一致；H.264 编码 NV12 ~224–239 fps；NVMTL-only + BGRA 编码的 NVK 转换开销及规避方法）。
3. **NVRMLegacy 表与诊断（TODO 1）**：动态对象表 test40 已完成；test75 将服务级 `fVirts`/`fDmas` 由固定 4096 槽（静默环形淘汰）改为动态紧凑堆表（256→65536，growFails 计数，`stop()` 释放），并新增 ioreg 诊断 `virtCount/virtCap/virtHighWater/virtGrowFails`、`dmaCount/dmaCap/dmaHighWater/dmaGrowFails`、`mapCount/mapHighWater`、`hostMemCount/hostMemHighWater`、`objConns`（64 步进节流发布，start/close 强制）。遗留项澄清：`objCount=134` 是跨所有存活连接的聚合值（基线为其他连接对象，`objConns` 可见连接数）；`after free all status=0x1f` 是探针 0x50a0 flags 缺 0x20000 位（387 RM：`0xa0300` 成功、`0x80100` 返回 0x1f），`scripts/nvrml_vacount.c` 已修正并检查 free 状态。`kMaxMaps=4096`/`kMaxHostMem=1024` 维持服务级硬上限 + `userShareFull` 配额（溢出返回 INSUFFICIENT_RESOURCES），现有高水位诊断可观察接近程度。test75 安装验证 PASS（vacount 0/1500/9000 全 status=0x0、ioreg objCap=16384/objHighWater=9002/virtCap=16384/virtHighWater=10300/growFails=0）；test76 修正回归断言后内联 PASS（objCount < objHighWater 泄漏不变量 + objConns 回落）。
4. **45 页 PPTX 双屏放映验证（TODO 4）**：test38 时 HDMI 未在线；需重接 HDMI 后验证该文件双屏、手动翻页/动画/长时稳定性。**test90**：新增 `scripts/make_deck_autoplay_ppsx.py` + `scripts/deck_slideshow_probe.py` 对 45 页 deck 的 tmp 副本加每页自动翻页与 6-bit marker 条码做单屏全流程回归（45/45 页按序、0 NVMTL 错误、无新 `.ips`）；过程中发现并修复 NVK VA cache 陈旧绑定/释放-绑定竞争（`nvk-va-cache.patch` 全 VA 注册表 + 绑定转换持锁 + forget_mem 清理 live/parked 绑定 + 陈旧 unbind 清除后重映射；`scripts/va_stale_probe.c` 旧 NVK case 1 确定性 FAIL、新 NVK PASS），test90 重启验证 PASS（45/45 页按序、0 NVMTL 错误、无纹理创建失败、`va cache` 陈旧绑定清除 0 次）；双屏/HDMI 仍待外接屏。
5. **稳定性遗留（TODO 4）**：PowerPoint EXC_GUARD 历史报告均出现在注入 dealloc-swizzle 探针或 test71 旧 NVK device-lost 运行；test74 新增无探针清洁压力测试 `scripts/ppt_stress_test.py` PASS；Geekbench 4 Face Detection=0 与退出挂起（用户要求暂缓）；睡眠/唤醒：legacy 387 RM 无 PM 实现（NVAccel/NVRMLegacy PM 符号 0），S3 唤醒后需重启，定为不支持且不自动化触发；dGPU 功耗/热检查 test34 PASS（idle 58–60°C，无 PreventSystemSleep 断言；当前 idle 54°C/util 0%）。**偶发不亮屏/强制重启（TODO 24b）**：test79/80 持久显示防呆 `com.tomheaven.nvauto.display`（`caffeinate -d -i -u`）+ `display_guard_test.sh` test80 PASS（120 s soak 0 次 Display off、面板 power=4、未锁屏），已关闭。**状态面板/文档同步**：test97 轮次统一同步 TODO/roadmap/NVIDIA_CAPABILITIES 并新增 `scripts/status_docs_test.sh` 一致性回归。**test98**：新增会话安全核心回归 `scripts/core_regression_test.sh`（不重启、不杀应用、无 GUI/TCC：已装四件套 manifest/codesign/markers、ioreg 状态全 0、hostmem_probe/mtlprobe/nvmtltest、探针后表计数回基线无泄漏、PowerPoint 存活与无新 `.ips`/panic；dry-run RESULT OK）。**test99**：NVRMLegacy `objGrowFails` 启动即发布（`publishTables(force)` 统一发布，`noteObjGrowFail` 走同一路径）；objtable_regression/core_regression/status_docs_test 强化 staged kext sha 与键必须发布的断言。 **test100/101（PowerPoint 崩溃 2 修复）**：VRAM 满时 8x MSAA 渲染目标被放入回退系统内存的私有 placement heap，NVK tiled（pte_kind 0xfe）映射到 4 KiB sysmem 页导致 channel fault/device lost，CoreImage 返回 nil 使 PowerPoint 触发 `NSInvalidArgumentException`+`EXC_GUARD`；插件改为所有 optimal/tiled 图像（含单采样彩/深）禁止 sysmem spill、私有 heap 禁止 sysmem 回退、图像放置拒绝非 DEVICE_LOCAL heap、res1/res2 图像 page-off 拒绝，池块 exact-size + 空闲回收；test101 + core_regression PASS（无 fault/spill，探针后表计数回基线），修复后 45 页自动放映 only 模式完整 45/45 页无崩溃/无 fault（VRAM 峰值 ~1.24 GB）。 **test102**：修复 test100 池块重构回归（`nvmtl_vk_heap_create_tiled` 返回 1=成功被当失败，tiled 块被销毁、所有图像池退回逐图 RM 分配，导致换页 9–28 s/页）；修正后 mini/full 45 页 dwell median 2.00 s / max 3.59 s、45/45 页、0 错误；`msaa_sysmem_fault_test.sh` 增加 pool placed 断言。Playback 采样：PowerPoint CPU active 平均 ~55% 单核（峰值 ~180%），GPU 利用率 88–100%，温度峰值 69°C，VRAM 峰值 1.85 GB；Intel 对照 dwell 相同（~2.0 s），CPU 峰值亦同量级。
6. **环境限制**：曾因 `/Library/Preferences/com.apple.loginwindow` 的 `autoLoginUserScreenLocked=1` 使 auto-login 会话在 boot+18 s 锁屏，可见屏幕类测试（pages_probe、barcode 采样）返回 LOCKED_SKIP；该偏好当前已不存在且 console 未锁屏（test77 可见测量成功）。若锁屏返回，解锁需人工或改系统偏好（root），自动化不做绕过。
7. **安全/兼容取舍**：per-app 注入依赖 `amfi_get_out_of_my_way=1`（及 ad-hoc 签名 NVMTLDriver）；TCC 权限限制导致部分 UI 自动化（System Events 翻页）不可用，测试需用无 UI 方案或手动。

---

## 4. 关键文档与证据索引

- [README.md](README.md)：环境、架构、构建、自动化、重要测试里程碑。
- [auto/TODO.md](auto/TODO.md)：当前 TODO 主清单（1 对象表、2 视频播放、3 NVCODEC、4 多屏/稳定性）。
- [auto/VIDEO_EFFICIENCY_PLAN.md](auto/VIDEO_EFFICIENCY_PLAN.md)：视频效率两条线优化方案。
- [auto/NVCODEC_REPORT.md](auto/NVCODEC_REPORT.md)：NVCODEC 结论（NVDEC/NVENC 不可行性、opt-in 回退）与 Apple VideoToolbox 解码/编码基准（test91）。
- [auto/results/test38/video_stutter/diagnosis.md](auto/results/test38/video_stutter/diagnosis.md)：NVDEC 失败与视频帧路径诊断。
- [auto/results/test40/video_frame_order/diagnosis.md](auto/results/test40/video_frame_order/diagnosis.md)：旧帧回退根因与 A/B 记录。
- [auto/results/test69/visible_pacing.md](auto/results/test69/visible_pacing.md)：可见视频节奏与翻页延迟基线。
- [auto/results/test77/visible_ux.md](auto/results/test77/visible_ux.md)：test77 可见翻页复测（default vs VA-cache off）与 720p/1080p/4K 视频节奏。
- [auto/results/test72/slide_gpu_fault/diagnosis.md](auto/results/test72/slide_gpu_fault/diagnosis.md)：test71 NVK VA 缓存 multi-bind 回归根因与修复复现。
- `auto/results/test70`–`test73`：MSAA/大尺寸单采样池、NVK VA 缓存、slide-switch 回归与 PowerPoint slideshow 无 GPU fault 验证结果。
- `auto/results/<job_id>/`：各次 test 结果、日志、截图与 summary。
- `auto/state/AGENT_NOTES.md`：逐轮开发/迭代记录。
- `auto/status_panel.html` / `auto/status-data.js`：自动化状态面板与快照。
