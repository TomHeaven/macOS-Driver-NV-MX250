# NullMoth Legacy-RM — MateBook X Pro 2020 NVIDIA MX250 (GP108) 离屏 Metal 驱动（macOS 15.7.5）

本目录是华为 MateBook X Pro 2020（Hackintosh，macOS 15.7.5 / Darwin 24.6.0，Intel iGPU + NVIDIA MX250）上
**NullMoth legacy-RM 离线 Metal 加速驱动**的开发、测试与自动化工作区。

> **最新状态（2026-12-27）**：`test174` PASS，路线图 s1–s6 全部完成，自动化按规则 PAUSE；Geekbench Metal median **34269**（8 项 valid=1），完整分层回归 14/14 PASS。完整开发历程、问题/解决思路与走过的弯路见 [DEVELOPMENT_HISTORY.md](DEVELOPMENT_HISTORY.md)。

- dGPU：`10de:1d52`（GP108BM GeForce MX250，subsystem `1e83:3e21`，PCI class `030200` 3D controller，**显示引擎硬件熔丝关闭/floorswept**）
- 桌面与内屏始终由 Intel iGPU（Iris Plus Graphics 655）驱动；**不点亮 NVIDIA framebuffer**。
- 目标：让 dGPU 作为**离屏 Metal 设备**可用：NVRMLegacy（NVIDIA 387.10.10.10.40.140 Web Driver RM 桥）→ NVAccel
  → NVMTLDriver.bundle → legacy NVK（`libvulkan_nouveau.dylib`），由 NVK 在 GPU 上完成计算/渲染/IOSurface，
  再经系统内存交给 Intel WindowServer 显示。
- 能力与功能状态（已解决项、可用/未用能力矩阵、遗留问题）总览：[NVIDIA_CAPABILITIES.md](NVIDIA_CAPABILITIES.md)。

## 当前状态（2026-12-23，test37 + 窗口应用验证）

**端到端已经可用**：`MTLCopyAllDevices` 枚举到两个设备，除 Intel iGPU 外还有
`Graphics Device (NVMTL over Graphics Device (NVK GP108-B))`，普通应用可以选择它做离屏 Metal 计算与渲染。

| 验证项 | 最新结果 |
| --- | --- |
| Metal 设备枚举 | `MTLCopyAllDevices: 2 device(s)`；NVMTL over NVK GP108-B，`api 1.3.363`（test19–test36） |
| 计算（compute fill） | `4096/4096 words match`，PASS（test28 起稳定） |
| 离屏渲染 + blit 回读 | BGRA `191 127 64 255`，PASS（test28 起） |
| IOSurface 系统内存回读 | headless copy-out，BGRA `127 0 255 255`，PASS（test28 起） |
| 进程退出 / RM 释放 | `mtlprobe rc=0`，NVRMLegacy ioreg 状态全 0，无挂起（test30 起） |
| 反复运行稳定性 | test32：8 顺序 + 4 并发；test33：4 顺序 + 2 并发，全部 `rc=0 RESULT OK`，`nvk-reason: ` 计数 0，kernel fault 扫描 0 行 |
| GUI 呈现（presentprobe） | Cocoa 应用选 NVIDIA Metal，CAMetalLayer 渲染呈现，drawable IOSurface 中心像素 BGRA `127 0 255 255`，窗口在 WindowServer 列表 `onscreen=1`（test33） |
| 功耗/热/睡眠准备（powercheck） | test34：idle 58–60 °C（8 次/14 s），mtlprobe rc=0 RESULT OK，负载后 59 °C；无 PreventSystemSleep 断言（仅 USB）；NVRMLegacy 状态全 0 且 chanWin=1；NVAccel/NVRMLegacy 定义 PM 符号各 0 个；kernel fault 0 行 |
| 系统信息 / 设备身份 | GFX0/NVAccel 覆盖为 `NVIDIA GeForce MX250`、ROM `86.08.40.00.73`、VRAM 2 GB（test35 起） |
| iStat Menus 统计 | 内存键（`vramUsedBytes`/`vramFreeBytes`/`inUseVidMemoryBytes`）与温度已有；test36 新增 GPU 利用率链路：负载时 `Device Utilization %`/`GPU Core Utilization`=98，空闲 2 s 后衰减回 0 |
| 连接配额稳定性 | NVRMLegacy 表扩到 512 连接槽（每进程 64、用户可用 384）；test36 后压测 3×30=90 个连接（超过旧上限 48）时 `mtl_default_dev` 与 `mtlprobe` 仍 `rc=0 RESULT OK`，无 `0xe00002c7` |
| Chrome 实际应用对比 | `scripts/chrome_bench.py`（WebGL2 1024²×12，3 轮）NVIDIA 中位 63.3 ms vs Intel 124.8 ms（1.97×；另一轮 56.4 vs 98.0 ms=1.74×），renderer 为 NVMTL/NVK、`gl_error=0`、像素一致；强制选卡仅用于基准 harness，普通 Chrome 默认仍选 Intel |
| 窗口化应用（Chrome GUI） | test37 修复 NVK depth/stencil pte_kind 后，窗口化 Chrome（Intel 与 NVIDIA）均 `onscreen=1`、WebGL magenta 窗口截图中心像素一致（NVIDIA `[254,2,127,255]`）、退出干净；报告 `auto/results/chrome_gui_{intel,nvidia}.json` |
| per-app 启动器 | `scripts/nvmtl_force.m` + `scripts/nvmtl_run.py`：`NVMTL_FORCE=only/default`，interpose `MTLCreateSystemDefaultDevice` / `MTLCopyAllDevices` / `MTLCopyAllDevicesWithObserver`，self-test PASS；支持 `--chrome` / `--app` / `--make-wrapper` |
| NVK 深度格式修复 | 387 RM 对 legacy pte_kind `0x11/0x46/0x2a` 需 OS32 `NVOS32_TYPE_DEPTH`（STENCIL 返回 0x1f）；修复 Chrome 窗口模式 D24S8 depth texture 分配失败（test37，签名 NVK sha `62b11761…`） |
| PowerPoint / 双屏投影 | **test38：** 45 页 32MB `test/01 数据结构与算法绪论_02.pptx` 可在 NVMTL/NVK 下正常打开并转 `.ppsx` 全屏放映（NVK UP、零错误、无崩溃、运行稳定、VRAM≈596MB；原 1024 对象表上限已扩为 8192，NVRMLegacy sha `f182a707…`）；此前 test37 外接 HDMI 1080p60 双屏放映/演示者视图也已通过（`auto/results/test37/powerpoint/dualscreen_*`） |
| Geekbench 4 | 暂缓处理（用户要求先不管）：Face Detection 仍为 0 导致 Metal 总分 0，进程退出挂起待定位 |

## 双屏 HDMI 投影验证（2026-12-23）

- 显示配置：内屏 3000×2000（UI 1500×1000，主屏）；外接 HDMI `1080p60` 1920×1080，扩展桌面（Mirror Off，WindowServer 原点 x=1500）。
- PowerPoint 16.79.1 注入 `nvmtl_force` 后打开 15 页演示文稿副本并进入放映：
  - HDMI 窗口 `id=699` `x=1500 y=0 1920×1080`，全屏显示第 3 页“引言 (1)”。
  - 内屏窗口 `id=700` `x=0 y=0 1500×1000`，显示演示者视图（当前/下一页、备注、缩略图、计时）。
  - NVMTL/NVK 日志显示 `Main`/`bitmap` 管线、render target、IOSurface/私有图像拷贝、G-SUB 提交；无 `nvk-reason`/`depth texture FAILED`/错误。
  - NVAccel 统计：`Device Utilization %=100`、`GPU Core Utilization=100`、温度约 60–61 °C、`vramUsedBytes≈325–390 MB`。
- 截图/日志归档：`auto/results/test37/powerpoint/dualscreen_hdmi_slideshow.png`、`dualscreen_internal_presenter.png`、`dualscreen_nvforce.log`、`dualscreen_nvmtl.log`。
- 未自动化部分：System Events 发送按键被 macOS TCC 拒绝，因此未测试自动翻页/切换动画；可由用户手动翻页继续验证。

### test38 补充：45 页 PPTX 与 NVRMLegacy 对象表

- 45 页 32MB 的 `01 数据结构与算法绪论_02.pptx` 首次在 NVMTL/NVK 下打开时触发 `NV_STATUS 0x1a`：`tmp/nvrml_vacount` 探针确认 NVRMLegacy 每连接对象表 `fObjs[1024]` 在第 1022 个 VA 对象后满。
- test38 将 `kMaxObjs=8192`、`fVirts=4096`、`fDmas=4096`，重建 AuxKC 并重启；重启后探针成功分配 1500 个对象。
- PowerPoint 可正常打开该 45 页文件；转为 `.ppsx` 后自动全屏放映第 1 页，运行稳定、无 NVK 错误、无崩溃（日志与截图在 `auto/results/test38/`）。该次重启后 HDMI 外接屏未在线，该文件的双屏投影待 HDMI 恢复后再验证。

## TODO（日常应用 / NVCODEC）

完整清单见 [auto/TODO.md](auto/TODO.md)。重点：
- **NVRMLegacy 对象表动态化**：8192 仍是固定上限且每连接约占 192 KB；改为按需动态/分块扩容，增加 `objCount/objCap/objHighWater` 诊断，并评估 `fVirts/fDmas/kMaxMaps`；当前 45 页 PPTX 已验证可播放，但不应假设 8192 永不耗尽。
- **PowerPoint 视频播放卡顿 + 旧帧重现**：已诊断（详见 [diagnosis.md](auto/results/test38/video_stutter/diagnosis.md)）——387 RM classlist 缺少 NVDEC class（`nvd264: no NVDEC class in classlist` → `StartSession: engine open failed`），硬件解码不可用并回退 Apple 解码；视频帧以 1280×720 RGBA buffer texture 上传（`buffer texture: dres R3 recycle ON`）并渲染到 3000×1689 临时目标，CPU 100–150%、GPU util 100%。另外画面来回跳动/旧帧出现指向帧顺序/时序问题：需排查 buffer/buffer-texture 提前复用、G-SUB/EVFOLD 异步提交、copy(0x10000011)/graphics(0x10000033) 跨通道 fence 顺序、完成回调提前或 headless 呈现缓存。修复计划：查清 387 RM 是否可支持 Pascal `0xc1b0` NVDEC；否则默认 `NVMTL_NO_NVDEC=1`；用 knobs（`NVMTL_ASYNC_COMMIT=0`、`NVMTL_NO_BUFTEX_RECYCLE=1`、`NVMTL_NO_BUFREUSE=1`、`NVMTL_PRESENT_INLINE=1` 等）逐项隔离并做帧号追踪；修复跨通道同步/复用生命周期，优化 CVPixelBuffer/IOSurface 直映、YUV/零拷贝、缓存与全分辨率 render target；验证 Intel vs NVMTL 流畅度、无旧帧重现。
- **NVCODEC（视频编解码）**：
  - [ ] 验证 NVDEC H.264/HEVC 解码链路与性能（NVMTL 启动日志已显示向 VideoToolbox 注册 H.264/HEVC decoder，rating 1000；但当前打开失败：`no NVDEC class in classlist`，需按 diagnosis.md 修复）。
  - [ ] 接入/实现 NVENC 编码（当前日志显示 `no encoder library for Graphics Device (NVK GP108-B)`，H.264/HEVC 编码仍走 Apple 编码器）。
  - [ ] 增加 nvcodec 基准测试与文档（解码/编码帧率、CPU、温度、支持格式与限制）。
- **PowerPoint 多屏投影**：test37 已完成 HDMI 1920×1080 双屏放映/演示者视图实测；test38 已修复 45 页 PPTX 的对象表上限（现可经 NVMTL/NVK 打开并全屏放映）；待 HDMI 重新在线后验证该 45 页文件双屏放映、手动翻页/切换动画与长时间性能。
- **稳定性补课**：Geekbench 4 Face Detection=0 与退出挂起；睡眠/唤醒与 dGPU 功耗管理；per-app 注入的安全边界（`amfi_get_out_of_my_way=1` 与重签副本的取舍）。
- 备注：为测试 PowerPoint 曾出现 `python3.10` 请求控制 Microsoft PowerPoint 的 TCC 弹窗，如仍显示请点“不允许”。

说明：test33 中 LaunchAgent 的 postboot 上下文里 `screencapture -l` 被 TCC（Screen Recording）拒绝，
presentprobe 改为直接读取 drawable IOSurface（无 TCC 依赖）+ WindowServer 窗口列表校验，仅当
`CGPreflightScreenCaptureAccess()=false` 时才 SKIP screencapture；在已授权 Screen Recording 的交互式会话中
screencapture 中心像素校验（RGBA `255 0 127 255`）也通过。

详细逐轮记录见 `auto/state/AGENT_NOTES.md`，每个 job 的原始结果在 `auto/results/<job_id>/`。

## 架构与数据流

