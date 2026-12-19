#!/bin/zsh
# Fetches what the repository doesn't carry: the ONNX Runtime library and the Beat This! model (the beat tracker
# of the native analysis). Run once after cloning; build-app.sh calls it when they are missing.
set -euo pipefail
cd "$(dirname "$0")/.."

ORT_VERSION=1.31.1
LIB=Vendor/onnxruntime/lib/libonnxruntime.$ORT_VERSION.dylib
if [[ ! -f $LIB ]]; then
    mkdir -p Vendor/onnxruntime/lib
    TMP="$(mktemp -d)"
    curl -fsSL "https://github.com/microsoft/onnxruntime/releases/download/v$ORT_VERSION/onnxruntime-osx-arm64-$ORT_VERSION.tgz" | tar -xz -C "$TMP"
    cp "$TMP/onnxruntime-osx-arm64-$ORT_VERSION/lib/libonnxruntime.$ORT_VERSION.dylib" "$LIB"
    rm -rf "$TMP"
    echo "ONNX Runtime $ORT_VERSION → $LIB"
fi

MODEL=Vendor/beat-this/beat-this.onnx
if [[ ! -f $MODEL ]]; then
    mkdir -p Vendor/beat-this
    if [[ -f ../web/models/beat-this.onnx ]]; then
        cp ../web/models/beat-this.onnx "$MODEL"
    else
        curl -fsSL -o "$MODEL" https://github.com/jgorset/beat-this/releases/download/v1.0.0/beat-this.onnx
    fi
    echo "Beat This! model → $MODEL"
fi
