#!/usr/bin/env bash
# 下载分离模型（不进 git）：固定 commit URL + SHA256 校验，解包到
# AudioEdit/Resources/Model/Vocals.mlmodelc（XcodeGen 以 folder reference 打包）。
# 模型：tlfares/htdemucs-vocals-coreml（MIT），最低 iOS 18。
# RNNoise 权重 blob 已提交在仓库里（AudioEdit/Resources/rnnoise_weights.bin），
# 不需要下载。
set -euo pipefail
cd "$(dirname "$0")/.."

MODEL_URL="https://huggingface.co/tlfares/htdemucs-vocals-coreml/resolve/0e9ef6b9ceb75213b4bed5b3ce672f2cf0e57bd7/SingAlongModel.aar"
MODEL_SHA256="7832bcd8a15f596ed89d2ba10f3f8ff6b00186bf8b6b33cd7717d532987b50fa"
MODEL_DIR="AudioEdit/Resources/Model"
AAR_PATH="$MODEL_DIR/SingAlongModel.aar"

mkdir -p "$MODEL_DIR"
if [ -d "$MODEL_DIR/Vocals.mlmodelc" ]; then
  echo "Vocals.mlmodelc already present, skipping download."
else
  echo "Downloading separation model..."
  curl -fL --retry 3 -o "$AAR_PATH" "$MODEL_URL"
  echo "Verifying SHA256..."
  echo "$MODEL_SHA256  $AAR_PATH" | shasum -a 256 -c -
  echo "Extracting Apple Archive..."
  # macOS 自带 aa；解包产物为 Vocals.mlmodelc 目录。
  aa extract -d "$MODEL_DIR" -i "$AAR_PATH"
  rm -f "$AAR_PATH"
  test -d "$MODEL_DIR/Vocals.mlmodelc"
  echo "Separation model ready:"
  du -sh "$MODEL_DIR/Vocals.mlmodelc"
  ls "$MODEL_DIR/Vocals.mlmodelc"
fi

# --- DeepFilterNet3 降噪模型（iOS 16，MIT/Apache-2.0）---
DFN_BASE="https://huggingface.co/ronyfadel/deepfilternet3-coreml/resolve/d27ece115950e6bcb4f8a41db6a40322746fd019/DeepFilterNet3.mlmodelc"
DFN_DIR="$MODEL_DIR/DeepFilterNet3.mlmodelc"
if [ -d "$DFN_DIR" ]; then
  echo "DeepFilterNet3.mlmodelc already present, skipping download."
else
  echo "Downloading DeepFilterNet3 model..."
  mkdir -p "$DFN_DIR/analytics" "$DFN_DIR/weights"
  curl -fL --retry 3 -o "$DFN_DIR/coremldata.bin" "$DFN_BASE/coremldata.bin"
  curl -fL --retry 3 -o "$DFN_DIR/analytics/coremldata.bin" "$DFN_BASE/analytics/coremldata.bin"
  curl -fL --retry 3 -o "$DFN_DIR/metadata.json" "$DFN_BASE/metadata.json"
  curl -fL --retry 3 -o "$DFN_DIR/model.mil" "$DFN_BASE/model.mil"
  curl -fL --retry 3 -o "$DFN_DIR/weights/weight.bin" "$DFN_BASE/weights/weight.bin"
  echo "Verifying DeepFilterNet3 SHA256..."
  cat > "$MODEL_DIR/dfn-checksums.txt" <<'SUMS'
6142d7dccce79707386e13806e6f620849a205d4a55f41d01c50b642c620f8de  DeepFilterNet3.mlmodelc/coremldata.bin
87dbfb4a9e9dca666d2560949c2a9be673978c17155ade3da4fd309e2b1cc384  DeepFilterNet3.mlmodelc/analytics/coremldata.bin
33574b86a8c16f5776f2efc53477af30365031ef24f8d59d0a8f2a5039b13885  DeepFilterNet3.mlmodelc/metadata.json
38c0e9004c58220f41b007869aa4cd3181ca84aed12afdd0c77eabbbe49259a1  DeepFilterNet3.mlmodelc/model.mil
d1cba532f5b08d57cc106146a501d03711cca97eb42003d36e0110ac7ad5af27  DeepFilterNet3.mlmodelc/weights/weight.bin
SUMS
  (cd "$MODEL_DIR" && shasum -a 256 -c dfn-checksums.txt)
  rm -f "$MODEL_DIR/dfn-checksums.txt"
  echo "DeepFilterNet3 ready:"
  du -sh "$DFN_DIR"
fi
