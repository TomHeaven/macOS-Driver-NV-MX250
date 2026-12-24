# NVCODEC 结论与基准报告（GP108 MX250 + 387 legacy RM）

> **2026-12-24 更新（用户指定）**：NVDEC 硬解 / NVENC 硬编已重新列为下一步主要目标（见 `auto/TODO.md` §0）。下面 §1 的“不可用/无硬件”是历史 test43–47/test91 的阶段性结论，现作为待验证假设重新检查；在给出确定性证据或新方案前不要据此结案。


> 关联：`auto/TODO.md` §3、`NVIDIA_CAPABILITIES.md` §2（NVDEC/NVENC 行）、`scripts/vt_codec_bench.swift`、`scripts/nvcodec_bench_test.sh`
> 日期：2026-12-24（test91 轮次）；实测环境：MateBook X Pro 2020 / macOS 15.7.5 / Intel UHD 620 显示 + NVIDIA MX250（GP108，`10de:1d52`，displayless）

## 1. 结论

1. **NVDEC（硬件解码）在 387 legacy RM 路线上不可用，已确认并默认关闭。**
   - 387 RM 的 GP100HAL GP108 class 表包含 Pascal NVDEC class `0xc2b0`，但 BSP preinit 在本机返回 `NV_ERR_NOT_SUPPORTED`，RM 把 BSP/NVDEC 引擎与 class 从运行时 classlist（51 项）/class DB 移除（test43–47）。
   - `NV_RmDisableBspLoad=1` 覆盖可被 387 RM 读到（kernel `Override 'NV_RmDisableBspLoad' active`），但 classlist 仍 51 项、`NVA06F BIND` engine 0x13 仍返回 `0x1f`；探针旁路 BIND/SCHEDULE 后 `0xc2b0` 仍不可用（test46–47）。
   - NVMTL 插件自 test51 起默认不注册 NVDEC（`NVMTL_NVDEC=1` 才 opt-in）；test91 验证默认日志为 `nvdec: H.264/HEVC decoder NOT registered ... (NVMTL_NVDEC=1 opts in: the 387 RM has no NVDEC class/engine)`。
   - test91 对照：`NVMTL_NVDEC=1` 时插件确实把 `libnvdec_h264_t2d.dylib` / `libnvdec_hevc.dylib` 以 rating 1000 注册成功，VideoToolbox 尝试 NVIDIA 解码器并在 stderr 打印 `nvd264: no NVDEC class in classlist`，随后回退 Apple 硬件解码器；60 帧校验 checksum 与默认配置完全一致 → opt-in 安全但无收益，保持默认关闭。
2. **NVENC（硬件编码）在 GP108 上不具备，保持 Apple 编码器。**
   - 387 RM GP100HAL GP108 class 表无 NVENC class（无 `c2b7`）；NVMTL 插件只为 Turing/Ampere/Blackwell 提供 encoder library，Pascal 走 `nvenc: no encoder library for Graphics Device (NVK GP108-B) - H.264 encode stays on Apple's encoder`（HEVC 同理）。
   - test91 验证 Intel/default 与 NVMTL-only 两种进程下 `VTCopyVideoEncoderList` 都只有 Apple H.264/HEVC（HW + SW），没有任何 NVIDIA/NVENC 编码器。
   - 实际编码由 Intel Quick Sync / Apple VideoToolbox 硬件编码器完成（`UsingHardwareAcceleratedVideoEncoder = 1`）。
3. **视频播放路径（解码侧）继续走 Apple VideoToolbox 解码 + NVMTL host 上传/渲染**，已在 test69/77/83/84/86/87/90 覆盖：H.264 720p/1080p/4K、HEVC 720p/1080p/4K 全屏与窗口放映 timeline ~30 fps、0 旧帧回退、NVDEC 未注册、PowerPoint CPU 低于 Intel 基线。

## 2. 解码基准（VTDecompressionSession，关闭 UI/呈现，纯解码）

方法：`scripts/vt_codec_bench.swift decode <file> 150`，AVAssetReader 压缩样本 → `VTDecompressionSession`（`EnableHardwareAcceleratedVideoDecoder`，BGRA 输出），输出 `hw=1` 来自 `kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder`；checksum 为每帧 8×8 采样网格的 FNV 聚合。两种配置：直接启动（系统默认 Metal 设备 / Intel 在列）vs NVMTL-only（`nvmtl_force` 注入，`MTLCopyAllDevices` 只返回 `Graphics Device (NVMTL over Graphics Device (NVK GP108-B))`）。

| 夹具 | 编码 | 分辨率 | 帧数 | 直接 fps | NVMTL-only fps | hw | checksum（两者一致） |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `framecoded.mp4` | H.264 (avc1) | 1280×720 | 150 | 266.6 | 260.4 | 1 | `f3b2f57bb7263bd4` |
| `framecoded_1080.mp4` | H.264 (avc1) | 1920×1080 | 150 | 173.0 | 171.1 | 1 | `8392824e4b025cc5` |
| `framecoded_4k.mp4` | H.264 (avc1) | 3840×2160 | 150 | 94.5 | 95.0 | 1 | `a5f33fed1a6e34de` |
| `framecoded_hevc_720.mp4` | HEVC (hvc1) | 1280×720 | 150 | 231.5 | 224.8 | 1 | `c62e26b565cc9c5e` |
| `framecoded_hevc_1080.mp4` | HEVC (hvc1) | 1920×1080 | 150 | 151.5 | 148.8 | 1 | `1761fc5714d992fc` |
| `framecoded_hevc_4k.mp4` | HEVC (hvc1) | 3840×2160 | 150 | 82.2 | 84.7 | 1 | `467c099794fcf81f` |

