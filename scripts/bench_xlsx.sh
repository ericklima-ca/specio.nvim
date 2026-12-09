#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

if [[ ! -x "core/target/release/specio-core" ]]; then
  echo "Building release specio-core..."
  (cd core && cargo build --release)
fi

exec nvim --headless -u NONE \
  --cmd "set rtp+=${ROOT_DIR}" \
  -c "lua dofile('benchmarks/bench_xlsx.lua')"
