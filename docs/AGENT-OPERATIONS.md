# Booklight agent operations

Generated from `racket/booklight/operations.rkt` — edit the table, not this file.

Entry: `racket cli/main.rkt <command>`. One-shot only: no MCP server, no local API. Every command prints one JSON object; `ok` is the first field to check. Exit codes: 0 success · 1 failure · 2 usage error. `--config-dir` points the CLI at a Booklight profile (default: the desktop profile); the CLI never writes the annotation store, so it is safe to run while the desktop instance is open.

| Use case | Command | Permission | Inputs | Output | Exit codes |
|---|---|---|---|---|---|
| `open-document` | `open` | read | <file.epub|file.pdf> [--config-dir <dir>] | {ok, command, document: {file, kind, title, chapters|pages, toc (epub only)}} | 0 · 1 file missing, unreadable or not a supported document · 2 usage |
| `list-annotations` | `annotations` | read | <file> [--mode auto|central|sidecar] [--config-dir <dir>] | {ok, command, document: {file, mode, recoveryPending, annotations: [...], bookmarks: [...]}} | 0 · 1 file missing or store unreadable · 2 usage |
| `export-annotations` | `export` | file-write | annotations <file> --output <file.md> [--title <text>] [--mode auto|central|sidecar] [--config-dir <dir>] | {ok, command, path, annotations, bookmarks} | 0 · 1 file missing, store unreadable, or output inside the annotation store (store-write-refused) · 2 usage |
| `operation-table` | `operations` | read | none | the table itself as JSON | 0 |
