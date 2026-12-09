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

## Benchmarking

```bash
./scripts/bench_csv.sh    # Table view: CSV/TSV open, index, navigation, filter, sort
./scripts/bench_xlsx.sh   # Workbook view: open, paging, merged/wide sheets, at 80x24 and 240x60
```

Benchmarks report dataset size, host specifications, cold vs. warm timings, and memory footprint.
`bench_xlsx.sh` generates a large styled workbook with `scripts/generate_large_xlsx.py` (requires
`python3`); set `SPECIO_BENCH_XLSX=/path/to/workbook.xlsx` to reuse an existing file across runs so
before/after comparisons use identical input.
