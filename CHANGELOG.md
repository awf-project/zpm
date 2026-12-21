# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.7.0] - 2026-12-19

### Added

- `zpm init` now inserts or refreshes a table of MCP tools while preserving instructions outside the managed section. It updates an existing `AGENTS.md` first, falls back to `CLAUDE.md`, or creates `AGENTS.md` if neither exists. ([#114](https://github.com/awf-project/zpm/issues/114), [#115](https://github.com/awf-project/zpm/pull/115))

## [0.6.0] - 2026-12-10

### Added

- `check_kb_initialized` and `zpm check-kb-initialized` report whether the knowledge base contains data and recommend how to initialize it. The check looks for project files without reading their contents or modifying the knowledge base. ([#47](https://github.com/awf-project/zpm/issues/47), [#113](https://github.com/awf-project/zpm/pull/113))

## [0.5.1] - 2026-12-09

### Changed

- `rename_predicate` now commits a propagated rename across writable memories as one transaction. ZPM recovers interrupted renames at startup and refreshes stale state in concurrent sessions. ([#108](https://github.com/awf-project/zpm/issues/108), [#110](https://github.com/awf-project/zpm/pull/110))
- Updated Trealla to 3.15.58 and moved project documentation to [the shared AWF site](https://docs.awf-project.ai/zpm/). ([#104](https://github.com/awf-project/zpm/pull/104), [#105](https://github.com/awf-project/zpm/pull/105))

### Fixed

- `zpm version` now writes the version to standard output so scripts can capture it. ([#111](https://github.com/awf-project/zpm/issues/111), [#112](https://github.com/awf-project/zpm/pull/112))

## [0.5.0] - 2026-11-21

### Changed

- **Breaking change.** MCP clients now use `server/discover` and per-request metadata for protocol `2026-07-28`. This replaces the `initialize` handshake from `2025-11-25`. ([#94](https://github.com/awf-project/zpm/pull/94))
- Building from source now requires Zig 0.17.1 or later. ([#94](https://github.com/awf-project/zpm/pull/94))

## [0.4.5] - 2026-11-18

### Changed

- Updated the bundled Trealla revision and documented how to initialize the submodule when building from source. ([#70](https://github.com/awf-project/zpm/pull/70), [#72](https://github.com/awf-project/zpm/pull/72))

### Fixed

- Aligned MCP schemas and CLI help for the optional memory selector and expanded checks for memory-aware tools, including `query_logic` and `explain_why`. ([#65](https://github.com/awf-project/zpm/issues/65), [#68](https://github.com/awf-project/zpm/pull/68))

## [0.4.4] - 2026-10-23

### Changed

- Bumped the package version to 0.4.4. The application code is identical to 0.4.3.

## [0.4.3] - 2026-10-22

### Fixed

- `get_knowledge_schema` and `get_kb_overview` now include static predicates loaded from `knowledge.pl`, including those in read-only mounts. Discovery failures now return an error instead of an empty result. ([#64](https://github.com/awf-project/zpm/issues/64), [#67](https://github.com/awf-project/zpm/pull/67))

## [0.4.2] - 2026-10-19

### Fixed

- **B003** fixed invalid snapshots when fact arguments contain `:` or `:-`. ZPM validates each snapshot in a fresh engine before replacing the previous checkpoint. ([#62](https://github.com/awf-project/zpm/issues/62), [#63](https://github.com/awf-project/zpm/pull/63))
- **B002** made the optional `memory` selector visible in MCP schemas and CLI documentation for 11 read and snapshot tools, including `get_knowledge_schema`. ([#60](https://github.com/awf-project/zpm/issues/60), [#61](https://github.com/awf-project/zpm/pull/61))

## [0.4.1] - 2026-06-13

### Fixed

- **B001** fixed `clear_context` clearing the default memory when a named segment was selected. Each segment now has its own Prolog engine, so `forget_fact` and `define_rule` also operate in the selected memory. ([#54](https://github.com/awf-project/zpm/issues/54), [#55](https://github.com/awf-project/zpm/issues/55), [#56](https://github.com/awf-project/zpm/issues/56), [#57](https://github.com/awf-project/zpm/pull/57))
- Concurrent MCP sessions can now append to the write-ahead log (WAL) without overwriting each other's entries. Startup recovers valid records before a damaged tail, and archive cleanup preserves the active journal. ([#58](https://github.com/awf-project/zpm/pull/58))

## [0.4.0] - 2026-05-24

### Added

- **F024** added `find_predicate_references` and `zpm find-predicate-references` to locate facts, rule bodies, assumptions and cross-memory references before renaming a predicate. ([#50](https://github.com/awf-project/zpm/pull/50))
- **F025** ([#52](https://github.com/awf-project/zpm/pull/52)) added `rename_predicate` MCP tool and CLI subcommand — rename a Prolog functor across facts, rule bodies, and TMS justifications
  - `old_functor` and `new_functor` parameters (required); optional `arity`, `memory`, `dry_run`, `propagate_cross_memory_refs`
  - `dry_run=true` returns the full impact report (`renamed_facts`, `rewritten_rule_bodies`, `affected_rule_ids`, `cross_memory_impact`) without mutating the KB (byte-identical persistence files before/after)
  - TMS preservation: assumption identifiers stay unchanged; justification facts are rewritten to reference the new functor
  - Optional cross-memory propagation rewrites qualified refs (`segment:old/N`) in every writable mounted memory; read-only segments are always reported under `skipped_readonly` without modification
  - Guardrails: rejects ISO Prolog operators (built-in blacklist), self-renames, name collisions, ambiguous arity (when multiple arities exist and `arity` is omitted), and read-only target memories
  - Available via MCP (`rename_predicate`) and CLI (`zpm rename-predicate --old_functor X --new_functor Y --arity N`)
- **F022** ([#46](https://github.com/awf-project/zpm/pull/46)) added `get_kb_overview` MCP tool and CLI subcommand — single-call JSON snapshot of the entire knowledge base
  - Reports predicates with samples, assumptions, snapshots, persistence health, and mounted memory segments in one response
  - `sample_size` parameter (default `2`, clamped to `[0, 50]`); `0` returns predicates with empty `samples` arrays
  - Budget enforcement: payload capped at 64 KiB by progressively reducing `sample_size`; sets `truncated: true` when applied
  - `mounts` section reports `name`, `scope`, and `mode` of every mounted segment, sorted lexicographically for stable output
  - Available via MCP (`get_kb_overview`) and CLI (`zpm get-kb-overview [--sample-size N]`)
- **F021** ([#44](https://github.com/awf-project/zpm/pull/44)) added segmented memories — named, isolated knowledge segments backed by Trealla Prolog modules
  - Four new MCP tools: `create_memory`, `mount_memory`, `unmount_memory`, `list_memories`
  - Optional `memory` parameter on all 20 knowledge/reasoning tools for targeting specific segments
  - CLI subcommand group: `zpm memory create|mount|unmount|list`
  - `--memory` flag on existing CLI tool subcommands
  - Read-only mount mode (`ro`) to prevent accidental mutations
  - Dual-scope storage: project-local (`.zpm/kb/`) and global (`$XDG_DATA_HOME/zpm/kb/`)
  - Per-memory WAL and snapshot persistence with independent rotation
  - Cross-memory queries via Prolog module qualification syntax (`module:predicate(Args)`)
  - Mounts persist in `.zpm/mounts.json` and are restored on startup.
  - Auto-creation and auto-mount of `default` memory on boot for backward compatibility

### Fixed

- Snapshots and mutations targeting the `default` memory now route through the global `PersistenceManager` instead of the segment-local one. Previously, `save_snapshot` wrote `.pl` files to `.zpm/kb/default/` and `remember_fact` journaled to `.zpm/kb/default/journal.wal`, while `initBootstrap` restored from `.zpm/data/` — causing facts and snapshots on `default` to silently disappear across restarts.

### Changed

- Building from source now requires Zig 0.16.0 or later. ([#53](https://github.com/awf-project/zpm/pull/53))
- **`mount_memory` is now idempotent.** Calling it on an already-mounted segment returns success instead of raising `MemoryError.AlreadyMounted`. Required because `create_memory` writes the segment to the manifest and bootstrap auto-mounts it on subsequent invocations, which made an explicit `mount_memory` step fail spuriously in CLI lifecycles. Clients that previously relied on `is_error: true` to detect double-mounts will silently see success instead.
- **Knowledge base directory layout changed.** Persistence now uses `.zpm/kb/<name>/` per memory segment instead of the flat `.zpm/kb/` + `.zpm/data/` layout. Existing knowledge bases are not auto-migrated. Back up the existing `.zpm/` directory and move it aside before running `zpm init` to start a fresh knowledge base.

## [0.3.0] - 2026-04-29

### Added

- Tool subcommands now provide command-specific help and accept `--format json` or `--format text`. ([#41](https://github.com/awf-project/zpm/issues/41), [#42](https://github.com/awf-project/zpm/pull/42))

### Changed

- Use `zpm version` to print the version. The CLI now uses `zig-cli` for argument parsing, and `--version` and `-v` fall through to help. ([#42](https://github.com/awf-project/zpm/pull/42))

## [0.2.3] - 2026-04-23

### Fixed

- Bulk retraction with `retract_assumptions` now journals removed justifications and facts that lost their last supporting assumption. Replaying the WAL after a restart preserves those removals. ([#39](https://github.com/awf-project/zpm/issues/39), [#40](https://github.com/awf-project/zpm/pull/40))

## [0.2.2] - 2026-04-22

### Fixed

- `retract_assumption` now reports an unknown assumption as an error. Multi-step retractions are journaled atomically per assumption. ([#37](https://github.com/awf-project/zpm/issues/37), [#38](https://github.com/awf-project/zpm/pull/38))
- Facts restored by `restore_snapshot` are queryable even after earlier mutations in the same session. ([#38](https://github.com/awf-project/zpm/pull/38))

## [0.2.1] - 2026-04-22

### Fixed

- The CLI and MCP `serverInfo.version` now report the release version from `build.zig.zon`. The 0.1.1 and 0.2.0 binaries had reported 0.1.0.

## [0.2.0] - 2026-04-22

### Added

- Exposed all 22 MCP tools as CLI subcommands, including `zpm remember-fact` and `zpm query-logic`. ([#33](https://github.com/awf-project/zpm/issues/33), [#34](https://github.com/awf-project/zpm/pull/34))
- Added `zpm upgrade` with stable and development channels, SHA-256 verification, dry runs and atomic binary replacement. ([#35](https://github.com/awf-project/zpm/issues/35), [#36](https://github.com/awf-project/zpm/pull/36))

### Fixed

- Fixed checksum filenames in `SHA256SUMS` and the matching lookup in the installation script. ([b05c84d](https://github.com/awf-project/zpm/commit/b05c84dc))

## [0.1.1] - 2026-04-21

### Fixed

- Fixed macOS linker errors involving the standard output and error streams used for Prolog output capture. ([7d8e4e1](https://github.com/awf-project/zpm/commit/7d8e4e1e))

## [0.1.0] - 2026-04-21

### Added

- Introduced the JSON-RPC MCP server over standard input and output, with `echo` for connection checks and `zpm serve` to start the server. ([#1](https://github.com/awf-project/zpm/issues/1), [#21](https://github.com/awf-project/zpm/pull/21))
- Added tools to manage facts and rules, query Prolog, trace dependencies, check consistency, explain results and inspect the knowledge schema. ([#5](https://github.com/awf-project/zpm/pull/5), [#7](https://github.com/awf-project/zpm/pull/7), [#12](https://github.com/awf-project/zpm/pull/12), [#13](https://github.com/awf-project/zpm/pull/13), [#14](https://github.com/awf-project/zpm/pull/14), [#15](https://github.com/awf-project/zpm/pull/15))
- Added assumption tracking, belief and justification inspection, and retraction of dependent facts. ([#17](https://github.com/awf-project/zpm/pull/17))
- Added `zpm init`, project-local configuration and persistence under `.zpm/`, automatic journal replay and named snapshots. ([#19](https://github.com/awf-project/zpm/pull/19), [#23](https://github.com/awf-project/zpm/pull/23))
- Added release automation, installation support for Linux and macOS on x86_64 and ARM64, and a documentation site. ([#25](https://github.com/awf-project/zpm/pull/25), [#27](https://github.com/awf-project/zpm/pull/27), [#29](https://github.com/awf-project/zpm/pull/29), [#32](https://github.com/awf-project/zpm/pull/32))

### Changed

- Replaced the development Scryer-Prolog backend with Trealla via C FFI, removing the Rust build dependency. Query results use JSON, snapshots use Trealla's `listing/1`, and the WAL uses JSON Lines. **Earlier development snapshots and journals are incompatible** with these formats. ([#3](https://github.com/awf-project/zpm/pull/3), [#30](https://github.com/awf-project/zpm/issues/30), [#31](https://github.com/awf-project/zpm/pull/31))

[Unreleased]: https://github.com/awf-project/zpm/compare/v0.7.0...HEAD
[0.7.0]: https://github.com/awf-project/zpm/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/awf-project/zpm/compare/v0.5.1...v0.6.0
[0.5.1]: https://github.com/awf-project/zpm/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/awf-project/zpm/compare/v0.4.5...v0.5.0
[0.4.5]: https://github.com/awf-project/zpm/compare/v0.4.4...v0.4.5
[0.4.4]: https://github.com/awf-project/zpm/compare/v0.4.3...v0.4.4
[0.4.3]: https://github.com/awf-project/zpm/compare/v0.4.2...v0.4.3
[0.4.2]: https://github.com/awf-project/zpm/compare/v0.4.1...v0.4.2
[0.4.1]: https://github.com/awf-project/zpm/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/awf-project/zpm/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/awf-project/zpm/compare/v0.2.3...v0.3.0
[0.2.3]: https://github.com/awf-project/zpm/compare/v0.2.2...v0.2.3
[0.2.2]: https://github.com/awf-project/zpm/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/awf-project/zpm/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/awf-project/zpm/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/awf-project/zpm/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/awf-project/zpm/tree/v0.1.0
