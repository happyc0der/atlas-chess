#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Run chess's GPU cases on the Windows machine with a GPU, from the development machine.
#
#   tools/ci/windows_gpu.sh [--preset windows-msvc-debug|windows-msvc-release] [commit]
#
# A copy of atlas-engine's tools/ci/windows_gpu.sh (M32). Hosted runners have no GPU; this runs the
# `gpu` label on a real one over SSH. It checks the commit out in C:\src\atlas-chess and that
# commit's atlas.ref in C:\src\atlas-chess-sdk, both fetched from GitHub, so the commit and the pin
# must both be pushed; runs tools/ci/windows_gpu.ps1 there; and copies the logs and the screenshot
# back to build/windows-gpu/<commit>-<preset>/, the screenshot as PNG. Exit status is the script's.
#
# The machine is `msi` unless ATLAS_WINDOWS_HOST names another. Its desktop must be logged in and
# unlocked: the cases run there.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOST="${ATLAS_WINDOWS_HOST:-msi}"
REMOTE_REPO='C:\src\atlas-chess'
REMOTE_SDK='C:\src\atlas-chess-sdk'
REMOTE_OUT='C:\src\chess-gpu-out'
PRESET="windows-msvc-debug"
REF="HEAD"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --preset) PRESET="$2"; shift 2 ;;
        -h|--help) sed -n '3,15p' "$0"; exit 0 ;;
        *) REF="$1"; shift ;;
    esac
done

COMMIT="$(git -C "${REPO_ROOT}" rev-parse "${REF}")"
if [[ -z "$(git -C "${REPO_ROOT}" branch -r --contains "${COMMIT}" 2>/dev/null)" ]]; then
    echo "error: ${COMMIT:0:12} is not on any remote branch; push it first" >&2
    exit 2
fi
PIN="$(git -C "${REPO_ROOT}" show "${COMMIT}:atlas.ref" | tr -d '[:space:]')"

echo "windows gpu: chess ${COMMIT:0:12}, pin ${PIN:0:12}, on ${HOST}, ${PRESET}"
# Each step stops the run if it fails, and both trees' HEADs are then checked against what was
# asked for: in atlas-engine, a refused checkout joined by semicolons alone once left the previous
# commit in place, and the run built and passed that instead.
checkout() {
    local tree="$1" commit="$2" submodules="$3"
    ssh -o BatchMode=yes -o ConnectTimeout=15 "${HOST}" \
        "git -C '${tree}' fetch --quiet origin; if (\$LASTEXITCODE) { exit 1 }; git -C '${tree}' checkout --quiet --detach ${commit}; if (\$LASTEXITCODE) { exit 1 }; ${submodules} if ((git -C '${tree}' rev-parse HEAD) -ne '${commit}') { exit 1 }"
}
if ! checkout "${REMOTE_REPO}" "${COMMIT}" ""; then
    echo "error: could not check chess ${COMMIT:0:12} out on ${HOST}; see above" >&2
    exit 2
fi
if ! checkout "${REMOTE_SDK}" "${PIN}" "git -C '${REMOTE_SDK}' submodule update --quiet; if (\$LASTEXITCODE) { exit 1 };"; then
    echo "error: could not check the engine at ${PIN:0:12} out on ${HOST}; is it pushed?" >&2
    exit 2
fi

status=0
ssh -o BatchMode=yes -o ServerAliveInterval=30 "${HOST}" \
    "powershell -NoProfile -ExecutionPolicy Bypass -File '${REMOTE_REPO}\\tools\\ci\\windows_gpu.ps1' -Preset ${PRESET}" \
    | tr -d '\r' || status=$?

LOCAL_OUT="${REPO_ROOT}/build/windows-gpu/${COMMIT:0:12}-${PRESET}"
rm -rf "${LOCAL_OUT}"
mkdir -p "${LOCAL_OUT}"
scp -q "${HOST}:${REMOTE_OUT//\\//}/*" "${LOCAL_OUT}/" 2>/dev/null || true
chmod -R u=rwX,go=rX "${LOCAL_OUT}"

python3 - "${LOCAL_OUT}" <<'PY'
import pathlib, struct, sys, zlib

def png(width, height, rgb):
    rows = b"".join(b"\x00" + rgb[y * width * 3:(y + 1) * width * 3] for y in range(height))
    def chunk(tag, body):
        return struct.pack(">I", len(body)) + tag + body + struct.pack(">I", zlib.crc32(tag + body))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))

def ppm(data):
    """Width, height and pixels of a binary PPM; a pixel byte may be whitespace, so the pixels
    are taken from one byte after the last header field rather than split."""
    fields, at = [], 0
    while len(fields) < 4:
        while data[at:at + 1].isspace():
            at += 1
        start = at
        while not data[at:at + 1].isspace():
            at += 1
        fields.append(data[start:at])
    width, height = int(fields[1]), int(fields[2])
    return fields[0], width, height, data[at + 1:at + 1 + width * height * 3]

for path in sorted(pathlib.Path(sys.argv[1]).glob("*.ppm")):
    magic, width, height, pixels = ppm(path.read_bytes())
    if magic == b"P6":
        path.with_suffix(".png").write_bytes(png(width, height, pixels))
        print(f"  {path.with_suffix('.png')}")
PY
exit "${status}"