```
普通应用 / MTLCopyAllDevices
   └─ /Library/GPUBundles/NVMTLDriver.bundle         Metal 驱动插件（MetalPluginClassName=NVMTLDevice）
        └─ /Library/GPUBundles/nvmtl/libvulkan_nouveau.dylib   legacy NVK（Mesa 26.3.0-rc3 + nvk-legacy-rm 系列补丁）
             └─ libvulkan.1.4.362.dylib + nvk_icd.json         Vulkan loader / ICD
                  └─ IOAccelNVRMCarrier / NVRMLegacyClient   用户态通道（NVAccel.kext 承载）
                       └─ /Library/Extensions/NVAccel.kext    headless IOAccelerator（MetalPluginName、温度、headless 检查）
                            └─ /Library/Extensions/NVRMLegacy.kext   387 RM 桥（类/控制/结构体翻译、句柄/VA 管理）
                                 └─ NVDAResmanWeb 10.3.3 + NVDAGP100HalWeb 10.3.3   387 Web Driver RM
                                      └─ VBIOS（NVDA,BMP 注入）→ RM osInit / rmStart
```

呈现链路（Optimus / headless）：NVK 把帧渲染到 IOSurface → NVAccel 在 headless 模式（`debug.nvaccel_headless=1`）
通过系统内存把 IOSurface 内容拷出 → CAMetalLayer 把 IOSurface 交给 Intel iGPU 上的 WindowServer 显示。
`nvmtl-allow.txt` 为 `*` + `!WindowServer`：普通应用可用 NVIDIA Metal，WindowServer 固定留在 Intel。

### 启动与 headless 握手（boot-args）

U 盘 EFI OpenCore 的 boot-args 当前为：
`darkwake=8 lilucpu=10 -cdfon -igfxblr -igfxblt igfxfw=2 nvda_drv_vrl=1 gfxrst=4 keepsyms=1 debug=0x100 nvaccel=1 nvrmlchan=1 -nodisplaysleepDC6 amfi_get_out_of_my_way=1`

- `nvaccel=1`：NVAccel start 时先隐藏 `MetalPluginName`，启动 60 秒 headless 检查（每 2 s 一次）。
  确认没有 NVIDIA 显示 head、且另一个 GPU（AppleIntelFramebuffer）在显示桌面后，恢复 `MetalPluginName` 但
  **不 arming** 显示路径，并设 `debug.nvaccel_headless=1`。此后新进程能枚举/使用 NVIDIA Metal 设备，
  WindowServer 仍在 Intel iGPU。
  → 因此**开机后约 60 秒内**启动的应用看不到 NVIDIA 设备；自动化 postboot 会等待 `debug.nvaccel_headless=1`（最多 120 s）。
- `nvrmlchan=1`：NVRMLegacy 允许所有账户创建 GPU channel（禁止 physical-mode 拷贝）。
- `-nodisplaysleepDC6`：避免 Intel iGPU 显示休眠 DC6 黑屏（自动化期间禁止睡眠，见“已知限制”）。
- `amfi_get_out_of_my_way=1`：放宽 Library Validation，使硬编码运行 + ad-hoc 签名的 NVMTLDriver.bundle 能被
  Chrome GPU 进程加载（否则 Chrome GPU 进程报 Team ID none 拒绝加载）。
- U 盘 EFI 其他改动：禁用 `SSDT-dGPU-Off.aml`（让 dGPU 上电）、移除 iGPU `disable-external-gpu`、
  `csr-active-config 0x0A43`、`nvda_drv=<31>`、`nvda_drv_vrl=1`；OpenCore 注入 `NVDAStartupWeb.kext`（混合模式），
  其余 387 RM kext 由 AuxKC 加载。最近一次 EFI 同步由 `auto/` 的 `JOB_SYNC_USB_EFI=1` 完成并保留备份
  （`/Volumes/EFI/EFI/OC/config.plist.bak_*`，本地历史备份在 `work/`）。

### 已安装组件

| 路径 | 说明 |
| --- | --- |
| `/Library/Extensions/NVRMLegacy.kext` | 自建 387 RM 桥（源码 `src/nullmoth-nvidia-macos-driver/kexts/NVRMLegacy/`） |
| `/Library/Extensions/NVAccel.kext` | NullMoth NVAccel（headless 适配，源码 `kexts/NVRM/accel/`） |
| `/Library/Extensions/NVDAStartupWeb.kext` | 387 Web Driver（U 盘 EFI 注入 + /Library/Extensions） |
| `/Library/Extensions/NVDAResmanWeb.kext` | 387 RM 核心（AuxKC） |
| `/Library/Extensions/NVDAGP100HalWeb.kext` | GP100/Pascal HAL（AuxKC；本机不加载 GM100 HAL） |
| `/Library/Extensions/NVDAGM100HalWeb.kext` | 套件中保留，GP108 不匹配（AuxKC） |
| `/Library/KernelCollections/AuxiliaryKernelExtensions.kc` | 由 `scripts/rebuild_auxkc.sh` 构建并发布（仅通过 `nvauto-root apply-auxkc` 调用） |
| `/Library/GPUBundles/NVMTLDriver.bundle` | NullMoth 3.4.1 包的 Metal 驱动插件（`libnvmtl_translate` 等） |
| `/Library/GPUBundles/nvmtl/libvulkan_nouveau.dylib` | 自建 legacy NVK（当前约 19.5 MB，x86_64） |
| `/Library/GPUBundles/nvmtl/libvulkan.1.4.362.dylib`、`nvk_icd.json`、`nvrm610.conf` | Vulkan loader / ICD / RM 配置（包内复制） |
| `/Library/GPUBundles/nvmtl-allow.txt` | allow-list：`*` + `!WindowServer` |

## 构建

工具链已在本机自建于 `tmp/tc/`：LLVM 22.1.8 + Clang、SPIRV-Tools、SPIRV-LLVM-Translator 22.1.9、
Rust 1.100.1、bindgen 0.72.1、cbindgen 0.29.4、meson 1.13.0、ninja 1.13.2。

- **NVRMLegacy**（改 kext 时）：
  `bash scripts/build_nvrmlegacy_auto.sh`
  编出 `work/nvrmlegacy-build-auto/NVRMLegacy.kext`，ad-hoc 签名并 stage 到 `auto/staging/kexts/`。
- **NVAccel**（改 kext 时）：
  `bash scripts/build_nvaccel_auto.sh`
  从 `src/nullmoth-nvidia-macos-driver/kexts/NVRM` 构建、签名并 stage 到 `auto/staging/kexts/`。
- **legacy NVK**（改 NVK 补丁时）：
  `bash scripts/build_legacy_nvk.sh` → `tmp/tc/nvk-legacy-out/libvulkan_nouveau.dylib`。
  在 Mesa 90a959eb + NullMoth 3.1 补丁链上叠加 `NVK_EXTRA_PATCHES="nvk-legacy-rm nvk-legacy-sync nvk-legacy-ctrl"`
  （补丁位于 `src/nullmoth-nvidia-macos-driver/nvk/`）。
- **NVMTLDriver.bundle**：来自 NullMoth 3.4.1 驱动包（`tmp/pkg341/pkgroot/Library/GPUBundles/NVMTLDriver.bundle`），未在本机重编译。
- **测试探针**：
  ```sh
  xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal -framework IOSurface \
      -o tmp/mtlprobe scripts/mtlprobe.m
  xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework AppKit -framework Metal \
      -framework QuartzCore -framework IOSurface -framework ImageIO -framework CoreGraphics \
      -o tmp/presentprobe scripts/presentprobe.m
  ```
- `scripts/install_metal_15.sh` / `scripts/install_nvrmlegacy_15.sh` / `scripts/install-legacyrm-15.sh` 是早期
  手动安装脚本，保留作参考；**当前常规安装/更新统一走 `auto/` 自动化**（见下文）。

### Release / Debug 构建与日志分层（2026-12-27）

插件、translator 与 kext 构建脚本都支持 `--flavor release|debug`（默认 `release`）：

```sh
# Release（正式部署；默认）
bash scripts/build_nvmtl_plugin_auto.sh --flavor release
STAGE="$PWD/auto/staging" bash scripts/build_xlate_auto.sh --flavor release
bash scripts/build_nvaccel_auto.sh --flavor release
bash scripts/build_nvrmlegacy_auto.sh --flavor release

# Debug（保留调试符号/NVMTL_FLAVOR=dev；不覆盖 auto/staging，默认写入 tmp/nvmtl-build/debug-stage）
bash scripts/build_nvmtl_plugin_auto.sh --flavor debug
STAGE="$PWD/tmp/nvmtl-build/debug-stage" bash scripts/build_xlate_auto.sh --flavor debug
bash scripts/build_nvaccel_auto.sh --flavor debug
bash scripts/build_nvrmlegacy_auto.sh --flavor debug
```

- 插件日志宏：`plugin/nvmtl_log.h` 定义 `NVLOG` / `NVLOG_PERIODIC` / `NVLOG_ERROR`。
  - **Release**：正常 App 不执行日志格式化/互斥锁/字符串扫描；`NVLOG`/`NVLOG_PERIODIC` 只检查一次缓存全局
    `g_nvmtl_log_runtime`（默认 0）；错误/失败路径用 `NVLOG_ERROR` 直接写 `syslog(LOG_ERR)`。
  - **测试/诊断 opt-in**：需要日志的进程设置 `NVMTL_PROCESS_ENV=1`（并可用 `NVMTL_LOG_PATH=...`）时，
    release 仍打开完整文件日志，保持既有回归/探针行为。
  - **Debug**：不定义 `NVMTL_RELEASE`，定义 `NVMTL_DEBUG=1`，所有日志直接走完整文件+syslog 路径；带 `-g`。
- Release marker `NVMTL_FLAVOR=release`（无 `NVMTL_DEBUG=1`、无 dev request 名称）；Debug marker
  `NVMTL_FLAVOR=dev` + `NVMTL_DEBUG=1`。
- 部署验证：`bash scripts/log_flavor_test.sh` 检查 marker、log gate 符号、无 opt-in 不产生日志、opt-in 日志正常。
- `test175`（inline 安装 release 插件 `6d96497c…`）与 `test176`（回归复验）均 PASS；本机系统驱动路径
  `/Library/GPUBundles/NVMTLDriver.bundle` 已更新为 release 版本，重启后所有进程生效。

## 测试与自动化

自动化框架详见 `auto/README.md`（job 格式、preboot/postboot、AuxKC、Wi-Fi 重连、状态面板、恢复步骤）。

常用命令：

```sh
cd ~/sys/Nvidia驱动
bash auto/bin/nvauto status                       # 查看当前 job/阶段/最近结果
bash auto/bin/nvauto submit <jobfile> --run       # 提交并立即执行（会安装/重启或 inline）
bash auto/bin/nvauto results [job_id]             # 查看 summary.json
```

- 测试探针 `tmp/mtlprobe`：计算 fill、离屏渲染 clear+blit、IOSurface 系统内存回读，成功输出 `RESULT OK` 且 rc=0。
- GUI 探针 `tmp/presentprobe`：普通 Cocoa 应用枚举并选 NVIDIA Metal，CAMetalLayer 呈现到 Intel WindowServer；
  检查 drawable IOSurface 像素、WindowServer 窗口列表 `onscreen=1`，TCC 允许时再校 screencapture 像素。
- 功耗/热/睡眠准备检查 `scripts/powercheck.py <result_dir> <mtlprobe> <run_timeout.py>`：
  idle 温度采样、mtlprobe 负载、负载后温度、NVRMLegacy 状态、pmset 断言（无 PreventSystemSleep）、
  NVAccel/NVRMLegacy 是否定义 PM 钩子、kernel fault 扫描；成功输出 `RESULT OK`。
- 每个 job 的 `summary.json` / `summary.md`、`kernel.log`、`userland-nv.log`、`ioreg.txt`、`job.job`、
  `sysctl-pmset.txt` 等都保存在 `auto/results/<job_id>/`。

### 自动化循环（当前工作方式）

1. 提交 job 到 `auto/jobs/pending/<id>.job` 并 `--run`；`run_preboot.sh` 清空 staging、执行 `JOB_BUILD`、
   校验/备份 known-good、通过 `/usr/local/sbin/nvauto-root` 安装 kext/NVK/plugin、重建 AuxKC（必要时同步 U 盘 EFI），
   然后重启（`JOB_REBOOT=1`）。
2. 开机后用户级 LaunchAgent（`com.tomheaven.nvauto`）运行 `postboot.sh`：等待 `debug.nvaccel_headless=1`、
   确保 Wi-Fi、收集系统状态、执行 `JOB_TEST`、写结果，并按 `JOB_ACTION=agent` 以 `auto/prompts/iterate.md`
   启动下一轮 headless Claude。
3. 约束：不修改内置磁盘 EFI；不绕过 `scripts/rebuild_auxkc.sh`；kext/AuxKC 安装只通过 nvauto-root；
   不破坏 Wi-Fi 自动重连。

## 387 Legacy RM 兼容要点（已实现）

