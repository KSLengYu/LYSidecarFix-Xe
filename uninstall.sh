#!/bin/bash
# SidecarFix-Xe uninstaller.
# Copyright 2026 KSLengYu
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "Please run with sudo: sudo ./uninstall.sh"
    exit 1
fi

BUNDLE_MACOS="/Library/GPUBundles/XeMTLDriver.bundle/Contents/MacOS"
DEST="$BUNDLE_MACOS/libxevencvt.dylib"
X264_DEST="$BUNDLE_MACOS/libx264_sidecar.dylib"
PLIST_DST="/Library/LaunchDaemons/com.sidecarfix-xe.sysctl.plist"

launchctl bootout system/com.sidecarfix-xe.sysctl 2>/dev/null || true
rm -f "$PLIST_DST" "$DEST" "$X264_DEST"

killall -9 avconferenced SidecarDisplayAgent 2>/dev/null || true
echo "SidecarFix-Xe uninstalled cleanly."