- 所有 case `hw=1`（Apple 硬件解码器），直接/NVMTL-only 帧数与逐帧 checksum **完全一致**，速率差异在噪声内。
- 解码吞吐远高于 30 fps 实时需求（4K H.264 ~95 fps、4K HEVC ~82 fps），因此视频播放的剩余开销在 PowerPoint 合成/呈现与 PCIe 上传（见 test83–87），不在解码。
- `NVMTL_NVDEC=1` 对照（720p 60 帧）：`hw=1`、checksum `b21a80bfb99e88c8` 与默认一致；stderr `nvd264: no NVDEC class in classlist`；NVMTL 日志 `H.264/HEVC decoder REGISTERED` → 注册成功但被 387 RM 拒绝，VideoToolbox 自动回退。

## 3. 编码基准（VTCompressionSession，Apple 硬件编码器）

方法：`scripts/vt_codec_bench.swift encode <codec> 1280 720 <frames> <420f|bgra>`，预创建 IOSurface-backed 像素缓冲（不计时），30 帧（HEVC 10 帧），`steady_fps = (frames-1)/(last_cb - first_cb)`。`hw=1` 来自 `kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder`。

| 编码 | 输入像素格式 | 帧数 | 直接 steady fps (首帧 ms) | NVMTL-only steady fps (首帧 ms) | 输出字节（直接 / NVMTL） |
| --- | --- | --- | --- | --- | --- |
| H.264 (avc1) | NV12 (`420f`) | 30 | 239.3 (24.0) | 223.9 (26.1) | 104,635 / 91,318 |
| H.264 (avc1) | BGRA | 30 | 249.7 (53.4) | 86.3 (**1352.3**) | 204,720 / 203,588 |
| HEVC (hvc1) | NV12 (`420f`) | 10 | 6.4 (50.1) | 6.4 (52.1) | 32,726 / 32,726 |

- 编码器列表（`vt_codec_bench list`）：两种配置都列出 `Apple H.264 (HW)`（hw=1）、`Apple H.264 (SW)`、`Apple HEVC (HW)`（hw=1）、`Apple HEVC (SW)`；无 NVIDIA/NVENC 项。
- **NV12 输入**：H.264 硬件编码 ~224–239 fps steady，NVMTL-only 与直接启动等价（≥0.5×，实测 ~0.94×），证明 Apple 硬件编码器本身不受 NVMTL 影响。
- **BGRA 输入 + NVMTL-only**：VideoToolbox 的 BGRA→NV12 转换使用进程默认 Metal 设备；NVMTL-only 时该转换落在 NVK 上，首帧一次性 NVK 管线/着色器初始化约 **1.35 s**，稳态 ~86 fps（直接/Intel ~250 fps）。仍高于 720p30 实时，但导出/录屏类应用若以 BGRA 源编码且强制 NVMTL-only 会明显变慢。
  - 规避：编码应用提供 NV12 (`420f`) 输入，或以 `nvmtl_run.py --mode default` 启动（保留 Intel 设备在枚举列表中，VideoToolbox 继续用 Intel 做转换）；本机 PowerPoint 播放只用解码，不受影响。
- **HEVC 编码**：本机 Intel KBL 的 Apple HEVC 硬件编码器仅 ~6.4 fps（1280×720），两种配置完全一致；与 test83 记录的 `VTEncoderXPCService`（AVAssetWriter 路径）SIGABRT 是不同路径/独立系统问题，与 NVMTL 无关。

## 4. 复现与回归

- `bash scripts/nvcodec_bench_test.sh`（test91 引入，test-only inline job，无驱动/插件/kext 改动）：
  - 校验已装 NVMTL 插件签名/release markers/NVDEC opt-in 与 NVENC fallback 字符串；`hostmem_probe` + `mtlprobe` 回归；
  - 构建 `tmp/vt_codec_bench`，验证编码器列表、6 组解码 A/B（帧数、hw=1、checksum 一致、fps 下限）、`NVMTL_NVDEC=1` opt-in 回退、H.264 NV12/BGRA 与 HEVC 编码 A/B，并断言 NVMTL 日志出现默认未注册 NVDEC / NVENC 无库标记、无 NVIDIA 编码器注册。
  - 实测总时长约 3 分钟；结果摘要写入 `$RES/nvcodec-bench.txt`。
- 相关历史证据：test43–47（NVDEC class 分析/探针）、test51（NVDEC 默认关闭）、test69/77/83/84/86/87（播放节奏与分辨率/HEVC 回归）、test90（45 页 deck 回归）。