387 Web Driver RM 的类表/控制结构/句柄规则与 610 差异很大，NVRMLegacy、NVAccel 与 NVK 补丁中已处理：

- 调用方预选 `NvRmAlloc` 的 `hObjectNew`；`GPU_GET_NAME_STRING` 132B 旧布局；GR info 索引偏移 `-3`。
- per-device `FERMI_VASPACE_A` 注入；放行 `0x9067`/`0xa06c`；610 TSG 参数（8B）注入设备 VA。
- 通道类 `0xc06f`：`hObjectBuffer` 通过 `NVOS39 NvRmAllocContextDma2` 包装出的真实 ContextDma 满足；
  所有 `class 0x0002` 分配走 387 的 `NvRmAllocContextDma2`，避免空洞 ContextDma 泄漏与关闭挂起。
- 610 `GPFIFO_SCHEDULE` 3B 参数 → 387 1B `{bEnable}`；`NV2080_CTRL_CMD_GR_SET_CTXSW_PREEMPTION_MODE`
  610 32B → 387 16B；387 不存在的控制/类（`GET_CTXSW_MODES`、`GR_GET_GPC_MASK`、`GPU_GET_ENGINES_V2`、
  `SET_LG_SECTOR_PROMOTION`、事件类 `0x79`）在 NVK 侧静默跳过/轮询回退。
- Pascal `pte_kind` 翻译（`0xfe/0x01/0x2a/0x11/0x46/0x7b/0xc3`）；提交改用 Pascal `NV906F SEMAPHOREA..D`
  （acquire ACQ_GEQ / release RELEASE_WFI_EN+DIS），替代 Volta+ `NVC36F` 信号量。
- 资源释放：clientClose 自底向上释放叶子对象并打印状态；修复 `0x20801210` 16B 控制与退出挂起。
- NVAccel：60 s headless 检查（恢复 `MetalPluginName`、置 `debug.nvaccel_headless=1`）；
  TSENS `0x20460` 每 250 ms 采样并发布 `PerformanceStatistics: Temperature(C)`。

## 已知限制与注意事项

1. **无显示输出**：本机 GPU 显示引擎被 fuse 关闭（显示寄存器读回 `0xBADF1301` / `NV_PPRIV_SYS_PRI_ERROR_CODE_FECS_PRI_FLOORSWEEP`，
   `NV04_DISPLAY_COMMON (0x73)` 不可分配）；NVDA framebuffer 路线走不通，`NVDA,Display-A..F: Not usable` 是预期现象。
   不要试图让 NVAccel/WindowServer 接管显示；桌面始终在 Intel iGPU。
2. **开机后约 60 秒 Metal 设备才出现**：NVAccel 先隐藏 `MetalPluginName`，60 s headless 检查通过后才恢复。
   更早启动的应用只能看到 Intel iGPU。自动化测试会等待 `debug.nvaccel_headless=1`。
3. **系统睡眠/唤醒（S3）不支持**：legacy 387-RM 路径没有实现系统睡眠/唤醒（NVAccel/NVRMLegacy 二进制未定义
   `systemWillSleep`/`systemDidWake`/`setPowerState`/`registerPowerDriver` 等覆盖；387 RM 也不会被 suspend/resume；
   dGPU 在 S3 中可能掉电）。当前系统设为 `sleep 0` / `displaysleep 0` 并带 `-nodisplaysleepDC6`，
   不要依赖睡眠；若手动睡眠后唤醒，预期 NVIDIA 设备不可用，需重启恢复。休眠（hibernatemode 3/25）未测试。
4. **功耗/热**：test34（`scripts/powercheck.py`）验证无 PreventSystemSleep 断言、idle 温度 ~52–60 °C、
   负载后温度正常、无 kernel fault；NVAccel 每 250 ms 读一次 TSENS，CPU 开销可忽略。
5. **TCC 截图**：LaunchAgent postboot 上下文中 `screencapture -l` 会被 Screen Recording TCC 拒绝；
   presentprobe 以 IOSurface 回读 + WindowServer 窗口列表为准，TCC 允许时才做 screencapture 像素校验。
6. **诊断行**：NVMTL 日志中的 “layout reader ... does NOT match the measured build” 是诊断信息，对 legacy NVK 无害。
7. **SMBIOS**：当前 `MacBookPro15,2` 可用于这条 headless 路线，无需改为 `iMacPro1,1` 等带独显机型。
8. **U 盘 EFI**：boot-args 含 `nvaccel=1 nvrmlchan=1 -nodisplaysleepDC6`，`csr-active-config=0x0A43`，
   `AirportItlwm` 为带自动加入补丁的版本；内置磁盘 EFI 从未修改。
9. **AuxKC 备份**：`/Library/NullMoth/legacyrm/` 当前没有原始 `AuxiliaryKernelExtensions.kc.orig`，
   因此 `auto/restore_system.sh --yes` 会走“按当前非测试 kext 重建干净 AuxKC”的分支（helper 已实现并校验）。

## 自动化停用与系统恢复

详见 `auto/README.md` 第 7、8 节。摘要：

- 临时暂停：`bash auto/bin/nvauto pause`（恢复：`resume`）。
- **保留驱动、停止自动化**：`bash auto/disable_auto.sh`
  （创建 PAUSE、卸载并删除 LaunchAgent、删除 sudoers/root helper；不删驱动/结果/known-good；
  `auto/wifi.env` 含 Wi-Fi 密码，停用后建议 `rm -f auto/wifi.env`）。
- **彻底卸载测试驱动并恢复系统**：`bash auto/restore_system.sh --yes`
  （删除 NVDA* / NVRMLegacy / NVAccel kext，恢复或重建干净 AuxKC，删除 `/Library/GPUBundles` 下添加内容，并停用自动化）。
- **U 盘 EFI 恢复**：备份在 `/Volumes/EFI/EFI/OC/config.plist.bak_*` 与 `work/USB_EFI_*`；
  步骤见 `auto/README.md` 8.2。恢复后重启验证 `kmutil showloaded | grep -iE 'nvidia|nullmoth|nvaccel'` 无输出。
- `pmset` 恢复默认：`sudo pmset -a displaysleep 10; sudo pmset -b sleep 10`（自动化期间设过 0）。

## 关键测试里程碑（test13–test34）

| 测试 | 结果 |
| --- | --- |
| test13–test18 | NVK 工具链与 legacy NVK 构建；NVAccel 启动；通过 NVK pdev 初始化（SM 0x601→sm61）；Metal 设备枚举到 `vkCreateDevice` |
| test19 | headless 检查正确识别 AppleIntelFramebuffer，`debug.nvaccel_headless=1`，MetalPluginName 按预期恢复 |
| test21–test26 | 387 RM `NV_CHANNEL_ALLOC_PARAMS`、per-device VASPACE、`0x9067/0xa06c`、TSG 参数、`0xc06f` hObjectBuffer、`GPFIFO_SCHEDULE` 翻译；`vkCreateDevice`/队列/管线/缓冲成功，NVK 报 `NVK GP108-B api 1.3.363`；首个 fence 超时 |
| test27 | 定位 Volta+ `NVC36F` 信号量在 Pascal 不存在；设备枚举+管线/缓冲创建成功 |
| test28 | NVK 改用 Pascal `NV906F SEMAPHOREA..D`；compute fill / render clear+blit / IOSurface 回读全部 PASS（进程退出挂起） |
| test29–test30 | 退出挂起根因：`class 0x0002` 空洞 ContextDma 泄漏；改走 `NvRmAllocContextDma2` + 自底向上释放；`mtlprobe rc=0`，GUI 系统服务自动枚举 NVIDIA Metal |
| test31 | `0x20801210` 16B 布局翻译；NVK 跳过 387 不存在的控制/类；同 boot 连续两次 mtlprobe rc=0 RESULT OK |
| test32 | 8 顺序 + 4 并发 mtlprobe 全 PASS，kernel fault 0；presentprobe 呈现成功，唯一失败为 postboot TCC 截图限制 |
| test33 | presentprobe 改为 drawable IOSurface 回读 + 窗口列表校验（TCC 允许时再验 screencapture）；4 顺序 + 2 并发压力全 PASS，kernel fault 0 |
| test34 | `scripts/powercheck.py` 功耗/热/睡眠准备检查 PASS：idle 58–60 °C / 负载后 59 °C，mtlprobe rc=0 RESULT OK，PreventSystemSleep=0，NVAccel/NVRMLegacy PM 符号 0/0，NVRMLegacy 状态全 0，kernel fault 0 行，`RESULT OK`；随后停用自动化（s8 关闭） |

## 目录结构

| 路径 | 说明 |
| --- | --- |
| `src/nullmoth-nvidia-macos-driver/` | NullMoth 驱动源码（NVRM/NVAccel、NVRMLegacy、NVK 补丁等） |
| `src/mesa-git/` | Mesa 90a959eb（26.3.0-rc3）源码，用于构建 legacy NVK |
| `src/ogkm-610.57.04/` | NVIDIA open-gpu-kernel-modules 610.57.04 头文件（NVRMLegacy/NVK 构建） |
| `src/third_party/nvidia-webdriver/` | NVIDIA 387 Web Driver 原包（不改其二进制） |
| `scripts/` | 构建/安装/探针/诊断脚本（`mtlprobe.m`、`presentprobe.m`、`powercheck.py`、`build_*_auto.sh`、`build_legacy_nvk.sh` 等） |
| `auto/` | 自动化框架（job、preboot/postboot、known-good、staging、results、状态面板 `status_panel.html`、roadmap/AGENT_NOTES） |
| `tmp/` | 构建产物、探针二进制、工具链、历史日志（含 `tmp/pkg341/pkgroot` 解包的 3.4.1 驱动包） |
| `work/` | 中间构建输出与 USB EFI 历史备份 |
| `dist/` | 早期 U 盘 EFI 与 387 legacyrm 套件产物 |

---

## 附录 A：历史测试记录（#1–#12，2026-12-21～2026-12-22）

> 以下为早期 framebuffer / 内核套件阶段的详细记录，保留作历史参考；其中“下一步”等描述已被后续 headless/Metal
> 路线取代。最新逐轮记录见 `auto/state/AGENT_NOTES.md`。


### 2026-12-21 #1（USB EFI 注入，config sha `46a79667…`）

- 结果：系统正常启动（Wi-Fi、触控不受影响）；**dGPU 成功枚举**：`10de:1d52`（GP108BM GeForce MX250 的另一 PCI ID，不是先前猜测的 1d13），subsystem `1e83:3e21`（Huawei），PCIe x4 Gen3 (8.0 GT/s)，`system_profiler SPDisplaysDataType` 显示 NVIDIA 设备 "No Kext Loaded"。
- 5 个 kext 中只有 **`NVDAStartupWeb` 加载**；`NVDAResmanWeb`、`NVDAGM100HalWeb`、`NVDAGP100HalWeb`、`NVRMLegacy` 未加载。
- ioreg 中 dGPU 属性 `NVDAType = "Unsupported"` → NVDAStartupWeb 的 probe 走了失败分支（未创建 NVDAHal/NVDAgl nub，因此 resman 也不会匹配）。
- 离线排查：kext 签名有效、`kmutil print-diagnostics` 依赖 OK、依赖作用域内符号在 15.7.5 KC 中无缺失、`__LINKEDIT` 空间足够（排除这些原因）；怀疑 OpenCore 的 prelink 重链接阶段拒绝了这些 10.13 时期的 kext，需要 OpenCore 日志确认。
- 修改（已写入 U 盘 EFI，config sha `a1611f30…`）：
  - NVRAM 增加 `nvda_drv = <31>`（Data，ASCII "1"，High Sierra Web Driver 开关；与 `nvda_drv_vrl=1` 并行），并加入 NVRAM Delete 列表
  - `Misc → Debug → Target = 0x47`（0x01 日志 + 0x02 控制台 + 0x04 Data Hub + 0x40 文件日志），重启后可用
    `ioreg -lw0 -p IODeviceTree | grep boot-log | sort | sed 's/.*<\(.*\)>.*/\1/' | xxd -r -p`
    读取 OpenCore 日志（或在 U 盘 EFI 分区查看 opencore-*.txt）
- 旧 config 存档：`work/USB_EFI_config_v1_test1_20261221.plist`

### 等待 #2 测试

重启 USB EFI 后检查：
- `NVDAStartupWeb` probe 是否变为 `NVDAType = Web`（`ioreg -l -w0 -c IOPCIDevice | grep -A2 NVDAType` 或 PXSX 节点）
- OpenCore 日志里 `OC: Prelinked injection …` / `OCAK:` 行，定位 4 个 kext 未注入的原因

### 2026-12-21 #2（加了 NVRAM nvda_drv=<31> + Target=0x47，config sha `a1611f30…`）

