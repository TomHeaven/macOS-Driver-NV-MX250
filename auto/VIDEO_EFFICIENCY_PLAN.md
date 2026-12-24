# 视频播放效率优化方案（两条线）

> 关联 TODO：`auto/TODO.md` 2b / 2c / 3
> 触发问题（2026-12-23 用户手动测试 `test/01 数据结构与算法绪论_02.pptx`）：
> - 非全屏播放视频：旧帧回退已修复，但帧不连续、间隔出现，NVIDIA GPU 使用率 ~100%；
> - 全屏放映反而更流畅；
> - 全屏切换下一页约需 2–3 秒，翻页明显偏慢；
> - 当前 NVDEC 不可用（387 RM classlist 无 Pascal NVDEC class），回退 Apple/CPU 解码；
>   NVMTL 每帧以 1280×720 RGBA 上传，并渲染到 3000×1689 临时目标再 copy-out 到 3000×2000 IOSurface。
>
> 总体判断：问题不是单一原因，而是
> **（A）NVIDIA 固定功能硬件能力未启用** 与
> **（B）现有通用 GPU 帧路径存在冗余拷贝/同步/资源重建** 两类低效叠加。
> 两条线并行推进，但先做可观测性，避免盲改。

---

## 线 A：硬件能力补齐（NVDEC / NVENC 与固定功能引擎）

### 目标
让 GP108 的硬件视频解码器（NVDEC）真正参与解码，消除“Apple/CPU 解码 + 每帧 RGBA 转换上传”的成本；
评估 NVENC 编码能力，至少明确可用性与降级策略。若 387 RM 无法承载 NVDEC，则形成明确结论并把
NVDEC 注册关闭，避免每次播放走失败探测和错误回退。

### 已知事实
- PowerPoint 打开 H.264 视频时日志：
  `nvdec-vt: CreateInstance 'avc1'` → `nvd264: no NVDEC class in classlist` →
  `StartSession: engine open failed — refused`，随后回退 Apple 解码器。
- `nvrml_classprobe` 读取 387 RM classlist 共 51 项，**没有**以 `0xb0` 结尾的 Pascal NVDEC class
  （预期 `0xc1b0`，HEVC 类似）。
- `libnvdec_h264_t2d.dylib` / `libnvdec_hevc.dylib` 通过
  `NV0080_CTRL_CMD_GPU_GET_CLASSLIST_V2`（cmd `0x800292`）查询 RM classlist 并寻找对应 class。
- 当前第 4 轮自动化正在反汇编/检查旧 RM 二进制
  （`NVDAResmanWeb.kext`、`NVDAGP100HalWeb.kext`）的 class 表与分发逻辑，以及
  `NVRM`/`NVRMLegacy` 的 escape / user-client 路径。
- 约束：没有 NVIDIA 显示头，不能依赖显示引擎；NVDEC 是独立引擎，理论上不要求显示头。

### 实施步骤
1. **确认 387 RM 是否内含 NVDEC 支持**
   - 在 `NVDAResmanWeb` / `NVDAGP100HalWeb` 中查找 GP100/GP108 的 class 表项（`0xc1b0`/`0xc0b0` 等）、
     class name 字符串、`GetClassList` 过滤逻辑（可能按 GPU 架构或 capability 屏蔽）。
   - 检查 387 RM 是否存在 `NVDEC` 初始化/固件加载（falcon/PMU）路径；确认是否需要额外固件或
     初始化步骤，还是仅被 classlist 过滤。
   - 用 NVDEC 用户态库（`libnvdec_h264_t2d.dylib`）的查询/打开流程做最小探针，明确失败点：
     class 缺失、引擎分配失败、固件未加载，还是控制命令未翻译。
2. **在 NVRMLegacy 中补齐 class/控制翻译（若可行）**
   - 通过 NVRMLegacy 的 classlist/分配/控制路径向 610 ABI 暴露 GP108 NVDEC class（H.264 优先，HEVC 其次）。
   - 记录并翻译 NVDEC 打开（`NV0080_CTRL_CMD_GR_*` / `NV_ESC_*` 相关）、解码 submit/bitstream/DPB/
     completion 所需控制与内存对象；优先复用 387 RM 已支持的对象/控制，避免大改。
   - 用带帧号测试视频验证输出帧序（PTS/B 帧重排）、无旧帧回退。
3. **若 387 RM 不支持 NVDEC（备选路线）**
   - 明确记录结论与证据（反汇编地址/符号）。
   - 默认关闭 NVMTL NVDEC 注册（`NVMTL_NO_NVDEC=1` 等价行为），消除每次失败探测与错误日志。
   - 优化 Apple/VideoToolbox 解码后的帧交接路径（与线 B 合并），并对比
     Intel / NVMTL / NVMTL_NO_NVDEC 的 CPU、GPU、帧时间与掉帧。
4. **NVENC（后续，不阻塞播放）**
   - 确认 GP108 是否有可用 NVENC class/库；当前日志：
     `no encoder library for Graphics Device (NVK GP108-B)`。
   - 可行则补齐编码 class/翻译，不可行则在文档与 NVCODEC 段落中明确仅支持解码。

### 验收标准（线 A）
- 若启用 NVDEC：PowerPoint H.264 720p/1080p 播放日志显示 NVDEC class 打开成功、解码提交成功，
  帧序正确（无回退），CPU 解码占用明显下降；HEVC 同样验证。
- 若确认不可行：无 `no NVDEC class` 周期性报错；Apple 解码路径下帧时间与 GPU 利用率满足线 B 指标。

---

## 线 B：NVMTL/NVK 帧路径优化（零拷贝、减拷贝、减同步、资源复用）

