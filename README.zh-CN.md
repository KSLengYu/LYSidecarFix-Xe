# SidecarFix-Xe

[English](README.md)

面向 [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx)（`XeMTLDriver.bundle`）Intel Xe 核显黑苹果笔记本的用户态随航（Sidecar）修复组件。

> 说明：搭配 [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx) 的 `XeEncVT` H.264 硬编与 `XGDR` 表面同步已可在有线随航下工作；无线随航在 Xe 核显硬编端持续快速拖窗时仍有偶发卡顿（未解决，见下方局限说明）。

## 双档编码说明（置顶）

`XeGfx.kext` 目前只点亮了 `GT0` 渲染/计算单元，未接入 `GT1` VDBOX 硬件编码器；同时 `avconferenced` 沙盒会拦截 `libvulkan_intel.dylib`，系统默认的 `VideoProcessing` 在 HEVC 下直接报 `-12902` 断开，切回 H.264 又会落到单核 `ftvc.sw`（仅 9.7 fps）。本仓库保持纯 Apache 2.0 协议，采用“系统内置编码保底 + 可选 `x264` 满帧加速”两档机制（Core Ultra 7 255HX、`2420 × 1668` 实测）：

1. 系统内置 `VideoToolbox` 保底（默认）：接管 `VideoProcessing`，从单核 `ftvc.sw` 切到系统自带多线程 `com.apple.videotoolbox.videoencoder.h264`（`CAVLC`、16 分片、`AllowFrameReordering=0`）。零外部依赖，装完即用；普通办公打字与局部刷新 60 fps，全屏大窗口连续快速拖动 27.2–32.2 fps。
2. 可选 `libx264` 60 fps 加速：执行 **install.sh** 时若检测到本机装有 x86_64 版 `libx264*.dylib`（`/usr/local/lib`、`/opt/homebrew/lib` 或通过 `LIBX264_PATH` 指定），脚本会将其拷入 `/Library/GPUBundles/XeMTLDriver.bundle/Contents/MacOS/libx264_sidecar.dylib` 并重签名，供沙盒内的 `avconferenced` 运行时 `dlopen` 调用。4 分片 `ultrafast` + `zerolatency`（`crf=23`、`vbv-maxrate=28000`、`vbv-bufsize=1400`）下，`2420 × 1668` 随航实测 59.96 fps（`Lost=0, FIR=0`）。

仓库本身不包含也不静态链接任何 GPL 代码。

## 做了什么

- 由 `XeMTLDriver` 在 `avconferenced`、`SidecarDisplayAgent` 与 `vcp*` 进程启动时自动加载 **libxevencvt.dylib**，不改 OpenCore / EFI，也不装 kext。
- 拦截 `CGDisplayStream` 强制按原生 `BGRA`（`0x42475241`）抓屏，绕开 `WindowServer` 的 Metal YUV 转换卡顿，再由 16 分带 AVX2 BT.709 线程组写入 12 槽 `420v` `IOSurface` 环形池（`2420 × 1668` 单帧转换约 1.3 ms）。
- 在 `AVConference` 协商阶段剔除 RTP Payload 100（HEVC），让 Mac 与 iPad 协商到单分块（1-tile）60 fps H.264（Payload 123）。
- 在 Xe + NVIDIA 混合双显机型上通过 **com.sidecarfix-xe.sysctl.plist** 自动开启 `debug.nvaccel_pageoff_unlocked_wait=1`；若 **nvmtl-dgpu.txt** 未将随航进程划给独显（或独显处于 `0W D3cold`），自动走核显/CPU 随航而不唤醒独显。

## 环境要求

- 支持 AVX2（`hw.optional.avx2_0 = 1`）的 x86_64 macOS，已安装 Xcode Command Line Tools（`clang`）。
- 已安装 [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx) **v0.5** 及以上版本的 `XeMTLDriver.bundle`。
- iPad 随航可通过 USB 或 AWDL 无线正常配对。

## 安装与卸载

```bash
git clone https://github.com/KSLengYu/SidecarFix-Xe.git
cd SidecarFix-Xe
sudo ./install.sh
```

后续若想开启 `x264` 满帧档，在本机装好 x86_64 版 `x264`（例如 `brew install x264`，或传入 `sudo LIBX264_PATH=/路径/libx264.dylib ./install.sh`）后重新运行一次 `sudo ./install.sh` 即可。

卸载并清理全部文件：

```bash
sudo ./uninstall.sh
```

## 状态检查

连接随航后查看 `avconferenced` 日志：

```bash
/usr/bin/log show --last 2m --style compact --predicate 'process == "avconferenced" AND eventMessage CONTAINS "SidecarFix-Xe"'
```

正常连接会输出 `SidecarFix-Xe: ready in avconferenced (tier=apple-vt ...)`（或 `tier=x264`）以及 `CGDisplayStream ... fmt=0x42475241 cpu420=1`。

## 环境变量

仅在 `avconferenced`、`SidecarDisplayAgent` 与 `vcp*` 内生效：

| 变量 | 作用 |
| :--- | :--- |
| `SIDECARFIX_ENCODER=vt` | 即使存在 **libx264_sidecar.dylib** 也强制走系统内置 `VideoToolbox` 保底档 |
| `SIDECARFIX_ENCODER=x264` | 优先启用 `x264` 档（缺失时自动退回 `VideoToolbox`） |
| `SIDECARFIX_MODE=native420` | 关闭 AVX2 `BGRA -> 420v` 转换，维持系统原样 `420v` 采集 |
| `SIDECARFIX_DEBUG=1` | 每秒在 `os_log` 输出 `CGDS_RATE` 采集帧率与 AVX2 转换耗时 |
| `SIDECARFIX_FORCE_XE=1` | 双显机型上忽略 **nvmtl-dgpu.txt**，强制使用 `SidecarFix-Xe` |
| `SIDECARFIX_DISABLE=1` | 临时禁用全部 Hook |

## 局限

- 无线随航在 [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx) Xe 核显硬编（`XeEncVT`）端持续快速拖窗时仍有偶发短暂卡顿，未修。
- 画面传输格式为 H.264 `4:2:0`（`420v`），不支持 `4:4:4`，红底蓝字等高饱和度 1 px 彩边锐度不如 [SidecarFix-NV](https://github.com/KSLengYu/SidecarFix-NV) 的 HEVC `444f`。
- 未安装 `libx264` 时，Core Ultra 7 255HX 在 `2420 × 1668` 下连续全屏拖动大窗口的帧率约为 32.2 fps。
- `VideoToolbox`、`VideoProcessing` 与 `CoreGraphics` 入口在打补丁前会校验特征字节（已在 macOS 26.7.3 `25G342` 验证）；若后续系统更新改动了函数指令，对应 Hook 会跳过而不把进程打崩。

## 致谢与协议

- [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx)
- [SidecarFix-NV](https://github.com/KSLengYu/SidecarFix-NV)
- [Apache License 2.0](LICENSE)，Copyright 2026 KSLengYu，详见 [NOTICE](NOTICE)。