- 结果仍只有 `NVDAStartupWeb` 加载；`NVDAType` 仍为 `Unsupported`（nvda_drv=<31> 已写入 NVRAM）。
- 从 U 盘 EFI 分区取到 OpenCore 日志（`/Volumes/EFI/opencore-2026-12-21-123952.txt`，已存 `tmp/opencore-log-test2.txt`）：
  ```
  OC: Prelinked injection NVDAResmanWeb.kext (...) - Invalid Parameter
  OC: Prelinked injection NVDAGM100HalWeb.kext (...) - Invalid Parameter
  OC: Prelinked injection NVDAGP100HalWeb.kext (...) - Invalid Parameter
  OC: Prelinked injection NVRMLegacy.kext (...) - Invalid Parameter
  ```
  说明是 OpenCore 的 prelink 重链接（`PrelinkedInjectKext` → `InternalLinkPrelinkedKext` → `InternalPrelinkKext`）返回 `EFI_INVALID_PARAMETER`；RELEASE 版 OpenCore 不输出 OCAK 的 DEBUG_INFO 细节，无法定位到具体步骤。

### #3 测试准备（2026-12-21 20:50）

- USB EFI 上把 OpenCore 换成官方 **OpenCore 1.0.7 DEBUG**（`work/OpenCore-1.0.7-DEBUG/`，OC/OpenCore.efi sha `5b8f26a5…` + BOOT/BOOTx64.efi）；原 MOD 版 OpenCore.efi / bootx64.efi 备份在 `work/USB_EFI_orig_boot_backup/`
- config（sha `9aef7f9e…`）：`Misc→Debug→LogModules = +OC,OCAK,OCMCO`（避免 DEBUG 日志撑满 256KB 缓冲把注入阶段的 OCAK 行挤掉；警告/错误不过滤），Target 仍为 0x47
- 诊断实验：`NVDAStartupWeb.kext` 的 Info.plist `IOKitPersonalities:NVDAStartup:NVDARequiredOS` 改为空字符串并重签（空则跳过 build 比较，用来区分 probe 失败是 OS 版本比较失败还是 Web 开关标志 r13b=0；二进制哈希 `16f1bb72…`）。如果 NVDAType 变 Web → 原先是 NVDARequiredOS 比较问题；若仍 Unsupported → 是 nvda_drv/nvda_drv_vrl 标志位问题。
- 重启后读 `opencore-*.txt` 里 `OCAK:` 行定位链接失败点。

### #3 测试（DEBUG OpenCore）→ 用户改用内置 EFI 启动；日志事后重新解析（结论已修正）

- 不是死机：U 盘 `opencore-2026-12-21-125314.txt`（已存 `tmp/opencore-log-test3-hang.txt`，771 行；文件 256KB 是 `OcSetFileData` 整块固定写带来的零填充）显示 OpenCore DBG-107 正常启动，逐个注入 kext 均 `Success`：
  - `AirportItlwm.kext` 注入 **Success**，只多 1 行 `OCAK: Local relocs 3281 …`，**没有**任何 0-value 行（依赖 IO80211Family / IOSkywalkFamily 都在 Boot KC）。之前把刷屏归罪于 AirportItlwm 是误判。
  - `NVDAStartupWeb.kext` 注入 Success（`Local relocs 306`）。
  - `NVDAResmanWeb.kext` 失败，日志给出确切原因：
    ```
    OCAK: Dependency com.apple.AppleGraphicsDeviceControl was not found for kext com.nvidia.web.NVDAResmanWeb
    OCAK: Dependency com.apple.iokit.IOGraphicsFamily was not found for kext com.nvidia.web.NVDAResmanWeb
    OCAK: Dependency com.apple.iokit.IONDRVSupport was not found for kext com.nvidia.web.NVDAResmanWeb
    OCAK: Vtable patching failed for kext com.nvidia.web.NVDAResmanWeb
    OC: Prelinked injection NVDAResmanWeb.kext (...) - Invalid Parameter
    ```
    这三个 Apple 图形 kext 在 `SystemKernelExtensions.kc`（pageable KC；见 `work/kc-syms/sys/` vs `boot/`），OpenCore 只对 `BootKernelExtensions.kc` 做预链接（`OcKernelReadAppleKernel` 只处理 boot.efi 打开的那一个 KC）。OpenCore 链接器在 KC 模式下对找不到的符号只记 0-value 放行，但 vtable 修补必须有父类 vtable，`InternalPatchByVtables` 失败 → `PrelinkedInjectKext` 返回 Invalid Parameter。**这是 OpenCore boot-KC 注入的结构性限制**：依赖 System KC kext 的 NVDAResmanWeb（及下游 HAL/bridge）不能靠 U 盘 EFI 注入加载。NullMoth 的安装路线用 `kmutil create` 同时链接 Boot+System KC 生成 AuxKC，才能链接它们。
  - 之后链接 `NVDAGM100HalWeb` 时（#3 配置里还开着）因依赖 NVDAResmanWeb 找不到，每个引用打一行 `OCAK: Symbol _ce*_STUB has 0-value`（记录到 519 行、278 个符号，时间 16.880→38.307s，约 0.04s/行）——**这才是 #3 慢/看似卡死的元凶**（`NVDAGP100HalWeb`/`NVRMLegacy` 同理且会更多）。非 unsafe 文件日志每行都把 256KB 缓冲整体写一遍 U 盘；用户 38 秒后换内置 EFI 启动。
- 另外 U 盘 config.plist 在 20:57 被外部工具重写过（oldConfig.plist 即当时的 63033 字节配置）。
- 21:00 做的 #4 配置（禁用 AirportItlwm、只留 NVDAStartupWeb+NVDAResmanWeb，sha `f19c2789…`）用户没有实际引导，已废弃。

### #5 测试准备（2026-12-21 21:30）— 恢复 WiFi、正常速度启动，只验证 NVDAStartupWeb probe

- 用户要求不禁用 WiFi、不要 AirportItlwm 刷屏；既然刷屏本来不是 AirportItlwm 造成的，直接恢复：
  - `Kernel→Add`：`AirportItlwm.kext` 恢复 Enabled=True（WiFi 正常）；`NVDAStartupWeb.kext` Enabled=True；`NVDAResmanWeb / NVDAGM100HalWeb / NVDAGP100HalWeb / NVRMLegacy` 条目保留但 Enabled=False（OpenCore 注入载入不了，避免无效失败与 0-value 刷屏）
  - OpenCore 换回原 MOD 1.0.7 版（`8d530429…`，来自 `EFI_USB_new`，不再是 DEBUG 版）；`Misc→Debug→Target = 0x41`（仅文件日志；RELEASE 版只记 WARN/ERROR，正常启动无额外耗时），`LogModules = +OC,OCAK,OCMCO`
  - 其余 NVIDIA 测试改动保留：`SSDT-dGPU-Off.aml` 禁用、iGPU 去掉 `disable-external-gpu`、boot-args 追加 `nvda_drv_vrl=1 gfxrst=4 keepsyms=1 debug=0x100`、`csr-active-config 0x0A43`、NVRAM `nvda_drv=<31>`（Add + Delete）
  - `NVDAStartupWeb.kext` 仍是 `NVDARequiredOS=""`（`16f1bb72…`）重签名的探测版
  - config sha `7731ab97…`（已写入 U 盘 EFI）；`scripts/prepare_usb_efi.py` 已改为生成这套配置
- 重启后请发我：
  - `ioreg -l -w0 | grep -E 'NVDAType|NVCLASS|NVArch'`（期望 `NVDAType = "Web"`；若成功，内核日志还应有 `NVDAStartupWeb: Web (set by nvda_drv_vrl)`）
  - `kmutil showloaded | grep -iE 'nvidia|nvrmlegacy'`
  - `log show --last boot --predicate 'process == "kernel"' | grep -iE 'NVDA|nvda' | head -30`
  - WiFi 是否正常
- 判读：若仍是 Unsupported → 不是 OS 版本锁，而是 Web 开关位（nvda_drv_vrl / nvda_drv）没生效；若变 Web → 下一步要加载 NVDAResmanWeb 只能走 AuxKC 路线（方法 B，会改本机 `/Library/Extensions` + AuxKC，需要同意；`--check` 只做临时链接测试不改系统，但要求 dGPU 可见，需在本 U 盘 EFI 启动后的系统里运行）

### #5 结果（2026-12-21 21:30，U 盘 EFI，config sha `7731ab97…`）— ✅ NVDAStartupWeb probe 成功

- `ioreg -l -w0 | grep -E 'NVDAType|NVCLASS|NVArch'`：
  ```
  "NVArch" = "GP100"
  "NVCLASS" = "NVDA"
  "NVDAType" = "Web"        ← dGPU (GFX0) 上：probe 走了 Web 成功分支
  "NVArch" = "GP100" / "NVDAType" = "Web"   ×2  ← NVDAHal / NVDAgl 两个 nub（createDriverNub 创建）
  ```
  第三次出现的两个没有 NVCLASS，是 probe 成功后为 NVDAResmanWeb 准备的 NVDAHal/NVDAgl nub。
- `kmutil showloaded | grep -iE 'nvidia|nvrmlegacy'`：只有 `com.nvidia.NVDAStartupWeb (10.3.3) 4F3B6943-…`（预期：NVDAResmanWeb 及 HAL/bridge 已禁用）。
- 内核日志：`Boot args: … nvda_drv_vrl=1 …`；`Sandbox: softwareupdated deny nvram-get nvda_drv`（softwareupdated 读 NVRAM，无害）；`(IONDRVSupport) NVDA,Display-A..F: Not usable`（没有 framebuffer 驱动接管显示输出，正常）。
- **关键结论**：与 #1/#2 相比，唯一差别是 `NVDARequiredOS` 从 `24G624` 变成空串 —— 空串跳过 build 比较后 probe 成功，说明先前失败的原因就是 `NVDARequiredOS="24G624"` 的 build 比较（probe 时机上 `sysctlbyname("kern.osversion")` 比较没通过；用户态 `sysctl -b kern.osversion` 返回 `24G624\0`）。因此以后走 AuxKC 路线时也不要用当前 build 当锁，保持空串（安装脚本已改）。
- 启动速度正常、无 OCAK 刷屏；WiFi（AirportItlwm）与触控保持启用。
- 顺带验证：OpenCore 注入的 NVDAStartupWeb 使用 Info.plist personality 的 `NVDAType=Web` 与 `NVDARequiredOS` 均按预期读取（personality 属性即 IOKit service 属性）。

### #6 测试准备（AuxKC / 方法 B，2026-12-21 21:40）

- `sudo bash scripts/install-legacyrm-15.sh dist/legacyrm-kit --check` 第二次运行通过（修掉 `cp -RX` 问题后）：
  `dependencies resolve` → `every kext links into a test kernel collection` → `LEGACYRM_CHECK_OK`。说明 kmutil 能把这 5 个 kext（含依赖 System KC vtable 的 NVDAResmanWeb）完整链接进 AuxKC。
- U 盘 EFI 已改为 **AuxKC 模式**（`python3 scripts/prepare_usb_efi.py --auxkc`，config sha `6f6c5a51…`）：
  - 5 个 NVIDIA 的 `Kernel→Add` 条目**全部 Enabled=False**（kext 改由 AuxKC 加载，不与注入重复）
  - 其余不变：dGPU 启用（`SSDT-dGPU-Off` Enabled=False、iGPU 无 `disable-external-gpu`）、boot-args 带 `nvda_drv_vrl=1 gfxrst=4 keepsyms=1 debug=0x100`、`nvda_drv=<31>`、`csr-active-config 0x0A43`、`AirportItlwm` 启用、MOD 1.0.7 OpenCore（`8d530429…`）、`Target 0x41`、`LogModules +OC,OCAK,OCMCO`
  - 5 个 kext 仍在 `OC/Kexts` 里（仅禁用条目，方便回退到 #5 配置：`python3 scripts/prepare_usb_efi.py` 再拷 config.plist）
- 接下来需用户同意后运行正式安装（会改本机 `/Library/Extensions` + AuxKC；可 `--uninstall` 回滚）：
  ```sh
  cd ~/sys/Nvidia驱动
  sudo bash scripts/install-legacyrm-15.sh dist/legacyrm-kit
  ```
  脚本会把 `NVDARequiredOS=""` 的 5 个 kext 放进 `/Library/Extensions`（原文件备份到 `/Library/NullMoth/legacyrm/replaced-<time>`），再 `kmutil load -p …` 让 macOS 重建 AuxKC（可能需要在“系统设置 → 隐私与安全性”里批准并重启）。
- 重启请走 U 盘 EFI（dGPU 已启用）。启动后检查：
  ```sh
  kmutil showloaded | grep -iE 'nvidia|nvrmlegacy'     # 期望 5 个都加载（NVDAResmanWeb / NVDAGM100HalWeb / NVDAGP100HalWeb / NVRMLegacy / NVDAStartupWeb）
  ioreg -l -w0 | grep -E 'NVDAType|NVCLASS|NVArch'      # 期望仍 NVDAType=Web，且出现 NVDAHal/NVDAgl 的匹配节点
  log show --last boot --predicate 'process == "kernel"' | grep -iE 'NVDA|NVRM|nvidia' | head -80
  ```

### #6 结果（2026-12-21 21:41，AuxKC 首次启动，config `6f6c5a51…`）— AuxKC 里只有 4 个 kext，缺 NVDAStartupWeb

