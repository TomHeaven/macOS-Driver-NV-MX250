# tools/ScreenCap.app — 固定路径抓屏 helper（Screen Recording / TCC）

## 为什么需要它
macOS 的「屏幕录制」授权绑定在可执行文件的代码身份上。之前的测试脚本每次修改源码都会重新编译
`tmp/vidcap`、`tmp/vidpace`、`tmp/framepace/*` 等 unsigned 小工具，二进制 hash 变化后旧授权失效，于是系统
反复弹出「需要打开系统设置」授权提示。本 helper 放在固定路径、编译一次后不再重编译，作为唯一的抓屏入口。

## 文件
- `tools/ScreenCap.app`：已打包并 ad-hoc 签名的 app bundle，`CFBundleIdentifier = com.tomheaven.screencap`，
  可执行文件 `tools/ScreenCap.app/Contents/MacOS/screencap`。**授权后不要再重编译/替换这个 App**，否则 TCC 可能重新询问。
- `tools/screencap.c`：源码（只在需要新增功能时重编译并重新打包；重编译后需重新授权）。
- `tools/screencap_io.py`：Python 调用和 SCAP1 原始流解析辅助模块（默认调用 ScreenCap.app 内的可执行文件）。
- `tools/screencap_barcode.py`：基于 helper 的条码条带采样/解码模块，替代旧的 tmp/vidcap 与 tmp/vidpace。

## 权限
在 **系统设置 → 隐私与安全性 → 屏幕录制** 里只保留/添加 `tools/ScreenCap.app`（可点击 + 选择该 App；
旧的 `vidcap`、`vidpace`、`recttest`、`streamtest`、`cgcap`、`presentprobe` 等临时工具条目可删除）。

```bash
# 只检查，不弹窗；有权限返回 0，没有返回 3 (TCC_DENIED)
tools/ScreenCap.app/Contents/MacOS/screencap --preflight

# 需要触发系统授权流程时（注意：background launchd 上下文不能弹 UI，建议直接用系统设置 + 添加）
tools/ScreenCap.app/Contents/MacOS/screencap --request-permission
```
如果不需要抓屏，测试脚本应在调用前检查 `CGPreflightScreenCaptureAccess()` 或 `--preflight`；无权限时记录
`TCC_SKIP` 并跳过，而不是反复触发弹窗。

## 用法
```bash
# 列出显示器（bounds 为 point，mode_px 为实际像素尺寸，例如 1500x1000 pts -> 3000x2000 px）
tools/ScreenCap.app/Contents/MacOS/screencap --list

# 抓 16 秒、15 Hz、全屏原始 BGRA 流 + 时间戳 TSV
tools/ScreenCap.app/Contents/MacOS/screencap --seconds 16 --fps 15 --out tmp/cap.raw --tsv tmp/cap.tsv

# 只抓一个区域（参数为 display points）并保存 PPM 帧
tools/ScreenCap.app/Contents/MacOS/screencap --seconds 2 --fps 5 --rect 0,0,400,200 --out /dev/null --ppm-dir tmp/cap_ppm

# 固定抓 N 帧（覆盖 --seconds）
tools/ScreenCap.app/Contents/MacOS/screencap --count 1 --out /dev/null --ppm-dir tmp/cap_one
```
选项：
- `--fps F`：目标采样率（默认 10；0 为尽可能快）
- `--rect X,Y,W,H`：`CGDisplayCreateImageForRect` 区域，单位 display points
- `--display ID`：默认主显示器
- `--out FILE`：SCAP1 原始流（可省略，若只写 `--ppm-dir`）
- `--ppm-dir DIR`：每帧写 `frame_%06lu.ppm` 和 `frames.tsv`
- `--tsv FILE`：逐帧时间戳 `t_ms frame cap_ms w h bpr`
- `--allow-prompt`：无权限时允许继续调用捕获 API 以触发系统弹窗（默认不弹窗，直接返回 TCC_DENIED/3）
- `--quiet`：不打印摘要

## SCAP1 原始流格式（小端）
文件头 24 字节：
```
char magic[8] = "SCAP1\0\0\0"
u32 version = 1
u32 pixel_format = 0   # BGRA8
u32 header_size = 24
u32 reserved = 0
```
之后重复记录，每条记录头 32 字节 + 数据：
```
u64 t_ns        # 本帧捕获结束时间（相对开始，ns）
u64 cap_ns      # 本帧捕获耗时（ns）
u32 width, u32 height, u32 bytes_per_row, u32 data_len
bytes data_len  # BGRA8，按 bytes_per_row 对齐
```
Python 读取：
```python
import sys; sys.path.insert(0, "tools")
import screencap_io as sc
for f in sc.iter_raw("tmp/cap.raw"):
    print(f["t_ns"]/1e6, f["w"], f["h"], len(f["data"]))
```

## 与旧抓屏工具的关系（已统一）
- `scripts/ppt_video_order.py`、`scripts/video_pace_bench.py` 已改用 `tools/screencap_barcode.py` →
  `tools/ScreenCap.app`，不再编译/调用 `tmp/vidcap`、`tmp/vidpace`。
- `scripts/chrome_gui_test.py`、`scripts/presentprobe.m` 也改为通过 `tools/ScreenCap.app` 抓取；
  旧的 `scripts/vidcap.c`、`scripts/vidpace.c` 已移到 `tmp/legacy_capture_src/`。
- 无权限时 `run` 返回 `rc=3` 且 stderr 含 `TCC_DENIED`；测试 runner 识别为 `SKIP(TCC)`，不要当作视频播放失败。
