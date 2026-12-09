# Specio.nvim Development Guide

## Prerequisites

- Neovim `>= 0.11`
- Stable Rust toolchain (`rustc`, `cargo`, `rustfmt`, `clippy`)
- Optional Lua lint/format tools: `stylua`, `luacheck`

## Building the Rust Backend

```bash
cd core
cargo build
# For performance benchmarks or daily use:
cargo build --release
```

When developing locally, `specio.nvim` automatically discovers `core/target/release/specio-core` or
`core/target/debug/specio-core` relative to the plugin root if `core.path` is not explicitly set.

## Running Tests

### Rust unit and protocol tests

```bash
cd core
cargo test
cargo clippy --all-targets -- -D warnings
cargo fmt --check
```

### Headless Neovim Lua unit and integration tests

```bash
./scripts/test_nvim.sh
```

This executes all Lua unit tests (`tests/lua/`) and end-to-end Neovim + `specio-core` integration
tests (`tests/integration/`) using headless Neovim (`nvim --headless -u NONE`) with zero external
test framework dependencies.

### Render goldens

`tests/integration/test_render_goldens.lua` renders the Workbook and Table views at fixed editor
sizes and compares each result with a golden in `tests/goldens/`. A golden holds the exact buffer
text, every highlight extmark (position, group and priority), the cursor and the window view, so
any visible change to rendering fails the test with a line diff.

When a rendering change is intended, regenerate the goldens and review the diff before committing:

```bash
SPECIO_UPDATE_GOLDENS=1 ./scripts/test_nvim.sh tests/integration/test_render_goldens.lua
git diff tests/goldens/
```

A missing golden is a failure, never created implicitly.

## Benchmarking

```bash
./scripts/bench_csv.sh    # Table view: CSV/TSV open, index, navigation, filter, sort
./scripts/bench_xlsx.sh   # Workbook view: open, paging, merged/wide sheets, at 80x24 and 240x60
```

Benchmarks report dataset size, host specifications, cold vs. warm timings, and memory footprint.
`bench_xlsx.sh` generates a large styled workbook with `scripts/generate_large_xlsx.py` (requires
`python3`); set `SPECIO_BENCH_XLSX=/path/to/workbook.xlsx` to reuse an existing file across runs so
before/after comparisons use identical input.

To see what the bounded loaded-sheet cache keeps, visit the sheets of a workbook with several
large ones and watch specio-core's RSS after each selection:

```bash
python3 scripts/generate_large_xlsx.py /tmp/many.xlsx --data-sheets 5
SPECIO_BENCH_XLSX=/tmp/many.xlsx nvim --headless -u NONE --cmd "set rtp+=." \
  -c "lua dofile('benchmarks/bench_sheet_memory.lua')"
```

`SPECIO_BENCH_ORDER=0,3,1` sets the visiting order (0-based sheet indices).
