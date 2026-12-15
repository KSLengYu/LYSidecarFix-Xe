#!/bin/bash
# SidecarFix-Xe installer.
# Copyright 2026 KSLengYu
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "Please run with sudo: sudo ./install.sh"
    exit 1
fi

ARCH="$(uname -m)"
if [ "$ARCH" != "x86_64" ]; then
    echo "Error: SidecarFix-Xe requires x86_64 macOS (detected: $ARCH)"
    exit 1
fi

AVX2="$(sysctl -n hw.optional.avx2_0 2>/dev/null || echo 0)"
if [ "$AVX2" != "1" ]; then
    echo "Error: AVX2 CPU support is required for real-time BGRA -> 420v conversion."
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUNDLE_MACOS="/Library/GPUBundles/XeMTLDriver.bundle/Contents/MacOS"
DEST="$BUNDLE_MACOS/libxevencvt.dylib"
X264_DEST="$BUNDLE_MACOS/libx264_sidecar.dylib"
PLIST_SRC="$SCRIPT_DIR/launchd/com.sidecarfix-xe.sysctl.plist"
PLIST_DST="/Library/LaunchDaemons/com.sidecarfix-xe.sysctl.plist"

if [ ! -d "$BUNDLE_MACOS" ]; then
    echo "Error: $BUNDLE_MACOS not found. Install WTLIntelGfx / XeMTLDriver.bundle first."
    exit 1
fi

# Clean up any stale NVIDIA NVENC/NVDEC libraries if XeMTLDriver.bundle was cloned from NVMTLDriver.bundle
rm -f "$BUNDLE_MACOS"/libnvenc*.dylib "$BUNDLE_MACOS"/libnvenc*.bak* "$BUNDLE_MACOS"/libnvdec*.dylib 2>/dev/null || true

BUILD_TMP="$(mktemp /tmp/sidecarfix_xe_XXXXXX.dylib)"
trap 'rm -f "$BUILD_TMP"' EXIT

clang -O3 -mavx2 -arch x86_64 -fobjc-arc -Wall -Wextra -Werror \
    -Wno-undeclared-selector -dynamiclib \
    -framework Foundation -framework VideoToolbox -framework CoreMedia \
    -framework CoreVideo -framework CoreGraphics -framework IOSurface -framework IOKit \
    -install_name "$DEST" \
    "$SCRIPT_DIR/src/sidecar_xe_shim.m" \
    -o "$BUILD_TMP"

codesign -f -s - "$BUILD_TMP" >/dev/null 2>&1

# Quick load check (constructor exits immediately for non-Sidecar processes)
python3 - "$BUILD_TMP" <<'PY'
import ctypes, sys
ctypes.CDLL(sys.argv[1])
PY

INSTALL_TMP="$DEST.new"
rm -f "$INSTALL_TMP"
install -o root -g wheel -m 755 "$BUILD_TMP" "$INSTALL_TMP"
codesign -f -s - "$INSTALL_TMP" >/dev/null 2>&1
mv -f "$INSTALL_TMP" "$DEST"

# Optional Tier 2: detect host libx264 (Homebrew / MacPorts / LIBX264_PATH) and stage into GPUBundles for sandbox access
X264_SRC="${LIBX264_PATH:-}"
if [ -z "$X264_SRC" ]; then
    for cand in /usr/local/lib/libx264*.dylib /opt/homebrew/lib/libx264*.dylib /opt/local/lib/libx264*.dylib; do
        if [ -f "$cand" ]; then
            if file "$cand" | grep -q "x86_64"; then
                X264_SRC="$cand"
                break
            fi
        fi
    done
fi

if [ -n "$X264_SRC" ] && [ -f "$X264_SRC" ]; then
    X264_TMP="$X264_DEST.new"
    rm -f "$X264_TMP"
    cp -L "$X264_SRC" "$X264_TMP"
    chown root:wheel "$X264_TMP"
    chmod 755 "$X264_TMP"
    install_name_tool -id "$X264_DEST" "$X264_TMP" >/dev/null 2>&1 || true
    codesign -f -s - "$X264_TMP" >/dev/null 2>&1
    mv -f "$X264_TMP" "$X264_DEST"
    TIER_MSG="Tier 2 active (optional x264 60fps acceleration staged from $X264_SRC)"
else
    rm -f "$X264_DEST"
    TIER_MSG="Tier 1 active (zero-dependency Apple VideoToolbox multi-core H.264 baseline; install x264 and re-run install.sh for optional 60fps boost)"
fi

install -o root -g wheel -m 644 "$PLIST_SRC" "$PLIST_DST"
launchctl bootout system/com.sidecarfix-xe.sysctl 2>/dev/null || true
launchctl bootstrap system "$PLIST_DST"
/usr/sbin/sysctl -w debug.nvaccel_pageoff_unlocked_wait=1 >/dev/null 2>&1 || true

killall -9 avconferenced SidecarDisplayAgent 2>/dev/null || true

if [ -f "$BUNDLE_MACOS/libxeencvt.dylib" ]; then
    TIER_MSG="Hardware XeEncVT H.264 active (libxeencvt.dylib present); $TIER_MSG"
fi

echo "SidecarFix-Xe installed successfully."
echo "Installed libxevencvt.dylib sha256: $(shasum -a 256 "$DEST" | cut -c1-16)"
echo "Encoder mode: $TIER_MSG"
