#lang racket/base

;; The agent operation table: every use case reachable without the web
;; UI, with its command, inputs, output JSON and permission. The CLI
;; dispatches on it and docs/AGENT-OPERATIONS.md is rendered from it
;; (`racket racket/booklight/operations.rkt > docs/AGENT-OPERATIONS.md`,
;; CI fails on drift). racket/tests/cli-test.rkt pins the contract.

(require racket/format
         racket/string)

(provide agent-operations
         operations->markdown
         CLI-COMMANDS
         exit-ok exit-failure exit-usage)

(define exit-ok 0)
(define exit-failure 1)
(define exit-usage 2)

;; permission: 'read only reads files the user names (the document, the
;; annotation store); 'file-write writes exactly the file the user asked
;; for. The CLI never writes the annotation store — that stays owned by
;; the desktop instance — so there is no write race to arbitrate.
(define (agent-operations)
  (list
   (hasheq 'name "open-document"
           'command "open"
           'permission 'read
           'inputs "<file.epub|file.pdf> [--config-dir <dir>]"
           'output "{ok, command, document: {file, kind, title, chapters|pages, toc (epub only)}}"
           'exit "0 · 1 file missing, unreadable or not a supported document · 2 usage")
   (hasheq 'name "list-annotations"
           'command "annotations"
           'permission 'read
           'inputs "<file> [--mode auto|central|sidecar] [--config-dir <dir>]"
           'output "{ok, command, document: {file, mode, recoveryPending, annotations: [...], bookmarks: [...]}}"
           'exit "0 · 1 file missing or store unreadable · 2 usage")
   (hasheq 'name "export-annotations"
           'command "export"
           'permission 'file-write
           'inputs "annotations <file> --output <file.md> [--title <text>] [--mode auto|central|sidecar] [--config-dir <dir>]"
           'output "{ok, command, path, annotations, bookmarks}"
           'exit "0 · 1 file missing, store unreadable, or output inside the annotation store (store-write-refused) · 2 usage")
   (hasheq 'name "operation-table"
           'command "operations"
           'permission 'read
           'inputs "none"
           'output "the table itself as JSON"
           'exit "0")))

(define CLI-COMMANDS
  (map (lambda (op) (hash-ref op 'command)) (agent-operations)))

(define (operations->markdown)
  (define rows
    (for/list ([op (in-list (agent-operations))])
      (format "| `~a` | `~a` | ~a | ~a | ~a | ~a |"
              (hash-ref op 'name)
              (hash-ref op 'command)
              (hash-ref op 'permission)
              (hash-ref op 'inputs)
              (hash-ref op 'output)
              (hash-ref op 'exit))))
  (string-append
   "# Booklight agent operations\n\n"
   "Generated from `racket/booklight/operations.rkt` — edit the table, not this file.\n\n"
   "Entry: `racket cli/main.rkt <command>`. One-shot only: no MCP server, no local API. "
   "Every command prints one JSON object; `ok` is the first field to check. "
   "Exit codes: 0 success · 1 failure · 2 usage error. "
   "`--config-dir` points the CLI at a Booklight profile (default: the desktop profile); "
   "the CLI never writes the annotation store, so it is safe to run while the desktop instance is open.\n\n"
   "| Use case | Command | Permission | Inputs | Output | Exit codes |\n"
   "|---|---|---|---|---|---|\n"
   (string-join rows "\n")
   "\n"))

(module+ main
  (display (operations->markdown)))
