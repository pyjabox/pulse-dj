#!/bin/zsh
# One-time setup of the stem separation (HTDemucs on MLX, Apple GPU) used by Pulse for new tracks.
# Creates ~/Library/Application Support/Pulse/mlx (Python 3.12 + demucs-mlx, ≈ 280 MB) and fetches the
# model weights (≈ 160 MB, ~/.cache/demucs-mlx). Safe to run again. Usage: scripts/setup-stems.sh
set -euo pipefail

VENV="$HOME/Library/Application Support/Pulse/mlx"
UV=""
for c in "$HOME/.local/bin/uv" /opt/homebrew/bin/uv /usr/local/bin/uv; do
    [[ -x "$c" ]] && UV="$c" && break
done

if [[ ! -x "$VENV/bin/python3" ]]; then
    mkdir -p "$(dirname "$VENV")"
    if [[ -n "$UV" ]]; then
        "$UV" venv --python 3.12 "$VENV"
    else
        PY=""
        for c in /opt/homebrew/bin/python3.12 /usr/local/bin/python3.12 /opt/homebrew/bin/python3; do
            [[ -x "$c" ]] && PY="$c" && break
        done
        [[ -z "$PY" ]] && { echo "needs uv or Python 3.12 (brew install uv)" >&2; exit 1; }
        "$PY" -m venv "$VENV"
    fi
fi

if [[ -n "$UV" ]]; then
    "$UV" pip install --python "$VENV/bin/python3" "demucs-mlx==1.6.1"
else
    "$VENV/bin/python3" -m pip install --quiet "demucs-mlx==1.6.1"
fi

# weights (downloaded on first use) + a check that the model loads
"$VENV/bin/python3" -c "from demucs_mlx import Separator; Separator(); print('stem separation ready')"