- 安装脚本（无 `--check`）跑完并重启 U 盘 EFI（5 个 NVIDIA 注入条目全禁用）。`kmutil inspect -a x86_64` 显示 `/Library/KernelCollections/AuxiliaryKernelExtensions.kc` 含 NVDAResmanWeb、NVDAGM100HalWeb、NVDAGP100HalWeb、NVRMLegacy，**没有 NVDAStartupWeb**；`/var/db/KernelExtensionManagement/AuxKC/CurrentAuxKC/com.apple.kcgen.instructions.plist` 的 `kextsToBuild` 同样没有 `com.nvidia.NVDAStartupWeb`。
- 启动结果：`kmutil showloaded` 只有 NVDAResmanWeb(187) + NVRMLegacy(188)；内核日志 `(NVRMLegacy) NVRMLegacy: ready on 10de:1d52`；`ioreg` 没有任何 `NVDAType/NVCLASS/NVArch`（NVDAStartupWeb 没跑 → GFX0 没被设 `NVCLASS=NVDA`/`NVDAType=Web` → NVDAResmanWeb 的 personality 要求父 IOPCIDevice 带这两个属性，因此没匹配上；NVDAGP100HalWeb 也因没有 `nubType=NVDAHal` nub 没加载）。
- 根因（统一日志 21:40:24，`log show --start … --info --debug`）：
  ```
  kernelmanagerd: loading extension from in-kernel fileset: com.nvidia.NVDAStartupWeb (will start, will match)
  ```
  安装是在 #5 那次启动的会话里做的，当时 U 盘 EFI（#5 config）用 OpenCore 把 NVDAStartupWeb 注入进了 BootKernelExtensions.kc；kernelmanagerd 认为它已经在当前内核文件集里，于是重建 AuxKC 时跳过了它（其余 4 个当时被禁用，所以正常进了 AuxKC）。
- 修复（不改系统的混合模式，#7）：OpenCore 注入 NVDAStartupWeb（#5 已验证 probe 成功并创建 NVDAHal/NVDAgl nub），其余 4 个由 AuxKC 加载。U 盘 EFI config 已换回 #5 的 `7731ab97…`（NVDAStartupWeb Enabled=True，其余 4 个 Enabled=False；AirportItlwm 仍启用）。
- 下次重启（U 盘 EFI）后检查：
  ```sh
  kmutil showloaded | grep -iE 'nvidia|nvrmlegacy'      # 期望 NVDAStartupWeb / NVDAResmanWeb / NVDAGP100HalWeb / NVRMLegacy（NVDAGM100HalWeb 匹配 GM100，不会加载，正常）
  ioreg -l -w0 | grep -E 'NVDAType|NVCLASS|NVArch|NVDA,NVMac'
  log show --last boot --predicate 'process == "kernel"' | grep -iE 'NVDA|NVRM|nvidia' | head -100
  ```
- 备注：若以后在没有注入 NVDAStartupWeb 的启动里执行 `sudo kmutil load -p /Library/Extensions/NVDAStartupWeb.kext`（或系统升级触发 AuxKC 重建），NVDAStartupWeb 可能进入 AuxKC，此时再用 OpenCore 注入会造成重复，应改用 `python3 scripts/prepare_usb_efi.py --auxkc` 的全禁用配置。

### #7 结果（2026-12-21 21:50，混合模式：OpenCore 注入 NVDAStartupWeb + AuxKC 加载其余 4 个，config `7731ab97…`）— 5 个 kext 全部加载/匹配，但 `NVDA::rmStart failed`

- `kmutil showloaded`：NVDAStartupWeb(93)、NVDAResmanWeb(141)、NVDAGP100HalWeb(142)、NVRMLegacy(164)。内核日志：`(NVDAGP100HalWeb) NVDAGP100HAL loaded and registered`、`(NVRMLegacy) NVRMLegacy: ready on 10de:1d52`。
- ioreg：GFX0 下 NVDAHal / NVDAgl（IOService nub，NVArch=GP100），IONDRVSupport 创建 `NVDA,Display-A..F` 6 个 IONDRVDevice（compatible=NVDA,NVMac，父属性 NVCLASS=NVDA/NVDAType=Web）→ NVDAResmanWeb 的 `NVDA` 实例匹配成功（每个 display 节点一个）。GFX0 属性：NVDA,noEFI=true、NVCAP、NVDA,Features=00080000、VRAM,totalsize=0、rom-revision="preset 1.0.0"、nvrm-claimed=Yes；BAR1=256MB @0x4000000000、ROM 512KB @0x94000000 等资源已分配。
- **失败**：`(NVDAResmanWeb) NVDA::rmStart failed`（×2，21:50:48.013），随后 `(IOGraphicsFamily) GFX0-0x30a-A..F: newUserClient failed: ... 0xe00002be ... NVDA`、`(IONDRVSupport) NVDA,Display-B..F: Not usable`。NVDA framebuffer 未 start；显示仍只有 Intel UHD 620；系统无 panic，WiFi/触控正常。
- 反汇编（`tmp/nvdaresman.s`）：`NVDA::InsertNode`（0x0e10）在 "NVDA,Display-*" 分支里取父 IOPCIDevice 后调用 `NVDA::rmStart(provider, card)`（0x13d0），失败打印该消息；rmStart（0x15dc）映射 BAR/写 config/读 PMC 后调 0x623d0 → 0x61d89（RM osInit：0x60dcf 卡初始化、0x61c4f、0x61adb、0x70f8、`DevinitInitializeDevice` 等，任一步失败返回 0）。具体失败步骤需 RM 自己的日志。
- 测试 #8 准备（config sha `a61e3c7b…`，已写入 U 盘 EFI）：NVRAM Add 加入 `NV_RMNvLog = "0xC00040B0"`（ASCII；NVDAResmanWeb 的 NV_ override 机制从 IODeviceTree:/options 读 `NV_<name>`，`osReadRegistryDword` 先查 NV_ override）。按 OGKM `nvlog_defs.h`：bit31 INITED=1，bits30:29 timestamp=64bit(2)，bits28:25 runtime level=0，bits23:8 buffer size=64KiB(0x40)，bits7:0 flags=0xB0（RING(0)|NONPAGED(0x10)|LOCKING_STATE(0x20)|OCA(0x80)）。该值被接受时内核日志应有 `NVRM: Override 'NV_RMNvLog' active: 0xc00040b0`，随后是 RM 的 DBG 日志（kprintf/IOLog）。
- 备用：若日志未出现，反汇编显示 `doDriverIO`（0x212c12 附近）在 `RMDumpNvLog==1` 且收到特定 RM control（码 0x1f/0x20/0x2b/0x3d/0x3e/0x4f）时调用 `nvlogDumpToKernelLog`（base64 前缀 `nvrm-nvlog:`）；可再加 `NV_RMDumpNvLog=1` 尝试。

### #8 结果（2026-12-21 22:08，config `a61e3c7b…`，NV_RMNvLog=0xC00040B0）

- 内核日志确认 override 已生效：`(NVDAResmanWeb) NVRM: Override 'NV_RMNvLog' active: 0xc00040b0 (3221242032)`（22:08:46.736），8ms 后 `NVDA::rmStart failed`（46.744）。但没有 RM 的文本 DBG 日志。
- 原因（`tmp/nvdaresman.s`）：RM 打印核心 0x2cbc8 把消息编码成二进制记录推进环形缓冲（0x2c4b4 → buffer push 函数，只有 RING/NOWRAP，无 kprintf 路径）；唯一会把缓冲打到内核日志的是 `nvlogDumpToKernelLog`（0x2c6b3，base64 行 `nvrm-nvlog:`），而它只被 `doDriverIO`（0x212ca8，RMDumpNvLog==1 且 RM control 为 0x1f/0x20/0x2b/0x3d/0x3e/0x4f 时）调用 —— 需要 NVDA user client，但 rmStart 失败使 `newUserClient` 全部返回 `0xe00002be`（kIOReturnNoResources），触发不了。
- 另：`NVRMLegacy: ready on 10de:1d52` 不代表 rmStart 成功（`NvRmIsInitialized` 只是读模块级 bool，在 rmStart 之前已为真）。
- **测试 #9 准备**：诊断补丁 `scripts/patch_resman_nvlog.py`（只动 AuxKC 用到的 `/Library/Extensions/NVDAResmanWeb.kext`，原 bundle 备份为 `.nvlogpatch-orig`）：
  - 把 `NVDA::InsertNode` 失败块开头 0x143c 的 `leaq r14, [NVDA::rmStart failed]`（7 字节）改成 `call 0x2eeae5; nop; nop`；0x2eeae5 处（未用的 `__cstring` "NvAPI Test Success!"，__TEXT 段 r-x）放 13 字节 cave：`call 0x2c6b3; leaq r14, [msg]; ret`，之后原 xorl/movq/`call _kprintf`/`call _IOLog` 照常执行（call 指令有外部重定位，不含在补丁范围内）。
  - 重新 ad-hoc 签名（codesign --force -s -），已在 tmp 副本上验证通过（sha 44c9b457… → 072798d5…，codesign --verify --strict OK，--restore 可还原为原 sha）。
  - `NV_RMNvLog` 改为 8 KiB：`"0xC00008B0"`（bits23:8=8 KiB，dump 约 170 行 base64 而不是 1300+ 行），config sha `ff5c9557…` 已写入 U 盘 EFI。
  - 操作（sudo）：`sudo python3 scripts/patch_resman_nvlog.py` → `sudo kmutil load -p /Library/Extensions/NVDAResmanWeb.kext`（重建 AuxKC）→ 重启 U 盘 EFI。日志里应出现多行 `nvrm-nvlog: <base64>`；解码后可把记录里的 fileId/lineId 与 rmStart/0x61d89 中 nvlogPrint 调用的常量（如 0x6320000=Devinit 失败、0x6A11000=通用失败、0x1650000/0x16D0000=0x60dcf 失败等）对应，定位失败步骤。事后 `sudo python3 scripts/patch_resman_nvlog.py --restore` + `sudo kmutil load -p …` 恢复。

### #9 结果（2026-12-21 22:39，config `ff5c9557…`，重建 AuxKC 使诊断补丁生效）— ✅ RM nvlog 导出成功，定位到失败点 = VBIOS 获取失败

- 内核日志确认 `NVRM: Override 'NV_RMNvLog' active: 0xc00008b0` 且出现 352 行 `nvrm-nvlog: <base64>`（`tmp/nvlog_lines.txt` → `tmp/nvlog.bin`）。完整解码：352 行 base64 每行 48 字节拼成 16.8KB；开头 352 字节为头部，之后两个 8KiB 缓冲（tag `"1prt"` flags 0xB0、`"2prt"` flags 0xB2，写指针 0x674），从缓冲偏移 0x20 起为记录流；每个缓冲解出 84 条相同记录。
  - 记录格式：`[args(按 n)][ts_hi][ts_lo][desc1][desc2]`；`desc1=0xA0000000|fileId`、`desc2=0xC0000000|(n<<18)|lineId`。`fileId = edi&0xffffff`，`lineId = esi>>16`，`n = 该调用 nvlogPrint_printf4 的参数个数`（esi 低 16 位为参数类型掩码）。
  - 84 条记录（按执行顺序）：
    - 0: fb4dbc:0x00c2（RM 核心初始化，args 两个栈地址）
    - 1–16: 04ca2b:0x1e5/0x207/0x215/0x26f + 0x2b6/0x2bb ×6（NVDA::InsertNode 创建 6 个 display 节点）
    - 17: 04ca2b:0x0415（NVDA::rmStart 入口，0x1608）
    - 18–23: 43729f:0x00bf ×6，args `[寄存器, 0xbadf1301]`：`0x612004, 0x620038, 0x620838, 0x621038, 0x640200, 0x640210`（GP100 HAL 的寄存器读后检查 `gpuSanityCheckRegRead` 0x10d2d2，`testb $0xe` 判 PBUS_INTR_0(0x1100) PRI 中断位置位后记录，0x10d408）
    - 24: fb4dbc:0x028b（NVDA 显示对象初始化：subsystem-id 字段为 0，无害）
    - 25–72: fb4dbc:0x0372 ×48（`"AAPL%02d,T%d"` 注册表属性不存在，48=6 display×8，正常）
    - 73: df7895:0x167c（VBIOS 模块 0x97b55：ROM 首字 != 0xAA55/0xBB77/0x4E56）
    - 74: df7895:0x0697 arg=0（0x96ddd：0x97b55 返回非 0 后记录）
    - 75–76: 43729f:0x00bf `[0x619480, 0xbadf1301]`、`[0x619f04, 0xbadf1301]`（GP100 HAL VBIOS 辅助函数读寄存器）
    - 77: 547dbb:0x0058（GP100 HAL 0x146fb9 取 VBIOS 数据失败返回 0xFFFF）
    - 78–79: 同 76/77 再来一次
    - 80: df7895:0x167c（第二次 ROM 签名检查失败，0x97a8b 调用 0x97b55）
    - 81: df7895:0x00f2（0x96ddd 在 0x979f7 调用 `osIntf->*0x368(0xc0000, size, 1, 3, 0)` 映射物理 0xC0000 传统 VGA ROM 区返回 NULL，0x97aad 记录）
    - 82: fb4dbc:0x06a1 arg=0（RM osInit 0x61d89 通用失败 0x622d0）
    - 83: 04ca2b:0x058b（NVDA::rmStart 失败 0x187a）
