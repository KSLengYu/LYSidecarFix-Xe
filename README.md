# LYSidecarFix-Xe

[简体中文](README.zh-CN.md)

Renamed from `SidecarFix-Xe`; runtime log strings remain `SidecarFix-Xe`.

User-space Apple Sidecar fix for x86_64 macOS laptops running Intel Xe graphics via [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx) (`XeMTLDriver.bundle`).

> Both wired and wireless Sidecar run on Intel Xe `XeEncVT` H.264 (`tier=xe-h264`) via [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx): `CGDS_RATE` ~55 fps, `Enc_time 8-10 ms`, `drop_fps=0.00`, `Uplink PLR=0.00%`, `RTT 4-5 ms`.

## Encoder Tiers

Without this shim, `avconferenced` errors out with `-12902` on HEVC and `VideoProcessing` drops H.264 to single-core `ftvc.sw` (9.7 fps). `select_encoder_tier()` picks the encoder in this order (`2420 × 1668` tested on Core Ultra 7 255HX):

1. `xe-h264` (default): runs Intel Xe `GT1` VDEnc hardware H.264 (`com.wtl.videoencoder.xe.avc`) when **libxeencvt.dylib** loads and registers cleanly. Setting `SIDECARFIX_ENCODER=xe-hevc` (or `hevc`) selects hardware HEVC (`xe-hevc`) and keeps RTP Payload 100 enabled.
2. `x264` (fallback 1): if `XeEncVT` fails to initialize and **install.sh** staged a host x86_64 `libx264*.dylib` into `/Library/GPUBundles/XeMTLDriver.bundle/Contents/MacOS/libx264_sidecar.dylib`, encodes 4-slice `ultrafast` + `zerolatency` H.264 (`crf=23`, `vbv-maxrate=28000`, `vbv-bufsize=1400`, measured 59.96 fps, `Lost=0, FIR=0`).
3. `apple-vt` (fallback 2): redirects `VideoProcessing` to Apple's multi-threaded `com.apple.videotoolbox.videoencoder.h264` (`CAVLC`, 16 slices, `AllowFrameReordering=0`). Needs no third-party libraries; 27.2–32.2 fps during continuous full-window dragging, 60 fps on normal desktop updates.

No GPL code is bundled in this repository.

## What It Changes

- Autoloads **libxevencvt.dylib** (the SidecarFix-Xe shim, distinct from `WTLIntelGfx`'s `libxeencvt.dylib`) from `XeMTLDriver` inside `avconferenced`, `SidecarDisplayAgent`, and `vcp*` without touching OpenCore.
- Forces `CGDisplayStream` to capture raw `BGRA` (`0x42475241`) to skip `WindowServer` Metal YUV shader stalls, waits for Intel Xe GPU completion via `NMXAccel` `'XGDR'` selector `5` (with selector `2` fallback) before locking the source surface, and converts `BGRA -> 420v` on CPU via 16-band AVX2 into a 12-slot `IOSurface` ring (~1.3 ms/frame at `2420 × 1668`).
- Forces 1-tile 60 fps negotiation in `AVConference`, stripping RTP Payload 100 (HEVC) unless `xe-hevc` is active.
- Installs **com.sidecarfix-xe.sysctl.plist** to set `debug.nvaccel_pageoff_unlocked_wait=1` on hybrid Xe + NVIDIA machines. If `nvmtl-dgpu.txt` does not assign Sidecar processes to the dGPU, or the dGPU is in `0 W D3cold`, Sidecar runs on the iGPU/CPU without waking the dGPU.

## Requirements

- macOS x86_64 with AVX2 (`hw.optional.avx2_0 = 1`) and Xcode Command Line Tools (`clang`).
- For hardware encoding (`xe-h264` / `xe-hevc`) and `'XGDR'` selector `5` (`nvXeSurfWait`) plus AQP QP compensation: [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx) `main` commit **6edc62e** or later (`XeMTLDriver.bundle`, `libxeencvt.dylib`, and `XeGfxAccel.kext`; **c00630c** provides GT1 `XeEncVT` and selector `2` fallback only). On **v0.5** without `GT1` media / `'XGDR'` selector `5`/`2`, it falls back to `x264` or `apple-vt` without consumer-side surface sync.
- Working iPad Sidecar pairing over USB or AWDL Wi-Fi.

## Install

```bash
git clone https://github.com/KSLengYu/LYSidecarFix-Xe.git
cd LYSidecarFix-Xe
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

Look for `SidecarFix-Xe: ready in avconferenced (tier=xe-h264 ...)` (or fallback `tier=x264` / `tier=apple-vt`), `Intel Xe VDEnc registered cleanly`, plus `CGDisplayStream ... fmt=0x42475241 cpu420=1`.

## Environment Variables

Evaluated in `avconferenced`, `SidecarDisplayAgent`, and `vcp*`:

| Variable | Effect |
| :--- | :--- |
| `SIDECARFIX_ENCODER` | Encoder tier: `xe-h264` (default when `libxeencvt.dylib` loads), `xe-hevc` / `hevc`, `x264`, or `vt` |
| `SIDECARFIX_MAX_KEYINT` | Max keyframe interval in frames for `XeEncVT` (`0` by default, disables periodic keyframes; set `> 0` to override) |
| `SIDECARFIX_MAX_BITRATE` | Cap target bitrate and `DataRateLimits` passed to `VTCompressionSession` in bps (`22000000` by default; `0` uncapped) |
| `SIDECARFIX_MODE=native420` | Disable AVX2 `BGRA -> 420v` conversion and keep default `420v` capture |
| `SIDECARFIX_DEBUG=1` | Print `CGDS_RATE` capture, wait, and conversion timings via `os_log` |
| `SIDECARFIX_FORCE_XE=1` | Force loading on hybrid systems even if `avconferenced` is listed in **nvmtl-dgpu.txt** |
| `SIDECARFIX_DISABLE=1` | Bypass all hooks |

## Limitations

- Streams `4:2:0` (`420v`), not `4:4:4`. Saturated red/blue 1 px text edges are softer than HEVC `444f` in [LYSidecarFix-NV](https://github.com/KSLengYu/LYSidecarFix-NV).
- When falling back to `apple-vt` (neither `XeEncVT` nor `libx264` available), sustained full-screen window dragging at `2420 × 1668` drops to ~32.2 fps on Core Ultra 7 255HX.
- `VideoToolbox`, `VideoProcessing`, and `CoreGraphics` inline prologues/signatures are checked before patching (verified on macOS 26.7.3 `25G342`); if a future macOS build changes them, those hooks log a mismatch and skip patching instead of crashing.
- Fast window dragging over wireless Sidecar can still stutter and is not confirmed fixed.

## Credits & License

- `watchthelight` ([watchthelight-labs/WTLIntelGfx](https://github.com/watchthelight-labs/WTLIntelGfx)) and fork [KSLengYu/WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx).
- [LYSidecarFix-NV](https://github.com/KSLengYu/LYSidecarFix-NV)
- [Apache License 2.0](LICENSE), Copyright 2026 KSLengYu. See [NOTICE](NOTICE).
