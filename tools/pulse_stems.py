#!/usr/bin/env python3
"""Pulse stem separation helper: HTDemucs on MLX (Apple GPU), the model of the web app's ONNX job.

Started once by the app (scripts/setup-stems.sh creates its Python); the model stays loaded.
JSON lines on stdin, one per track:
    {"id": "...", "file": "/abs/track.mp3", "out": "/abs/tmp/dir", "ffmpeg": "/opt/homebrew/bin/ffmpeg"}
JSON lines on stdout:
    {"type": "ready", "load_s": 1.1}
    {"id": "...", "ok": true, "frames": 9499968, "sec": 5.6}
    {"id": "...", "ok": false, "error": "..."}
For each track, out/<stem>.s16 holds the stem as interleaved stereo int16 at 44.1 kHz (drums, bass, other,
vocals), decoded with ffmpeg exactly like web/scripts/stems-library.mjs so the timelines match.
"""
import json
import os
import subprocess
import sys
import time

SR = 44100
STEMS = ["drums", "bass", "other", "vocals"]


def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def decode(ffmpeg, path):
    import numpy as np

    raw = subprocess.run(
        [ffmpeg, "-v", "error", "-nostdin", "-i", path, "-ac", "2", "-ar", str(SR), "-f", "f32le", "pipe:1"],
        check=True, capture_output=True,
    ).stdout
    return np.frombuffer(raw, dtype=np.float32).reshape(-1, 2).T.copy()


def main():
    t0 = time.time()
    import numpy as np
    from demucs_mlx import Separator

    sep = Separator()  # htdemucs, overlap 0.25, 1 shift
    emit({"type": "ready", "load_s": round(time.time() - t0, 2)})
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            job = json.loads(line)
        except ValueError:
            continue
        jid = job.get("id")
        try:
            t = time.time()
            wav = decode(job["ffmpeg"], job["file"])
            n = int(wav.shape[1])
            if n < SR:
                raise ValueError("too short")
            _, stems = sep.separate_tensor(wav)
            os.makedirs(job["out"], exist_ok=True)
            for name in STEMS:
                s = np.asarray(stems[name], dtype=np.float32)[:, :n]
                pcm = np.clip(np.rint(s.T * 32767.0), -32768, 32767).astype("<i2")
                pcm.tofile(os.path.join(job["out"], name + ".s16"))
            del stems
            emit({"id": jid, "ok": True, "frames": n, "sec": round(time.time() - t, 2)})
        except Exception as e:  # noqa: BLE001 — reported to the app, the helper keeps running
            emit({"id": jid, "ok": False, "error": str(e)[:300]})


if __name__ == "__main__":
    main()
