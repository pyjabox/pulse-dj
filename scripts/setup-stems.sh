#!/bin/zsh
# One-time setup of the stem separation (HTDemucs on MLX, Apple GPU) used by Pulse for new tracks: Python 3.12 +
# demucs-mlx in ~/Library/Application Support/Pulse/mlx (≈ 280 MB) and the model weights (≈ 160 MB,
# ~/.cache/demucs-mlx). Needs nothing installed beforehand: without uv or Python 3.12 on the Mac, uv (pinned,
# checksum verified) is downloaded into Pulse's own folder and fetches Python 3.12 itself. No admin rights.
# Prints "STEP: …" lines (the setup assistant shows them). Safe to run again. Usage: scripts/setup-stems.sh
set -euo pipefail

VENV="${PULSE_STEMS_VENV:-$HOME/Library/Application Support/Pulse/mlx}"
TOOLS="${PULSE_TOOLS_DIR:-$HOME/Library/Application Support/Pulse/bin}"
UV_VERSION=0.14.0
UV_SHA256=9f29a3f22aff771cb5695eb5e3f77e359177e6d09ea0278b0aa3928ec6b63fb1
step() { print -r -- "STEP: $*" }

# PULSE_IGNORE_SYSTEM_TOOLS=1: as on a Mac without them (developer checks)
SYSTEM_UV=("$HOME/.local/bin/uv" /opt/homebrew/bin/uv /usr/local/bin/uv)
SYSTEM_PY=(/opt/homebrew/bin/python3.12 /usr/local/bin/python3.12)
[[ -n "${PULSE_IGNORE_SYSTEM_TOOLS:-}" ]] && SYSTEM_UV=() && SYSTEM_PY=()
UV=""
for c in "$TOOLS/uv" "${SYSTEM_UV[@]}"; do
    [[ -x "$c" ]] && UV="$c" && break
done
PY=""
for c in "${SYSTEM_PY[@]}"; do
    [[ -x "$c" ]] && PY="$c" && break
done

if [[ -z "$UV" && -z "$PY" ]]; then
    step "Downloading the Python installer (uv, 15 MB)"
    mkdir -p "$TOOLS"
    TMP="$(mktemp -d)"
    trap 'rm -rf "$TMP"' EXIT
    curl -fsSL -o "$TMP/uv.tgz" "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-aarch64-apple-darwin.tar.gz"
    if ! print -r -- "$UV_SHA256  $TMP/uv.tgz" | shasum -a 256 -c - >/dev/null 2>&1; then
        print -r -- "ERROR: the Python installer download is damaged (checksum mismatch)" >&2
        exit 1
    fi
    tar -xzf "$TMP/uv.tgz" -C "$TMP"
    mv -f "$TMP/uv-aarch64-apple-darwin/uv" "$TOOLS/uv"
    UV="$TOOLS/uv"
fi

if [[ ! -x "$VENV/bin/python3" ]]; then
    step "Python 3.12 (downloaded if the Mac has none)"
    mkdir -p "$(dirname "$VENV")"
    if [[ -n "$UV" ]]; then
        "$UV" venv --quiet --python 3.12 "$VENV"
    else
        "$PY" -m venv "$VENV"
    fi
fi

step "demucs-mlx and its libraries (≈ 280 MB)"
if [[ -n "$UV" ]]; then
    "$UV" pip install --quiet --python "$VENV/bin/python3" "demucs-mlx==1.6.1"
else
    "$VENV/bin/python3" -m pip install --quiet "demucs-mlx==1.6.1"
fi

# weights (downloaded on first use) + a check that the model loads
step "The separation model (≈ 160 MB the first time)"
"$VENV/bin/python3" -c "from demucs_mlx import Separator; Separator(); print('stem separation ready')"
print -r -- "DONE"
