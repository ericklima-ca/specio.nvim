# ADR-001: Product Boundaries

- **Status**: Accepted
- **Date**: 2026-12-04

## Context

Specio.nvim belongs to an ecosystem alongside Nuntio.nvim (HTTP/API requests) and Qaero.nvim
(databases and SQL execution). Scope creep into SQL execution, HTTP fetching, or spreadsheet editing
would bloat the codebase, complicate security guarantees, and duplicate sister plugins.

## Decision

1. Specio.nvim is strictly responsible for **local, read-only data inspection, exploration, and
   visualization**.
2. Specio must function completely standalone without Nuntio or Qaero installed.
3. Specio exposes a clean Lua API (`require("specio").open`, and planned `inspect`) so external
   plugins can hand off structured responses or query results.
4. SQL engines, DuckDB, HTTP clients, authentication, spreadsheet editing, formula evaluation, and
   remote log shippers are explicitly out of scope.

## Consequences

- Smaller attack surface and simpler local-only security model.
- Clear responsibility separation enables independent evolution of Nuntio, Qaero, and Specio.
- Local analytical workflows (filtering, sorting, search, profiling) use typed structured operations
  rather than SQL strings.
