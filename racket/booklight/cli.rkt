#lang racket/base

;; Booklight CLI — the one-shot entry next to the web UI (issue #117):
;; open/parse a document, list its annotations, export annotations as
;; Markdown, print the operation table. Every command prints one JSON
;; object (sorted keys) and exits 0 success · 1 failure · 2 usage error.
;; The CLI never writes the annotation store: that stays owned by the
;; desktop instance, so the two can run at the same time without a
;; write race. `export` only writes the file the user names and refuses
;; a target inside the store.

(require json
         racket/file
         racket/format
         racket/path
         racket/string
         "annotations.rkt"
         "epub.rkt"
         "operations.rkt"
         "pdfdoc.rkt"
         (only-in "settings.rkt" current-config-dir resolve-config-dir))

(provide run
         write-cli-json
         usage-text
         annotation-mode
         store-path?)

(struct cli-error (code message exit) #:transparent)

(define (failure code message) (cli-error code message exit-failure))
(define (usage code message) (cli-error code message exit-usage))

(define usage-text
  (string-append
   "usage: racket cli/main.rkt <command> ...\n"
   "commands:\n"
   "  open <file.epub|file.pdf>                        title, chapters/pages, table of contents\n"
   "  annotations <file> [--mode auto|central|sidecar]  annotations and bookmarks as stored\n"
   "  export annotations <file> --output <file.md>     annotations as Markdown\n"
   "  operations                                       the agent operation table\n"
   "options: --config-dir <dir>  Booklight profile to read (default: the desktop profile)\n"))

;; ------------------------------------------------------------- JSON writing

;; Sorted keys on one line: the output is a contract (golden tests), so
;; its shape must not depend on hash iteration order.
(define (write-cli-json out v)
  (cond
    [(hash? v)
     (display "{" out)
     (define keys (sort (hash-keys v) string<? #:key (lambda (k) (if (symbol? k) (symbol->string k) k))))
     (for ([k (in-list keys)] [i (in-naturals)])
       (unless (zero? i) (display "," out))
       (display (jsexpr->string (if (symbol? k) (symbol->string k) k)) out)
       (display ":" out)
       (write-cli-json out (hash-ref v k)))
     (display "}" out)]
    [(list? v)
     (display "[" out)
     (for ([item (in-list v)] [i (in-naturals)])
       (unless (zero? i) (display "," out))
       (write-cli-json out item))
     (display "]" out)]
    [(eq? v #t) (display "true" out)]
    [(eq? v #f) (display "false" out)]
    [(eq? v 'null) (display "null" out)]
    [(string? v) (display (jsexpr->string v) out)]
    [(number? v) (display (~a v) out)]
    [(symbol? v) (display (jsexpr->string (symbol->string v)) out)]
    [(bytes? v) (display (jsexpr->string (bytes->string/utf-8 v)) out)]
    [else (error 'cli "cannot serialize ~s" v)]))

(define (emit out v)
  (write-cli-json out v)
  (newline out))

(define (ok command . fields)
  (define h (make-hasheq (list (cons 'ok #t) (cons 'command command))))
  (let loop ([fs fields])
    (unless (null? fs)
      (hash-set! h (car fs) (cadr fs))
      (loop (cddr fs))))
  h)

(define (error-json command code message)
  (hasheq 'ok #f 'command command 'error (hasheq 'code code 'message message)))

;; -------------------------------------------------------------------- entry

;; -> (values option-hash positional-args); `--config-dir` is consumed here.
(define (parse-options args value-flags)
  (define opts (make-hash))
  (let loop ([rest args] [positional '()])
    (cond
      [(null? rest) (values opts (reverse positional))]
      [(member (car rest) value-flags)
       => (lambda (flag)
            (when (null? (cdr rest))
              (raise (usage "usage" (format "~a needs a value" (car flag)))))
            (hash-set! opts (car flag) (cadr rest))
            (loop (cddr rest) positional))]
      [(string-prefix? (car rest) "--")
       (raise (usage "usage" (format "unknown option ~a" (car rest))))]
      [else (loop (cdr rest) (cons (car rest) positional))])))

(define (run argv [out (current-output-port)])
  (define current-command (make-parameter "unknown"))
  (with-handlers ([cli-error?
                   (lambda (e)
                     (emit out (error-json (current-command) (cli-error-code e) (cli-error-message e)))
                     (cli-error-exit e))]
                  [exn:fail?
                   (lambda (e)
                     (emit out (error-json (current-command) "internal" (exn-message e)))
                     exit-failure)])
    (cond
      [(null? argv)
       (display usage-text out)
       (emit out (error-json "unknown" "usage" "no command given"))
       exit-usage]
      [else
       (define-values (opts positional) (parse-options argv '("--config-dir" "--mode" "--output" "--title")))
       (define config-dir (hash-ref opts "--config-dir" #f))
       (when config-dir
         (unless (directory-exists? config-dir)
           (raise (usage "config-dir-missing" (format "--config-dir does not exist: ~a" config-dir))))
         (current-config-dir (resolve-config-dir (path->directory-path (simplify-path config-dir)))))
       (define command (and (pair? positional) (car positional)))
       ;; Options given before the command name are handed to the command.
       (define args
        (append (for*/list ([k (in-list '("--mode" "--output" "--title"))]
                           #:when (hash-ref opts k #f)
                           [v (in-list (list k (hash-ref opts k)))])
                  v)
                (if (pair? positional) (cdr positional) '())))
       (unless (member command CLI-COMMANDS)
         (display usage-text out)
         (raise (usage "unknown-command" (format "unknown command ~a" command))))
       (current-command command)
       (cond
         [(string=? command "open") (cmd-open args out)]
         [(string=? command "annotations") (cmd-annotations args out)]
         [(string=? command "export") (cmd-export args out)]
         [else (emit out (ok "operations" 'operations (agent-operations))) exit-ok])])))

;; The path is kept exactly as given: the annotation store keys documents
;; by the path string the desktop instance was handed, so normalizing it
;; here would look up a different document.
(define (require-file positional)
  (unless (pair? positional)
    (raise (usage "usage" "a document path is required")))
  (define file (string->path (car positional)))
  (unless (file-exists? file)
    (raise (failure "file-missing" (format "no such file: ~a" (path->string file)))))
  file)

;; ------------------------------------------------------------ annotation mode

;; auto = the desktop preference (settings.json "annotation_sidecar"),
;; central when there is no profile yet.
(define (annotation-mode opts)
  (define requested (hash-ref opts "--mode" "auto"))
  (unless (member requested '("auto" "central" "sidecar"))
    (raise (usage "usage" "--mode must be auto, central or sidecar")))
  (cond
    [(string=? requested "sidecar") 'sidecar]
    [(string=? requested "central") 'central]
    [else
     (define settings-file (build-path (current-config-dir) "settings.json"))
     (if (file-exists? settings-file)
         (with-handlers ([exn:fail? (lambda (_) 'central)])
           (if (hash-ref (read-json (open-input-file settings-file)) 'annotation_sidecar #f)
               'sidecar
               'central))
         'central)]))

(define (store-path? path doc)
  ;; Any file the desktop instance owns for this document.
  (define p (path->string (simplify-path path)))
  (define doc-path (path->string doc))
  (define owned
    (map (lambda (s) (path->string (simplify-path (if (string? s) (string->path s) s))))
         (list (annotation-storage-path doc-path)
               (sidecar-storage-path doc-path)
               (legacy-sidecar-path doc-path)
               (annotation-recovery-path doc-path #f)
               (annotation-recovery-path doc-path #t))))
  (define store-dir (path->string (simplify-path (annotations-dir-path))))
  (or (member p owned)
      (and (string-prefix? p store-dir)
           (> (string-length p) (string-length store-dir))
           (char=? (string-ref p (string-length store-dir))
                   (if (eq? (system-path-convention-type) 'windows) #\\ #\/)))
      #f))

;; ---------------------------------------------------------------- commands

(define (cmd-open args out)
  (define-values (opts positional) (parse-options args '()))
  (define file (require-file positional))
  (define ext
    (let ([e (path-get-extension file)])
      (if e (string-downcase (bytes->string/utf-8 e)) "")))
  (define document
    (cond
      [(member ext '(".epub")) (epub-summary file)]
      [(member ext '(".pdf")) (pdf-summary file)]
      [else (raise (failure "unsupported-document"
                            (format "~a is not an .epub or .pdf document" (path->string file))))]))
  (emit out (ok "open" 'document document))
  exit-ok)

(define (epub-summary file)
  (define data (file->bytes file))
  (define book (open-epub data (path->string file)))
  (hasheq 'file (path->string file)
          'kind "epub"
          'title (epub-book-title book)
          'author (epub-author data)
          'chapters (length (epub-book-spine book))
          'toc (for/list ([t (in-list (epub-book-toc book))])
                 (hasheq 'title (epub-toc-item-title t)
                         'chapter (epub-toc-item-chapter t)
                         'level (epub-toc-item-level t)))))

(define (pdf-summary file)
  (define doc (parse-pdf (file->bytes file)))
  (hasheq 'file (path->string file)
          'kind "pdf"
          'title #f
          'pages (length (pdf-page-refs doc))))

(define (load-annotations doc mode)
  (define doc-path (path->string doc))
  (define data (load-document-bytes doc-path (eq? mode 'sidecar)))
  (define value (read-json (open-input-bytes data)))
  (hasheq 'file doc-path
          'mode (symbol->string mode)
          'recoveryPending (annotation-recovery-pending? doc-path (eq? mode 'sidecar))
          'annotations (hash-ref value 'annotations '())
          'bookmarks (hash-ref value 'bookmarks '())))

(define (cmd-annotations args out)
  (define-values (opts positional) (parse-options args '("--mode")))
  (define mode (annotation-mode opts)) ; validate options before touching files
  (define file (require-file positional))
  (define document (load-annotations file mode))
  (emit out (ok "annotations" 'document document))
  exit-ok)

(define (cmd-export args out)
  (define-values (opts positional) (parse-options args '("--mode" "--output" "--title")))
  (unless (and (pair? positional) (string=? (car positional) "annotations"))
    (raise (usage "usage" "usage: export annotations <file> --output <file.md>")))
  (define output (hash-ref opts "--output" #f))
  (unless output
    (raise (usage "usage" "--output is required")))
  (define mode (annotation-mode opts))
  (define file (require-file (cdr positional)))
  (define target (simplify-path (if (string? output) (string->path output) output)))
  (when (store-path? target file)
    (raise (failure "store-write-refused"
                    "the annotation store belongs to the desktop instance; choose a path outside it")))
  (define document (load-annotations file mode))
  (define markdown
    (document-bytes->markdown
     (load-document-bytes (path->string file) (eq? mode 'sidecar))
     (hash-ref opts "--title" (path->string file))))
  (call-with-output-file target #:exists 'replace
    (lambda (port) (display markdown port)))
  (emit out (ok "export"
                'path (path->string target)
                'annotations (length (hash-ref document 'annotations))
                'bookmarks (length (hash-ref document 'bookmarks))))
  exit-ok)
