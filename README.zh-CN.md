# LYSidecarFix-Xe

[English](README.md)

原仓库名 `SidecarFix-Xe`；运行日志标识仍为 `SidecarFix-Xe`。

面向 [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx)（`XeMTLDriver.bundle`）Intel Xe 核显黑苹果笔记本的用户态随航（Sidecar）修复组件。

> 搭配 [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx) 的 `XeEncVT` H.264 硬编（`tier=xe-h264`）与 `XGDR` 表面同步实测：`CGDS_RATE` ~55 fps，`Enc_time 8-10 ms`，`drop_fps=0.00`，`Uplink PLR=0.00%`，`RTT 4-5 ms`（无线快速拖窗仍可能卡顿，见下文局限）。

## 编码档位

不做处理时，`avconferenced` 走系统 HEVC 会直接报 `-12902` 断开，切回 H.264 又会落到单核 `ftvc.sw`（9.7 fps）。`select_encoder_tier()` 按以下顺序选档（Core Ultra 7 255HX、`2420 × 1668` 实测）：

1. `xe-h264`（默认）：加载并注册同目录下的 **libxeencvt.dylib**，走 Intel Xe `GT1` VDEnc 硬件 H.264（`com.wtl.videoencoder.xe.avc`）。设置 `SIDECARFIX_ENCODER=xe-hevc`（或 `hevc`）可切到硬件 HEVC（`xe-hevc`），并保留 RTP Payload 100。
2. `x264`（第一回退）：若 `XeEncVT` 不可用且 **install.sh** 已把本机 x86_64 版 `libx264*.dylib` 拷入 `/Library/GPUBundles/XeMTLDriver.bundle/Contents/MacOS/libx264_sidecar.dylib`，则走 4 分片 `ultrafast` + `zerolatency` H.264（`crf=23`、`vbv-maxrate=28000`、`vbv-bufsize=1400`，实测 59.96 fps，`Lost=0, FIR=0`）。
3. `apple-vt`（保底回退）：接管 `VideoProcessing` 改走系统多线程 `com.apple.videotoolbox.videoencoder.h264`（`CAVLC`、16 分片、`AllowFrameReordering=0`）。零外部依赖，普通桌面操作 60 fps，全屏大窗口连续快速拖动 27.2–32.2 fps。

仓库本身不包含也不静态链接任何 GPL 代码。

## 做了什么

- 由 `XeMTLDriver` 在 `avconferenced`、`SidecarDisplayAgent` 与 `vcp*` 进程启动时自动加载 **libxevencvt.dylib**（SidecarFix-Xe 注入库，区别于 `WTLIntelGfx` 的 `libxeencvt.dylib`），不改 OpenCore / EFI。
- 拦截 `CGDisplayStream` 强制按原生 `BGRA`（`0x42475241`）抓屏绕开 `WindowServer` 的 Metal YUV 转换卡顿，并在锁源表面前通过 `NMXAccel` `'XGDR'` selector `5`（回退 selector `2`）等待核显渲染完成，再用 16 分带 AVX2 BT.709 写入 12 槽 `420v` 环形池（`2420 × 1668` 单帧转换约 1.3 ms）。
- 强制 `AVConference` 协商为单分块（1-tile）60 fps；非 `xe-hevc` 档位下剔除 RTP Payload 100（HEVC）。
- 在 Xe + NVIDIA 混合双显机型上通过 **com.sidecarfix-xe.sysctl.plist** 自动开启 `debug.nvaccel_pageoff_unlocked_wait=1`。若 `nvmtl-dgpu.txt` 未将随航进程划给独显（或独显处于 `0W D3cold`），自动走核显/CPU 随航而不唤醒独显。

## 环境要求

- 支持 AVX2（`hw.optional.avx2_0 = 1`）的 x86_64 macOS，已安装 Xcode Command Line Tools（`clang`）。
- 若要启用 `'XGDR'` selector `5`（`nvXeSurfWait`）消费端等待与 AQP QP 补偿，需安装 [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx) `main` 分支 **6edc62e** 及以上版本（`XeMTLDriver.bundle`、`libxeencvt.dylib` 与 `XeGfxAccel.kext`；**c00630c** 仅提供 GT1 `XeEncVT` 与 selector `2` 回退）。在未带 `GT1` 媒体驱动与 `'XGDR'` selector `5`/`2` 的 **v0.5** 上会自动退回 `x264` 或 `apple-vt`（无消费端等待同步）。
- iPad 随航可通过 USB 或 AWDL 无线正常配对。

## 安装与卸载

```bash
git clone https://github.com/KSLengYu/LYSidecarFix-Xe.git
cd LYSidecarFix-Xe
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

正常连接会输出 `SidecarFix-Xe: ready in avconferenced (tier=xe-h264 ...)`（回退时为 `tier=x264` 或 `tier=apple-vt`）、`Intel Xe VDEnc registered cleanly` 以及 `CGDisplayStream ... fmt=0x42475241 cpu420=1`。

## 环境变量

仅在 `avconferenced`、`SidecarDisplayAgent` 与 `vcp*` 内生效：

| 变量 | 作用 |
| :--- | :--- |
| `SIDECARFIX_ENCODER` | 指定编码档位：`xe-h264`（存在 **libxeencvt.dylib** 时默认）、`xe-hevc` / `hevc`、`x264` 或 `vt` |
| `SIDECARFIX_MAX_KEYINT` | 覆盖 `XeEncVT` 最大关键帧间隔（帧数，默认 `0` 关闭周期关键帧；设为 `> 0` 启用） |
| `SIDECARFIX_MAX_BITRATE` | 上限控制传给 `VTCompressionSession` 的目标码率与速率限制（bps，默认 `22000000`；设为 `0` 不限） |
| `SIDECARFIX_MODE=native420` | 关闭 AVX2 `BGRA -> 420v` 转换，维持系统原样 `420v` 采集 |
| `SIDECARFIX_DEBUG=1` | 在 `os_log` 输出 `CGDS_RATE` 采集帧率、等待耗时与 AVX2 转换耗时 |
| `SIDECARFIX_FORCE_XE=1` | 双显机型上忽略 **nvmtl-dgpu.txt**，强制使用 `SidecarFix-Xe` |
| `SIDECARFIX_DISABLE=1` | 临时禁用全部 Hook |

## 局限

- 当前传输格式为 `4:2:0`（`420v`），不支持 `4:4:4`，红底蓝字等高饱和度 1 px 彩边锐度不如 [LYSidecarFix-NV](https://github.com/KSLengYu/LYSidecarFix-NV) 的 HEVC `444f`。
- 仅在 `XeEncVT` 不可用且未安装 `libx264` 退回 `apple-vt` 时，Core Ultra 7 255HX 在 `2420 × 1668` 下连续全屏拖动大窗口的帧率约为 32.2 fps。
- `VideoToolbox`、`VideoProcessing` 与 `CoreGraphics` 入口在打补丁前会校验特征字节（已在 macOS 26.7.3 `25G342` 验证）；若后续系统更新改动了函数指令，对应 Hook 会跳过而不把进程打崩。
- 无线随航快速拖动窗口仍可能卡顿，尚未确认完全修复。

## 致谢与协议

- `watchthelight`（[watchthelight-labs/WTLIntelGfx](https://github.com/watchthelight-labs/WTLIntelGfx)）与分支 [KSLengYu/WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx)。
- [LYSidecarFix-NV](https://github.com/KSLengYu/LYSidecarFix-NV)
- [Apache License 2.0](LICENSE)，Copyright 2026 KSLengYu，详见 [NOTICE](NOTICE)。
