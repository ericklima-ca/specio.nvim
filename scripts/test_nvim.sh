#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

if [[ $# -gt 0 ]]; then
  FILES=("$@")
else
  FILES=()
  while IFS= read -r f; do
    FILES+=("$f")
  done < <(find tests/lua tests/integration -maxdepth 2 -name 'test_*.lua' | sort)
fi

if [[ ${#FILES[@]} -eq 0 ]]; then
  echo "No test files found."
  exit 1
fi

LUA_FILES_LIST=""
for f in "${FILES[@]}"; do
  LUA_FILES_LIST="${LUA_FILES_LIST}\"${f}\","
done

exec nvim --headless -u NONE \
  --cmd "set rtp+=${ROOT_DIR}" \
  -c "lua require('tests.lua.harness').run_files({ ${LUA_FILES_LIST} })"