- **定位**：`0x61d89` 在 0x61005（显示属性初始化）之后调 `0x61c4f` 取 VBIOS（disp 对象 `[gpu+0x2090]` 的 `*0x170` 方法 = 0x96ddd，因没有 `NVDA,BMP` 属性而传入空缓冲）。0x96ddd 依次尝试：
  1. 注册表 `vbios`/`vbiosSource` 属性（此 387 构建里 0x5f130/0x5f13b/0x5f125 是返回 0x56 的桩，路径无效）；
  2. ROM 读（`romImgRdWord(type=3, gpu, …)` 经 `*0x368(gpu)` 读 BAR0+0x300000）→ 非 VBIOS 签名（0x167c）；
  3. GP100 HAL 的 VBIOS 数据获取（0x146fb9）→ 读寄存器 0x619480/0x619f04 得到 `0xBADF1301` → 判定失败（547dbb 0x58）；
  4. `osIntf->*0x368(0xc0000, size, 1, 3, 0)` 映射物理 0xC0000 返回 NULL（0xf2）。
  最终 0x96ddd 返回 0xFFFF → 0x61c4f 返回 0 → 0x61d89 0x62068 跳到失败 0x622c8（日志 0x6a1）→ rmStart 失败（0x58b）。
- **关于 0xBADF1301**：按 OGKM `dev_pri_ringstation_sys.h`，`NV_PPRIV_SYS_PRI_ERROR_CODE = bits31:8`，`0xBADF1301>>8 = 0xBADF13 = NV_PPRIV_SYS_PRI_ERROR_CODE_FECS_PRI_FLOORSWEEP`（硬件 PRI 报“floorsweep”类寄存器访问错误；0x1100 NV_PBUS_INTR_0 的 PRI 位同时挂起，所以 HAL 记录了这些“Possible bad register read”）。说明这些读的是 GP108 上被 floorsweep（裁掉）的块，多半是 GP100 系 HAL 通用代码的良性告警，不是 GPU 失联。
- **下一步思路（测试 #10）**：Mac 真机的 `NVDA,BMP` 属性就是 VBIOS 镜像；RM 的注册表二进制读取 `osReadRegistryBinary` 先查 NV_ 覆盖（NVRAM 变量 `NV_<name>`，`0x7fa4`，二进制模式会打印 `NVRM: Override '<name>' active (length N)`），查不到再走注册表属性。所以只要把本机 dGPU 的 VBIOS 镜像以 DeviceProperties（路径 `PciRoot(0x0)/Pci(0x1c,0x0)/Pci(0x0,0x0)`，属性名 `NVDA,BMP`，Data）或 NVRAM `NV_NVDA,BMP` 注入，让 `0x61c4f` 读到缓冲，0x96ddd 就会走“外部缓冲”分支（0x9711f→memcpy，不再走 ROM/0xc0000 路径）继续解析 VBIOS。
- VBIOS 镜像获取：在 U 盘 EFI 的 OpenCore 配置里已把 `Misc->Tools` 的 `UEFI Shell`（OpenShell.efi）设为 Enabled=True、Auxiliary=False（config 新 sha `aeb38077…`，旧配置备份 `config.plist.bak_before_ueshell`）。下次重启 U 盘 EFI → 选择 UEFI Shell → 用 `pci` / `pci BB DD FF -i` 找 10DE:1D52 及其 BAR0/ROM BAR（测试 #7 里 macOS 分配的是 ROM 512KB@0x94000000、BAR0 16MB@0x93000000，rmStart 会把 config 0x04|=6、0x30|=1 打开 memory decode+ROM enable），再用 OpenShell 的 `dmem <addr> <size> -MMIO > 文件` 把 ROM dump 到 U 盘 ESP；或直接读 BAR0+0x300000 看是否有效。取到 VBIOS 二进制后注入再测。
- 测试 #10 准备（VBIOS dump）：U 盘 EFI 的 `Misc->Tools` 中 `UEFI Shell`（OpenShell.efi）改为 Enabled=True / Auxiliary=False（config sha `aeb38077…`，旧配置备份 `config.plist.bak_before_ueshell`）；ESP 根目录与 `EFI/OC/Tools/` 各放了一份 `startup.nsh`：`@echo -off` / `cd > cwd.txt` / `pci > pci.txt` / `pci 0 1C 0 -i > rp05.txt`（只读探查，不写内置 EFI）。用户重启 U 盘 EFI 选 UEFI Shell 后可自动（或手动）执行并把 pci/rp05 输出留在 U 盘 ESP，回到 macOS 后读取，用于确定 10DE:1D52 的 Bus/Dev/Func、BAR0 及 ROM BAR 在 UEFI 下的地址，再决定 `dmem -MMIO` dump VBIOS 的地址/大小。
- 测试 #10（2026-12-22 00:06）：用户提取到本机 dGPU 的 VBIOS `MX250_VBIOS_86.08.40.00.73.rom`（262144 字节，sha256 `6b0d08bc…`；头 0x55AA、版本 86.08.40.00.73、PCIR@0x170 `10de:1d52` class 000203、NPDE 里子系统 `1e83:3e21`；0x2C800 起为 0xFF 填充）。`scripts/prepare_usb_efi.py` 增加：把该 ROM 作为 DeviceProperties `NVDA,BMP`（Data，262144 字节）注入 dGPU 路径 `PciRoot(0x0)/Pci(0x1c,0x0)/Pci(0x0,0x0)`（可用 `NO_VBIOS=1` 关闭、`VBIOS_ROM=` 指定文件）。生成的 config sha `2cd95b21…`（452721 字节）已写入 U 盘 EFI。仍为混合模式（OpenCore 只注入 NVDAStartupWeb，其余 4 个来自 AuxKC——AuxKC 里现在 5 个都有，测试 #9 在此配置下正常进入 rmStart）、保留 NV_RMNvLog=0xC00008B0 与 NVDAResmanWeb 诊断补丁（失败时仍会自动 dump nvlog）。预期 0x61c4f 读到 NVDA,BMP，0x61d17 调 `*0x170`（0x96ddd）时 0x9711f 走外部缓冲分支；若仍失败则看新 nvlog 的 df7895/其他记录。

### #10 结果（2026-12-22 00:09，config `2cd95b21…`，NVDA,BMP 注入）— ✅ rmStart 成功；framebuffer 仍未启动，卡在 super `IONDRVFramebuffer::enableController` → `checkDriver` → `NVDA::doDriverIO` 返回非 0

- 启动日志 `tmp/boot_0012_kernel.txt`（`log show --last boot --info --debug` 内核部分，4.3MB）：
  - 加载：`NVDAStartupWeb(94)`、`NVDAResmanWeb(142)`、`NVDAGP100HalWeb(143)`、`NVRMLegacy(186)`（NVDAGM100HalWeb 未加载，正常）。`Refusing new kext com.nvidia.NVDAStartupWeb ... already loaded` 是混合模式下 OpenCore 注入与 AuxKC 重复的已知无害提示。
  - `NVRM: Override 'NV_RMNvLog' active: 0xc00008b0` 出现；**没有** `NVDA::rmStart failed`，也没有 `nvrm-nvlog:` dump → rmStart 成功（VBIOS 注入生效，0x96ddd 走外部缓冲分支）。
  - ioreg（用户提供）：GFX0 有 `NVDA,BMP`；6 个 NVDA 实例（`NVDA,Display-A..F`，第一个 `0x100000598`）有 `nv-stats`、`IOFBUIScale`、`IOPMStrictTreeOrder`，子节点含 `AppleMCCSControlModule`、`AppleUpstreamUserClientDriver`、`AGPM`；GFX0 下有 `NVDAinitgl` nub（`NVDAinitgl_created` 属性）→ `NVDA::enableController` 已走完 InsertNode 成功、NVDAinitgl 创建，进入 super enableController。
  - 失败日志：`(IONDRVSupport) NVDA,Display-A..F: Not usable`，紧跟 `(IOGraphicsFamily) GFX0-0x30a-A..F: newUserClient failed: 0 0xe00002be 0x100000598 NVDA`；没有 `IOFBGammaWidth/IOFBCount/IOFBCurrentPixelClock/IOFramebufferUserClient/display0`。
- 反汇编根因（之前“vtable slot 0xbf0 = RESERVED 未覆盖”的结论是 __ZTV 符号地址与 vptr（__ZTV+0x10）相差 0x10 的误算；按 vptr+offset 重新核对）：
  - `IONDRVFramebuffer` vtable（`__ZTV17IONDRVFramebuffer` 0x14a38cc8，vptr 0x14a38cd8）：vptr+0x5c0=start(0x14a30852)、+0x5c8=stop(0x14a307b4)、+0x9b8=enableController(0x14a31254)、+0xaf0=doDriverIO(0x14a31ebe)、+0xaf8..0xbe8=`_RESERVEDIONDRVFramebuffer1..31`（0x14a366dc..0x14a36970）、+0xbf0=**checkDriver**(0x14a322f6)、+0xbf8=iterateAllModes、+0xc00=getResInfoForMode、+0xc08=getResInfoForArbMode、+0xc10=validateDisplayMode、+0xc18=setDetailedTiming、+0xc20=getCurrentConfiguration、+0xc28=doControl、+0xc30=doStatus、+0xc38=makeSubRange、+0xc40=findVRAM、+0xc48=undefinedSymbolHandler（vtable 到此结束，0xc50/0xc58 为 0）。
  - `NVDA` vtable（`__ZTV4NVDA` 0x5f81e0，vptr 0x5f81f0）按同一 vptr 偏移：0x5c0=start(0x9f6)、0x5c8=stop(0xbe0)、0x778=newUserClient(0x42ca)、0x9b8=enableController(0x321c)、0xaf0=doDriverIO(0x1d7c)、0xc48=0x3fda、0xc50=createNVDCNub(0x516a)、0xc70=0x88c、0xc78=0x5de0；**checkDriver（vptr+0xbf0）等 vtable 尾部槽在 NVDA 中为 0，kmutil vtable patch 填入父类实现**（与 10.13 布局一致，RESERVED 区保持 ABI，不存在错位）。
  - 实际链条：`NVDA::enableController` 末尾经 GOT `*0x9c8(__ZTV17IONDRVFramebuffer)` 调 `IONDRVFramebuffer::enableController`（0x14a31254）→ 0x14a312ef `callq *0xbf0(vptr)` 调 **`checkDriver()`**（0x14a322f6）→ 返回非 0 且非 0xfffffc19 → 打 `"%s: Not usable\n"`（0x14a312fc）→ enableController 返回错误 → framebuffer 未启用；之后 `IOFramebuffer::newUserClient` type 0 路径在 0x149ebf4b `call *0x978(vptr)` = `IOFramebuffer::open()`（0x149f56fc）失败（r13=0）→ 返回 `0xe00002be`（kIOReturnNoResources），即日志里的 `newUserClient failed`（不是 RESERVED 槽问题）。
  - `IONDRVFramebuffer::checkDriver` 逻辑：① `[this+0x218] != 0` 直接返回 0；② 读 `rdx=[this+0x1d8]`，调 `(*(vptr+0xaf0))(this, 0, rdx, 0x87, 4)` = `NVDA::doDriverIO(0, [this+0x1d8], 0x87, 4)`，返回值非 0 直接返回该错误；③ 成功则再做 `_doStatus(0xa)/_doControl(5)/_doControl(0x1d)/setInfoProperties/_doStatus(8)/_doStatus(0x14)/_doStatus(0x15)` 并设 IOFBGammaWidth/Count/HeaderSize，返回 0（这些返回值不决定成败）。
  - `NVDA::doDriverIO`（0x1d7c）selector 0x87 路径：入口门禁 `[this+0x330]`（`NVDA::start` 0xb6c 置 1，boot-arg `nv_disable_ndrv` 时清 0）与 `OSCompareAndSwap(1,1,[this+0x478])`（start 0xb19 置 1）；随后 `__IONDRVLibrariesInitialize([this+0x390])`（0x390 是 InsertNode 设的 provider = IONDRVDevice "NVDA,Display-X"）；`[this+0x328]` 分配 RM 上下文（大小 0x2b2804()）；getWorkLoop + 3 个中断源；对 `[this+0x390]` 读 `AAPL,RegEntryID`、`getParentEntry(gIOServicePlane)` 并 cast 成 IOPCIDevice（GFX0）；若 `[this+0x490]`（NVDC 对象）为 0 则 `GFX0->getChildIterator(gIOServicePlane)` 找 NVDC 子节点，找不到 → 返回 `0xe00002f0`；否则 glkOpen，加锁后调 0x2b1400 分发器。
  - `NVDA::createNVDCNub`（0x516a，InsertNode 末尾 0x1d4a 经 `*0xc50(vptr)` 调用，返回值被忽略、InsertNode 仍返回成功）：`NVDC::withBoardNumber(board)` 创建 NVDC（继承 `AppleGraphicsDeviceControl`，vtable `__ZTV4NVDC` 0x5f9df8）→ `init()` → `[NVDC+0x88]=NVDA*` → attach 到 `NVDA->getProvider()->getProvider()`（GFX0）→ `NVDC::start(GFX0)`（0x99a8：先 `0x2d7044` 填 [NVDC+0x120] 配置，再调 `AppleGraphicsDeviceControl::start` = IOService::start，成功返回 1）→ 存 `[NVDA+0x490]`。
  - 0x2b1400 分发器 selector 0x87（0x2b144a）：校验 ctx，`RegistryEntryIDCopy`，`[ctx+0x6398]=[NVDC+0x120]`，若干初始化，`0x2c4bd6("nativeNDRV")`，然后 `NVDA::getIOPCIDevicePropertyFromRegistry`（0x5cb0 经 `provider->getProvider()`=GFX0 `getProperty`）读 `device-id`/`vendor-id`/`revision-id`（失败打 nvlog `0x1494`/`0x149e` 并返回 0xe00002bc）→ 调用 0x5d3b，失败返回 `0xffffffed`；范围外 selector 返回 `0xffffffce`/`0xffffffe5`。
  - 所以 doDriverIO 的非 0 返回值可能来自：`0xe00002d5`（0x330/0x478 门禁或 CAS 失败，nvlog `0x33c`）、`0xe00002f0`（NVDC 找不到）/`0xe00002bd`（createNVDCNub 内失败，nvlog `0x1184`）、`0xffffffed`（0x2b1400 内 0x5d3b 或前序失败），或中断源/glkOpen 失败（nvlog `0x34f/0x35b/0x363/0x36f/0x37b/0x387/0x3c5`，这些一般只记日志不直接返回）。

