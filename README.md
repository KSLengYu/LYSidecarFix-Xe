# SidecarFix-Xe

[简体中文](README.zh-CN.md)

User-space Apple Sidecar fix for x86_64 macOS laptops running Intel Xe graphics via [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx) (`XeMTLDriver.bundle`).

> Note: Wired Sidecar runs on Intel Xe `XeEncVT` H.264 via [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx); wireless Sidecar on the Intel Xe hardware-encode path still has brief stutters during sustained fast window drags (unresolved, see Limitations).

## Dual-Tier Encoding (Top Note)

`XeGfx.kext` currently brings up `GT0` 3D/compute only without `GT1` VDBOX hardware video encode, and `avconferenced`'s sandbox blocks `libvulkan_intel.dylib` while `VideoProcessing` falls back to single-core `ftvc.sw` (9.7 fps) or errors out with `-12902` on HEVC. `SidecarFix-Xe` ships as pure Apache-2.0 code with a two-tier H.264 pipeline (`2420 × 1668` tested on Core Ultra 7 255HX):

1. Zero-dependency baseline (default): redirects `VideoProcessing` from single-core `ftvc.sw` to Apple's multi-threaded `com.apple.videotoolbox.videoencoder.h264` (`CAVLC`, 16 slices, `AllowFrameReordering=0`). Works out of the box after `sudo ./install.sh` with zero third-party libraries; 27.2–32.2 fps during continuous full-window drag, 60 fps on normal desktop/editor updates.
2. Optional `libx264` 60 fps acceleration: if `install.sh` finds an x86_64 `libx264*.dylib` on the host (`/usr/local/lib`, `/opt/homebrew/lib`, or `LIBX264_PATH`), it copies and ad-hoc signs it into `/Library/GPUBundles/XeMTLDriver.bundle/Contents/MacOS/libx264_sidecar.dylib` so sandboxed `avconferenced` can `dlopen` it at runtime. Live Sidecar session measured 59.96 fps with `Lost=0, FIR=0` (`2420 × 1668`, 4-slice `ultrafast` + `zerolatency`, `crf=23`, `vbv-maxrate=28000`, `vbv-bufsize=1400`).

No GPL code is bundled in this repository.

## What It Changes

- Autoloads **libxevencvt.dylib** from `XeMTLDriver` inside `avconferenced`, `SidecarDisplayAgent`, and `vcp*` without touching OpenCore or kexts.
- Forces `CGDisplayStream` to capture raw `BGRA` (`0x42475241`) to skip `WindowServer` Metal YUV shader stalls, then converts `BGRA -> 420v` (BT.709 video range) on CPU via 16-band AVX2 into a 12-slot `IOSurface` ring (~1.3 ms/frame at `2420 × 1668`).
- Strips RTP Payload 100 (HEVC) in `AVConference` so `SidecarDisplayAgent` and `avconferenced` both negotiate 1-tile 60 fps H.264 (Payload 123).
- Installs **com.sidecarfix-xe.sysctl.plist** to set `debug.nvaccel_pageoff_unlocked_wait=1` on hybrid Xe + NVIDIA machines.

## Requirements

- macOS x86_64 with AVX2 (`hw.optional.avx2_0 = 1`) and Xcode Command Line Tools (`clang`).
- `XeMTLDriver.bundle` installed in `/Library/GPUBundles/` from [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx) `v0.5` or later.
- Working iPad Sidecar pairing over USB or AWDL Wi-Fi.

## Install

```bash
git clone https://github.com/KSLengYu/SidecarFix-Xe.git
cd SidecarFix-Xe
sudo ./install.sh
```

To enable the optional `x264` 60 fps tier later, install `x264` (for example `brew install x264`, or pass `sudo LIBX264_PATH=/path/to/libx264.dylib ./install.sh`) and re-run `sudo ./install.sh`.

To uninstall:

```bash
sudo ./uninstall.sh
```

## Verify

Connect Sidecar, then check `avconferenced` logs:

```bash
/usr/bin/log show --last 2m --style compact --predicate 'process == "avconferenced" AND eventMessage CONTAINS "SidecarFix-Xe"'
```

Look for `SidecarFix-Xe: ready in avconferenced (tier=apple-vt ...)` or `tier=x264`, plus `CGDisplayStream ... fmt=0x42475241 cpu420=1`.

## Environment Variables

Evaluated in `avconferenced`, `SidecarDisplayAgent`, and `vcp*`:

| Variable | Effect |
| :--- | :--- |
| `SIDECARFIX_ENCODER=vt` | Force Tier 1 Apple `VideoToolbox` H.264 even when **libx264_sidecar.dylib** is present |
| `SIDECARFIX_ENCODER=x264` | Prefer Tier 2 `x264` (falls back to `VideoToolbox` if missing) |
| `SIDECARFIX_MODE=native420` | Disable AVX2 `BGRA -> 420v` conversion and keep default `420v` capture |
| `SIDECARFIX_DEBUG=1` | Print 1-second `CGDS_RATE` capture and conversion timings via `os_log` |
| `SIDECARFIX_FORCE_XE=1` | Force loading on hybrid systems even if `avconferenced` is listed in **nvmtl-dgpu.txt** |
| `SIDECARFIX_DISABLE=1` | Bypass all hooks |

## Limitations

- Wireless Sidecar on the Intel Xe hardware-encode (`XeEncVT` / [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx)) path still hits occasional brief stutters during sustained fast window drags (unresolved).
- Streams H.264 `4:2:0` (`420v`), not `4:4:4`. Saturated red/blue 1 px text edges are softer than HEVC `444f` in [SidecarFix-NV](https://github.com/KSLengYu/SidecarFix-NV).
- Without `libx264`, sustained full-screen window dragging at `2420 × 1668` drops to ~32.2 fps on Core Ultra 7 255HX.
- `VideoToolbox`, `VideoProcessing`, and `CoreGraphics` inline prologues/signatures are checked before patching (verified on macOS 26.7.3 `25G342`); if a future macOS build changes them, those hooks log a mismatch and skip patching instead of crashing.

## Credits & License

- [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx)
- [SidecarFix-NV](https://github.com/KSLengYu/SidecarFix-NV)
- [Apache License 2.0](LICENSE), Copyright 2026 KSLengYu. See [NOTICE](NOTICE).
