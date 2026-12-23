#lang racket/base

;; Entry point: `racket cli/main.rkt <command> ...`. See
;; docs/AGENT-OPERATIONS.md for the operation table.

(require "../racket/booklight/cli.rkt")

(module+ main
  (define code (run (vector->list (current-command-line-arguments))))
  (exit code))