### 目标
在现有 headless（无显示头）架构下，把视频帧从“CPU 转 RGBA → host 上传 → CE 拷贝 → NVK 渲染到
3000×1689 临时目标 → copy-out 到 3000×2000 IOSurface → WindowServer 合成”的多次搬运，
压缩为尽量少的拷贝与同步；同时解决非全屏掉帧、全屏更流畅的差异，以及翻页 2–3 秒的延迟。

### 待验证的关键问题
1. 每帧耗时到底花在 decode、CPU RGBA 转换、上传、NVK 渲染、copy-out、present 还是 WindowServer 合成？
2. 非全屏 vs 全屏路径差异：是否非全屏多一次合成/缩放/多次 copy-out？是否刷新节流或窗口刷新同步？
3. 翻页 2–3 秒花在 CPU 主线程、纹理/heap/管线/着色器编译、命令提交/GPU 执行、copy-out 还是首帧显示？
4. 当前调度策略（PowerPoint 强制 mode 1 先发布 surface 写入再报 Scheduled）引入的每帧同步代价有多大？
   是否可在保证无旧帧回退前提下减少等待。
5. 是否有可用的 IOSurface 共享/直接绑定路径，让 NVK 直接渲染到 WindowServer 可见的 surface，减少 copy-out。

### 实施步骤
1. **先加可观测性（低风险，优先）**
   - 在 NVMTL/NVK 视频路径打点：每帧 decode 完成时间、CPU 转换/上传字节数与耗时、command buffer 提交、
     GPU 完成、copy-out、Scheduled/present 时间；输出帧号/PTS 与 frame interval 分布。
   - 采集 GPU 引擎利用率（GR/CE/NVDEC）、CPU%、VRAM、温度；对比 Intel / NVMTL / NVMTL_NO_NVDEC。
   - 翻页场景记录 slide change → 首帧 present 的时间线，统计每次切换的纹理/堆/管线创建次数与字节数。
2. **零拷贝 / 直接纹理路径**
   - 优先实现 CVPixelBuffer / IOSurface 直接映射为 Metal 纹理（或 IOSurface-backed texture），
     避免每帧 CPU RGBA 转换与完整帧上传。
   - 支持 NV12/YUV 双平面纹理直采（shader 采样 Y + UV），避免 RGBA 展开。
   - 检查 `buffer texture: ... recycle ON`、`private image copied in and out` 等日志对应的实现，
     评估 `NVMTL_NO_BUFTEX_RECYCLE` / `NO_BUFREUSE` / `PRESENT_INLINE` 的取舍，优先修生命周期而非长期关闭优化。
3. **减少全分辨率临时目标与 copy-out**
   - 分析 3000×1689 临时 render target 是否每帧/每页重建；改为缓存复用或按实际视频显示区域渲染。
   - 评估直接渲染到共享 IOSurface（若 headless 驱动 + WindowServer 可共享）或至少合并 copy-out，
     避免重复缩放/多次拷贝；测试全屏与非全屏是否走不同路径。
4. **资源与管线缓存、异步预加载**
   - 缓存纹理视图、heap、shader/pipeline、command buffer 等，避免翻页/换页重建。
   - 翻页时异步预编译/预上传下一页资源，减少主线程阻塞；确认没有隐式 `waitUntilCompleted` 或全局锁。
   - 研究 mode 1 调度等待范围，尽量只在跨进程交接的 surface 上做必要发布，不阻塞内部渲染阶段。
5. **建立效率/掉帧基准**
   - 固定测试素材：`test/01 数据结构与算法绪论_02.pptx`（只读原件，测试副本放 `tmp/`）及带帧号 720p/1080p/4K
     H.264/HEVC 测试视频。
   - 指标：帧间隔 P50/P95/P99、丢帧数、回退次数、翻页首帧延迟、GPU util、CPU%、VRAM；Intel 基线对照。
   - 通过自动化 job 回归：旧帧回退必须保持 0；帧间隔稳定接近源帧率（30fps ≈ 33.3ms）；翻页延迟显著下降。

### 验收标准（线 B）
- 非全屏播放不再出现“帧间隔出现/卡顿”，帧间隔 P95 接近源帧率，GPU util 不再长期 100%；
- 全屏/双屏播放保持流畅且无旧帧回退（不破坏 2a 的调度正确性修复）；
- 翻页时间从 2–3 秒明显下降（目标先量化基线，再按阶段优化到无感/接近 Intel 水平）；
- 有可重复脚本与报告，能对比 Intel / NVMTL / NVDEC 启用前后的差异。

---

## 执行顺序建议
1. 先做观测与分阶段计时（线 B-1），同时推进线 A 的 387 RM NVDEC class 调查；
2. 线 A 若可行 → 先接通 NVDEC H.264 最小路径；若不可行 → 立即关闭失败注册并记录结论；
3. 线 B 优先做“帧直接映射/零拷贝 + 临时目标复用 + 翻页资源缓存”，每步用 A/B 与自动化回归验证；
4. 最后做全屏/非全屏差异、调度等待精简与综合基准。

## 约束（不得破坏）
- 不修改原始 PPTX，测试副本放 `tmp/`；
- 不修改本机 EFI（USB EFI 仅通过 `auto` + `JOB_SYNC_USB_EFI=1`）；kext/插件/AuxKC 安装走 `/usr/local/sbin/nvauto-root`；
- 不绕过 `scripts/rebuild_auxkc.sh` 流程，不泄露 WiFi/凭据，不触发 TCC/AppleEvents/UI 权限；
- 保持旧帧回退修复（PowerPoint `nvmtl_schedule_publishes_first` mode 1）与既有自动化循环可用。
