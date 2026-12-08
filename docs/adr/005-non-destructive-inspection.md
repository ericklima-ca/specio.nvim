# ADR-005: Non-Destructive Inspection and Security Boundaries

- **Status**: Accepted
- **Date**: 2026-12-04

## Context

Users inspect sensitive production data, financial spreadsheets, and untrusted external files.
Accidental file modification, terminal escape injection, shell metacharacter execution, or arbitrary
filter code evaluation would violate user trust.

## Decision

1. All source files are opened **read-only**. Filtering, sorting, column reordering, and inspection
   never mutate source files.
2. Explicit exports (`table.export`) write only to user-specified destination paths and refuse to
   overwrite the active source file.
3. Filter expressions are represented as typed structured ASTs evaluated natively in Rust—never as
   arbitrary Lua, shell, or SQL strings.
4. All cell values are sanitized before terminal rendering (escaping or stripping C0/C1 control
   characters, ANSI escape sequences, and bidirectional override characters).
5. Regular expressions enforce compile size limits (`RegexBuilder::size_limit`) and DFA size limits
   to prevent pathological memory/CPU exhaustion.
6. No telemetry, network listeners, or external transmissions exist anywhere in the codebase.

## Consequences

- Strong default safety guarantees for untrusted files and sensitive local datasets.
- Slightly more structured UX for filter creation (typed picker) instead of freeform code eval.