### #11 测试准备（诊断补丁改挂在 doDriverIO 出口，导出 nvlog 定位失败分支）

- `scripts/patch_resman_nvlog.py --dodriverio`：把 `NVDA::doDriverIO` 唯一出口 0x2153 的 7 字节 `44 89 f0 48 83 c4 58`（`movl %r14d,%eax; addq $0x58,%rsp`）改成 `e8 8d c9 2e 00 90 90`（`call 0x2eeae5; nop; nop`）；0x2eeae5 的 20 字节 cave（"NvAPI Test Success!"）放 15 字节：
  `50`（push rax，仅为满足 call 前 16 字节栈对齐）`e8 c8 db d3 ff`（call 0x2c6b3 nvlogDumpToKernelLog）`58`（pop rax）`44 89 f0`（movl %r14d,%eax）`e9 62 36 d1 ff`（jmp 0x2156，即原 addq $0x58,%rsp + pops + retq）。
  这样**所有** doDriverIO 出口（含早期错误返回）都会先 dump RM nvlog 再原样返回；r14d=返回值、r12d=selector 均在 callee-saved 寄存器，dump 不破坏。
- 已对原版（校验 ORIG_SHA `44c9b457…`）打补丁并 ad-hoc 重签：`/Library/Extensions/NVDAResmanWeb.kext` 二进制签名后 sha `da1f7e9a…`（打补丁未签名时 `0ff789a1…`），CDHash `3045f20c…`；备份 `.nvlogpatch-orig` 仍为原版。之前的 rmStart 失败 dump 补丁已先 `--restore` 撤销（如需切回：`sudo python3 scripts/patch_resman_nvlog.py`）。
- `sudo bash scripts/rebuild_auxkc.sh` 已重建并发布 AuxKC（含 5 个 NVIDIA kext，CDHash 已写入 KextPolicy）；验证 AuxKC 内 `NVDAResmanWeb`（base 0x40a000）0x40c153 处为新 site、0x6f8ae5 处为 cave。
- 新增 `scripts/decode_nvlog.py <kernel_log> [--all] [--raw out.bin] [--max N]`：从内核日志提取所有 `nvrm-nvlog:` base64（每 64 字符一行、每段以 `=` 补齐结束，整个 blob 16800 字节），定位 `1prt`/`2prt` tag（tag+4 flags、tag+8 pos；记录从 tag+0x14 开始，按 `[n args][ts_hi][ts_lo][desc1][desc2]`、`n=(desc2>>18)&0xfff`、长度 (n+4)*4 解析）并打印 `fileId:lineId n args`。已用 #9 数据验证（1prt 0x16c / 2prt 0x218c，84 条，pos 0x674）。
- U 盘 EFI config 未变（仍是 `2cd95b21…`，NVDA,BMP + NV_RMNvLog + 混合模式）。下次重启 U 盘 EFI 后请执行并把输出留给我：
  ```sh
  /usr/bin/log show --last boot --info --debug --style compact --predicate 'process == "kernel"' > ~/sys/Nvidia驱动/tmp/boot_test11_kernel.txt
  ioreg -p IOService -l -w 0 > ~/sys/Nvidia驱动/tmp/ioreg_test11.txt
  kmutil showloaded | grep -iE 'nvidia|nvrmlegacy' > ~/sys/Nvidia驱动/tmp/showloaded_test11.txt
  ```
  （至少前两条；日志里应有 `nvrm-nvlog:` 行，可能多组，每个 NVDA 实例的 doDriverIO 出口各 dump 一次。）
- 判读要点（记录里 `04ca2b` 的 lineId = `esi>>16`）：InsertNode 依次有 `0x1e5`（入口）、`0x207`/`0x215`（Display-X 分支/display-cfg）、六个实例各 `0x2b6/0x2bb`、结尾 `0x586`（createNVDCNub 调用后）；`0x58b`=rmStart 失败；`0x1184`=createNVDCNub 失败；doDriverIO 相关：`0x33c`=CAS/门禁失败，`0x34f/0x35b`=hotplug 中断源失败，`0x363/0x36f`=audioHDCP 中断源，`0x37b/0x387`=HDCPReady 中断源，`0x3c5`=glkOpen 失败；`0x1494/0x149e`=读 GFX0 `device-id`/`vendor-id`/`revision-id` 失败（属性缺失或非 OSData）；若只有 `0x586` 之后没有任何 doDriverIO printf 记录 → 失败在无日志分支（多半是 NVDC 未找到 `0xe00002f0`，可对照 ioreg 是否有 `NVDC` 子节点，或 0x2b1400 深处失败）。结合 ioreg 中 GFX0 子节点（`NVDC`、`NVDAinitgl`）可确定下一步修法。

### #11 第一次尝试结果（2026-12-22 约 00:5x，U 盘 EFI）— ❌ 诊断补丁自身写错导致 kernel panic（已修复并重建 AuxKC）

- 现象：U 盘 EFI 启动等 10-20 秒才出 Apple 进度条，过半后花屏（panic 画面），进不了系统；改用本机 EFI 能进系统（触控板偶发不识别是已知 VoodooInput race，与本次改动无关；Voodoo 系列 kext 由本机 EFI 的 OpenCore 注入，不在 AuxKC/`/Library/Extensions` 里）。
- Panic（WindowServer 进程 pid 161，U 盘 EFI 启动）：`Kernel trap at 0xffffff7f99000156, type=14 page fault`，backtrace：`NVDAResmanWeb NVDA::doDriverIO + 0x3da` ← `IONDRVSupport checkDriver + 0x51` ← `IONDRVFramebuffer::enableController + 0xa1` ← `NVDA::enableController + 0x4e4` ← `IOGraphicsFamily IOFramebuffer::open + 0x615` ← `IOFramebuffer::newUserClient + 0x187` ← `NVDA::newUserClient + 0xb3`。RIP 0x...00156 = kext base+0x2156，R12=0x87（selector），RAX=R14=**0xffffffed**。
- 修复原因：`NVDA::doDriverIO` 出口 0x2153 的 7 字节（`movl %r14d,%eax; addq $0x58,%rsp`，0x2153..0x2159）被上一版补丁改成 `call cave; nop; nop`，cave 里再用 `jmp 0x2156` 返回 —— 但 0x2156 已被当作立即数覆盖（原 addq 在 0x2156..0x2159，一起被覆盖了），而且 `call cave` 压入的返回地址留在栈上使栈错位 → 跳到 rel32 中间执行导致 page fault。
- 修正后的 `--dodriverio` 补丁（`scripts/patch_resman_nvlog.py`）：
  - site 0x2153：`e9 8d c9 2e 00 90 90`（`jmp 0x2eeae5; nop; nop`）——用 jmp 不压栈，rsp 在 0x2153 处正好 16 字节对齐，cave 里可直接 `call dump`；
  - cave 0x2eeae5（17 字节）：`e8 c9 db d3 ff`（call 0x2c6b3）`44 89 f0`（movl %r14d,%eax）`48 83 c4 58`（addq $0x58,%rsp）`e9 64 36 d1 ff`（jmp 0x215a，即原 `pop rbx; pop r12..r15; pop rbp; retq`）。
  - 已在副本上验证跳转目标（0x2c6b3 / 0x215a），应用到 `/Library/Extensions/NVDAResmanWeb.kext`（sha 44c9b457…→签名后、CDHash 3fd60a0a…），`scripts/rebuild_auxkc.sh` 重建发布 AuxKC（0x40c153 处 `e98dc92e009090 5b41…`，0x6f8ae5 处 `e8c9dbd3ff4489f04883c458e96436d1ff` 已验证）。
- 从 panic 寄存器得到的关键信息：`doDriverIO` 返回 **0xffffffed**。该值在整个 NVDAResmanWeb 中只在 0x2b154c 设置，进入它只有两条路（0x2b1400 的 selector 0x87 分支，0x2b144a）：① `call 0x5d3b`（经 `NVDA::getIOPCIDevicePropertyFromRegistry` 0x5cb0 读 GFX0 的 `device-id`/`vendor-id`/`revision-id`；失败会打 nvlog `0x1494`/`0x149e`）返回非 0；② 0x2b1813 `NvRmControl(hClient=[buf+8], hObject=[buf+0x14], 0x730102 = NV0073_CTRL_CMD_SYSTEM_GET_NUM_HEADS, params, 0xc)` 返回非 0（0x2b181a `jne 0x2b154c`）。（`buf` = `[NVDC+0x120]`，即 `[ctx+0x6398]`；成功路径会先把读到的 vendor/device/revision 写入 buf+0x24/0x26/0x28，再做 NvRmControl。）下一次启动的 nvlog dump 中出现 `04ca2b:0x1494` 或 `0x149e` → 是①属性读取失败；否则是②NvRmControl 失败（或更早的 nvlog 记录指出原因）。
- 本机 EFI 启动后已重建 AuxKC 含修正补丁；请再次用 U 盘 EFI 启动（应不再 panic，最多仍 "Not usable"）并按 #11 命令保存日志。

### #11b 结果（2026-12-22，U 盘 EFI，修正后的 doDriverIO 出口 dump 补丁）— 定位到 `NvRmAlloc(class 0x73 = NV04_DISPLAY_COMMON)` 返回 `NV_ERR_INVALID_CLASS (0x22)`

- 无 panic、能进系统；`tmp/boot_test11_kernel.txt`（3.73MB，3872 行 `nvrm-nvlog:` = 11 个 dump，全部在 01:00:40.715–40.726 的 11ms 窗口内，与 6 条 `NVDA,Display-A..F: Not usable` + `newUserClient failed ... 0xe00002be ... NVDA` 交错）。`tmp/nvlog_test11.txt`（`scripts/decode_nvlog.py` 解码，11 个 dump 为累积快照，最后 dump#10 含完整时间线 196 条记录）。
- 时间线（`04ca2b` = NVDA 源文件）：
  1. 实例 A enableController → InsertNode → `04ca2b:415` rmStart → RM osInit 成功（`fb4dbc:69b`）→ `04ca2b:571` → **createNVDCNub → NVDC::start → 0x2d7044**：`NvRmAllocRoot` 得 hClient `c1d00030`，`NvRmAllocDevice`、`NvRmAlloc(class 0x2080)` 成功，随后 `NvRmAlloc(hClient=c1d00030, hParent=0x02000000, hObject=0x02007313, hClass=0x73)` **失败**：RM 记 `502d18:cc` arg `0x73`（0xdd22a 类查找失败）、`cc6a34:39a` arg `0x22`（NV_ERR_INVALID_CLASS）、`cc6a34:39d` 四参数，`0x2d7044` 返回 `0xe00002bc` → NVDC::start 失败 → createNVDCNub 记 `04ca2b:1184` → rmStart 记 `04ca2b:586` 后仍返回成功。
  2. 实例 A super enableController → checkDriver → doDriverIO(selector 0x87)：glkOpen 失败记 `04ca2b:5c1/5f1` 与 `3c5`（无 nvAccelerator，仅继续）；dispatcher 0x2b1400 selector 0x87 用 NVDC buffer 里的 `hClient=[buf+8]=c1d00030`、`hObject=[buf+0x14]=0x02007313` 调 `NvRmControl(0x730102 = NV0073_CTRL_CMD_SYSTEM_GET_NUM_HEADS)` 失败 → `0xffffffed` → dump#0 → "Not usable A"。
  3. 之后每个实例（B–F）的 enableController 先触发 `NVDAUser::ndrv_api`（selector 0x80，经 IONDRV 用户态 NDRV API）：dispatcher 的 selector 0x80 处理器在 `0x2b183c` 自建 RM 客户端（`NvRmAllocRoot` → `NvRmAllocDevice` → class `0x2080` → **class `0x73`**），同样因 `502d18:cc 0x73` / `cc6a34:39a 0x22` / `cc6a34:39d [c1d00040..c1d00044, 0x04000000..0x08000000, ...7313, 0x73]` 失败（hParent 高位 = `0xc0 + 字母('B'..'F') + bus(2)`，即各 NVDA,Display 实例的字母），`cc6a34:1015` 清理；selector 0x80 处理器在分配 class 0x73 前检查 `buf+0x7c & 2`（`nv_displayless`/`RmForceGridDisplayless` 标志，未置位）。
  - 另外：`NVDA::enableController` 自身（0x321c）的入口 `0x8a6` 日志首次因 nvlog 尚未激活而丢失（record 0 是 `fb4dbc:c2` HAL 注册/初始化日志）；`04ca2b:959` 是 enableController 中 VRAM 映射日志。
