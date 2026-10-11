#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Run chess's GPU-labelled cases on a software rasteriser: once, then again on a desktop scaled to
# 175%.
#
#   tools/ci/linux_gpu.sh [preset]     default preset: linux-clang-debug
#
# A copy of atlas-engine's tools/ci/linux_gpu.sh (M32), which says at length why: Mesa's llvmpipe
# is a correct Vulkan device with no graphics hardware, and a virtual X server gives the window a
# surface. It is a correct implementation and not a representative one; the laptop's RTX and the
# Mac are the others (tools/ci/windows_gpu.sh, the macos-debug-gpu preset).
#
# One difference from the engine's: the check that SDL really applied the 175% scaling comes after
# that pass's tests, not before. An engine older than M30 does not report the scaling at all, and
# at such a pin what the tests do is the point (atlas-engine M32, prediction 1). The run fails
# either way, so a scaling SDL ignored still cannot pass for one it applied.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPO_ROOT}"

PRESET="${1:-linux-clang-debug}"
BUILD_DIR="build/${PRESET}"
DISPLAY_NUMBER="${ATLAS_XVFB_DISPLAY:-99}"

if [[ ! -x "${BUILD_DIR}/bin/atlas_chess" ]]; then
    echo "error: ${BUILD_DIR}/bin/atlas_chess does not exist; build the preset first" >&2
    exit 1
fi
if ! command -v Xvfb >/dev/null 2>&1; then
    echo "error: Xvfb is not installed: apt-get install -y xvfb mesa-vulkan-drivers libvulkan1" >&2
    exit 1
fi

Xvfb ":${DISPLAY_NUMBER}" -screen 0 1280x800x24 >/dev/null 2>&1 &
XVFB_PID=$!
cleanup() {
    kill "${XVFB_PID}" 2>/dev/null || true
    wait "${XVFB_PID}" 2>/dev/null || true
}
trap cleanup EXIT
for _ in $(seq 1 50); do
    if xdpyinfo -display ":${DISPLAY_NUMBER}" >/dev/null 2>&1; then
        break
    fi
    sleep 0.2
done
export DISPLAY=":${DISPLAY_NUMBER}"
export SDL_VIDEODRIVER=x11

echo "=== what Vulkan sees ==="
if command -v vulkaninfo >/dev/null 2>&1; then
    vulkaninfo --summary 2>/dev/null | grep -E "deviceName|driverName" | head -4 || true
fi

echo ""
echo "=== gpu-labelled cases (${PRESET}) ==="
# Not tolerant of an empty selection: none selected means none built, which is not a pass.
ctest --test-dir "${BUILD_DIR}" -L gpu --output-on-failure --no-tests=error

echo ""
echo "=== the same cases on a desktop scaled to 175% ==="
# SDL's X11 scaling factor gives the display an interface scaling of 1.75 while the window keeps
# one pixel a unit: a Windows desktop at 175%, where atlas-engine's display_scale() returned the
# scaling until M28 and a click landed 1.75 times too far out.
export SDL_VIDEO_X11_SCALING_FACTOR=1.75
status=0
ctest --test-dir "${BUILD_DIR}" -L gpu --output-on-failure --no-tests=error || status=$?
"${BUILD_DIR}/bin/atlas_chess" --frames 5 > /tmp/chess-scaled.log 2>&1 || true
# `interface=` is asked of the window system alone, so this checks the display, not the code.
if ! grep -q "interface=1.75" /tmp/chess-scaled.log; then
    echo "error: the window reports no interface scaling of 1.75, so this pass was not the display it claims" >&2
    grep "created:" /tmp/chess-scaled.log >&2 || true
    status=1
fi
grep -o "window .* created: .*" /tmp/chess-scaled.log | head -1 || true
unset SDL_VIDEO_X11_SCALING_FACTOR
exit "${status}"