- **根因**：RM 的 class DB 没有 `NV04_DISPLAY_COMMON (0x73)`，返回 `NV_ERR_INVALID_CLASS`。这与 GPU 的显示引擎是否“存在”有关：387 RM/HAL 用 fuse 选项 `0xff000077` 读显示熔丝寄存器 `BAR0+0x21c04` bit0（1 = display fused off / displayless；参考 nouveau 补丁与 nvdriver `class_db.rs` 的同一逻辑，后者用 option `0xff00003b` → fuse word 0xc04）。GP100 HAL 中：
  - fuse 接口模板 `0x189430`（`fuseHalIfacesSetup`）slot `+0x60`（接口偏移 `+0x270`）= `0x106ed8`：调 slot `+0x40`（偏移 `+0x250`）以 option `0xff000077` 查询，`out = (result == 0)`；
  - slot `+0x40`：模块 `0x37` = `0x107534`，模块 `0x38–0x3d` = `0x107770`→`0x107534`；→ `0x106f2c` → `0x106b66`；option `0xff000077` → `0x106d15`：`esi=0x21c04, r14d=1`，读寄存器后 `andl (%rbx),%r14d; movl %r14d,(%r15)`（`0x106d42`）。
  - HAL 内多个 `gpuFuseSupportsDisplay` 风格包装（`0x916af`/`0x973b3`/`0xa0653`/`0x170b55`）都调用 `[gpu+0x1ff0]+0x270`（即 `0x106ed8`），故都走该 fuse 位。
- 其他：`0x106b66`/`0x106f2c` 在 HAL 对象 `+0xb31` 非 0 时直接 out=0 返回（日志 fileId `0xe8ba52` line `0x12c1` 未出现 → 该分支未走）；selector 0x87 handler 0x2b144a 也对 `0x6110(r15)` 门控；`0xff00003b` 在 387 HAL 里走 `0x32f30`（disp HAL 接口模板内）：调 fuseReadOption(0xff00003b)（经 0x10646e 默认返回 0xffff）+ `prbEncGpuRegImm(0x21c00)`，忽略状态，不是 0x21c04 的读取路径。

### #12 测试准备（强制 GP100 HAL 显示熔丝查询返回“display present”，2026-12-22）

- 新脚本 `scripts/patch_gp100hal_dispfuse.py`：只改 `NVDAGP100HalWeb` 的 `0x106b66` 中 option `0xff000077` 的 case（`0x106d15`，7 字节）：
  - 原 `be 04 1c 02 00 eb 0c`（`movl $0x21c04,%esi; jmp 0x106d28`）→ `45 31 f6 eb 28 90 90`（`xorl %r14d,%r14d; jmp 0x106d42; nop; nop`）；`0x106d42` 原代码 `movl %r14d,(%r15); xorl %ebx,%ebx; movl %ebx,%eax; ... ret` → out=0、返回成功（display present）。其他 fuse option 不受影响（选项 `0xff00006e..0xff000077` 共用跳转表，但只改入口 9 = 0x106d15）。
  - 已应用到 `/Library/Extensions/NVDAGP100HalWeb.kext`（原版 sha `64ff452c…` → 打补丁未签名 sha `6062bf57…`；备份 `.dispFuse-orig`；ad-hoc 重签后 sha `54f64091…`、CDHash `58f4da31…`），并保留 `NVDAResmanWeb` 的 `--dodriverio` nvlog dump 补丁（CDHash `3fd60a0a…`），用 `scripts/rebuild_auxkc.sh` 重建发布 AuxKC（核对 AuxKC 里 GP100 HAL 新字节 `4531f6eb289090` 在 0x36bd15；Resman cave 仍在 0x40c153/0x6f8ae5）。
  - 恢复：`sudo python3 scripts/patch_gp100hal_dispfuse.py --restore` + `sudo bash scripts/rebuild_auxkc.sh`。
- U 盘 EFI config 未变（`2cd95b21…`：SSDT-dGPU-Off 禁用、NVDA,BMP、NV_RMNvLog=0xC00008B0、混合模式）。下次用 U 盘 EFI 启动后保存：
  ```sh
  /usr/bin/log show --last boot --info --debug --style compact --predicate 'process == "kernel"' > ~/sys/Nvidia驱动/tmp/boot_test12_kernel.txt
  ioreg -p IOService -l -w 0 > ~/sys/Nvidia驱动/tmp/ioreg_test12.txt
  kmutil showloaded | grep -iE 'nvidia|nvrmlegacy' > ~/sys/Nvidia驱动/tmp/showloaded_test12.txt
  ```
- 判读要点：nvlog 里若不再出现 `502d18:cc 0x73` / `cc6a34:39a 0x22` / `04ca2b:1184`，说明 class 0x73 已可分配；随后看是否出现新的 RM 记录（显示引擎初始化、NvRmConfigGetEx 等失败）以及是否不再有 `Not usable`；若仍报 class 0x73 invalid，则说明 fuse 位不是（唯一）门控，下一步用 UEFI Shell `dmem 93021C00 20 -MMIO` 读硬件熔丝并查其他 displayless 门控（如 RM 的 class DB/engine 初始化路径）。

### #12 结果（2026-12-22 01:46，U 盘 EFI，GP100 HAL 强制 display present）— ❌ 补丁生效但 class 0x73 仍 INVALID_CLASS；确认本机 GPU 为 displayless（显示引擎被 floor-sweep）

- 现象不变：`NVDA,Display-A..F: Not usable` + `newUserClient failed 0xe00002be`；无 panic。`tmp/showloaded_test12.txt`：NVDAStartupWeb(91)/NVDAResmanWeb(149)/NVDAGP100HalWeb(150)/NVRMLegacy(161) 均加载。
- nvlog（`tmp/nvlog_test12.bin`，11 个 dump）：这次 2prt 缓冲（8 KiB，flags 0xb2）被写满（pos 0x1ffc，291 条记录），后续记录进入 1prt 缓冲（flags 0xb0，记录从 tag+0x10 起，pos 随 dump 增长 0xb4c→0x10ec，共 195 条；两缓冲是同一个环形日志的前后两段，`decode_nvlog.py` 目前对 1prt 的新布局解析失败，需从 O+0x10 按同一 `[args][ts][desc1][desc2]` 格式解析）。
- **补丁确实生效**：RM osInit 里出现了 #11b 完全没有的显示引擎初始化记录（fileId 来自 NVDAGP100HalWeb 的 disp 代码：`cfb908`、`a4b129`、`b1635e`、`21f895`、`d7069d`、`5ee5ed`（大量寄存器/数组 dump）、`3a5e40`、`276b8c`、`2c8c58` 以及 Resman 的 `11463d`/`bb24d3`/`f1b8ab` 等；显示初始化耗时数秒，`11463d:1f5` 轮询等待记录 3 次，`5ee5ed:1c05` 参数 0 记录 4 次（`0x1242d7` 找不到 display device 返回 0x1f）；`43729f:bf` 新增坏读 `0x610018`、`0x612018`、`0x627400`、`0x627100`）。之后 osInit 仍以 `fb4dbc:69b` 成功结束。
- **但 class 0x73 仍然失败**：rmStart 尾部 createNVDCNub→NVDC::start 再次出现 `502d18:cc 0x73`、`cc6a34:39a 0x22`、`cc6a34:39d [c1d00020, 0x02000000, 0x02007313, 0x73]`、`04ca2b:1184`；各实例的 ndrv_api selector 0x80 也仍以 `cc6a34:39a 0x22` 失败（`c1d00030..34`，hParent 0x04000000..0x08000000，字母 B..F 等）。selector 0x87 仍返回 `0xffffffed` → `Not usable`。
- **硬件原因确认**：GP100 HAL 的静态类表（HAL 数据 0x19a4d0/0x19a6f0/0x19a920/0x19ab40 四个 chip 变体，每个都是 `{classId, engDesc}` 对）里都有 `{0x73, 0xd1755e00}`（0xd1755e00 = OBJDISP 引擎描述符；另含 0x9571/0x9072/0x90ec/... 等 display 类）。运行时类 DB 过滤会移除“引擎缺失”的类（Resman 0x151d24 循环：`*0x518(pGpu,classId)`→引擎对象，检查 `[+0x130]`/`*0x128`，缺失则 `*0x1b0(pGpu,classId)` 清类；末尾 `isDisplayless()` 为假时 `*0x1c0(pGpu,0xa083)` 删除 GRID_DISPLAYLESS 类，对应 OGKM `gpuStatePreInit` 的 `gpuRemoveMissingEngineClasses(ENG_KERNEL_DISPLAY)` / 删除 `NVA083_GRID_DISPLAYLESS`）。
- 关键证据：补丁让显示初始化代码去读的显示引擎寄存器（`0x610018`、`0x612018`、`0x627400`、`0x627100`，均在 0x61xxxx/0x62xxxx PDISP 显示寄存器区）全部返回 `0xBADF1301`（`NV_PPRIV_SYS_PRI_ERROR_CODE_FECS_PRI_FLOORSWEEP`），并且显示初始化轮询超时/找不到 display device——说明该 MX250（PCI class 030200 3D controller）的**显示引擎在硬件上被 fuse 关闭 / floorsweep 了**（displayless SKU；早在 #9/#11b 中的 0x612004/0x620038/0x620838/0x621038/0x640200/0x640210/0x619480 坏读也是同一片显示寄存器区）。因此 RM 将 OBJDISP 引擎判为缺失并清掉 display 类（含 0x73），这是硬件/固件层面的客观限制，不是补丁或配置问题。
- **结论**：本机这条 NVDA framebuffer 路线（依赖 `NV04_DISPLAY_COMMON` 0x73）在此 GPU 上走不通；`Not usable` 是预期结果。RM 其余部分（GR/CE/FB/内存/channel 等）在 #10 注入 VBIOS 后已能正常初始化（rmStart 成功、osInit 完成）。
- **下一步方向（headless / Metal）**：本笔记本屏幕由 Intel iGPU 驱动，并不需要 NVIDIA framebuffer；NullMoth legacyrm 的用户态栈（NVK `nvk-legacy-rm` + NVAccel Metal 插件）通过 `NVRMLegacy` 桥直接调用 NVDAResmanWeb 导出的 RM API（只允许 channel/memory/GR/CE 等类，不含 0x73），不需要 NVDA framebuffer。可转向验证/构建这条 headless 路线（当前 kit 因缺少已审核的 legacy NVK 构建而拒绝 `--nvk`；需要按 docs/MAXWELL-PASCAL.md 构建 legacy NVK + NVAccel 用户态包，并验证 NVRMLegacy 在 RM 初始化完成后的连接/分配/通道创建；注意 NVRMLegacy 在 `NvRmIsInitialized()` 为真时即打印 ready（#12 中 01:46:26.374，早于实际 rmStart 01:46:33.964 的 osInit），用户态连接若早于 RM 初始化可能会失败，需要重试/等待）。
- **清理**：已用 `patch_gp100hal_dispfuse.py --restore` 与 `patch_resman_nvlog.py --restore` 还原 `/Library/Extensions` 中的 NVDAGP100HalWeb/NVDAResmanWeb 原版（sha 64ff452c… / 44c9b457…），并用 `scripts/rebuild_auxkc.sh` 重建发布干净的 AuxKC（已确认不含补丁字节；AuxKC 中 NVDAResmanWeb CDHash 070e98de…）。U 盘 EFI config 未变（仍含 `NV_RMNvLog`，无副作用）。
