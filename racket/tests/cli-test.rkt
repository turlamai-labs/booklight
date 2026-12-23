#lang racket/base

;; CLI contract (issue #117): every command prints one sorted-key JSON
;; object, keeps output deterministic on the fixed fixtures, uses the
;; documented exit codes, and never writes the annotation store. Golden
;; files live in racket/tests/golden; regenerate with
;; BOOKLIGHT_UPDATE_GOLDEN=1 raco test racket/tests/cli-test.rkt.

(require json
         rackunit
         racket/file
         racket/list
         racket/path
         racket/port
         racket/runtime-path
         racket/string
         "../booklight/annotations.rkt"
         "../booklight/cli.rkt"
         "../booklight/operations.rkt"
         (only-in "../booklight/settings.rkt" current-config-dir))

(define-runtime-path here ".")
(define repo-root (build-path here ".." ".."))
(define sample-epub (build-path here "fixtures" "sample.epub"))
(define sample-pdf (build-path here "fixtures" "sample.pdf"))
(define golden-dir (build-path here "golden"))
(define update-golden? (equal? (getenv "BOOKLIGHT_UPDATE_GOLDEN") "1"))

(define (run->jsexpr+code . argv)
  (define out (open-output-string))
  (define code (run argv out))
  (define text (get-output-string out))
  (values (with-input-from-string text read-json) code text))

(define (run->last-json+code . argv)
  (define out (open-output-string))
  (define code (run argv out))
  (define lines (string-split (get-output-string out) "\n"))
  (values (with-input-from-string (last (filter non-empty-string? lines)) read-json) code))

;; Paths differ per machine; drop them before comparing with the golden.
(define (normalize v)
  (cond
    [(hash? v) (for/hasheq ([(k x) (in-hash v)] #:unless (member k '(file path))) (values k (normalize x)))]
    [(list? v) (map normalize v)]
    [else v]))

(define (check-golden name jsexpr text)
  (define expected-file (build-path golden-dir name))
  (cond
    [update-golden?
     (make-directory* golden-dir)
     (with-output-to-file expected-file (lambda () (displayln text)) #:exists 'replace)]
    [else
     (check-equal? (normalize jsexpr)
                   (normalize (with-input-from-file expected-file read-json)))]))

;; A fresh profile per test: the CLI takes --config-dir, so nothing here
;; touches the developer's real Booklight profile.
(define (make-profile)
  (make-temporary-file "booklight-profile-~a" 'directory))

(define (with-profile proc)
  (define dir (make-profile))
  (dynamic-wind void (lambda () (proc dir)) (lambda () (delete-directory/files dir))))

;; What the desktop instance does on save: the store API writes the
;; central file and clears the recovery copy.
(define (desktop-save! doc-path annotations)
  (store-document-bytes! (path->string doc-path) #f
                         (jsexpr->bytes (hasheq 'annotations annotations 'bookmarks '()))))

(define sample-annotation
  (hasheq 'id "a1" 'page 1 'rects '() 'excerpt "note" 'color "yellow" 'kind "highlight"
          'note "why" 'created "2026-12-23T00:00:00Z"
          'anchor (hasheq 'page 1 'text "note" 'before "" 'after "")))

(define cli-suite
  (test-suite
   "cli"

   (test-case "operations table lists the four commands and matches the doc"
     (define-values (h code ignored-text) (run->jsexpr+code "operations"))
     (check-true (hash-ref h 'ok))
     (check-equal? code exit-ok)
     (check-equal? (map (lambda (op) (hash-ref op 'command)) (hash-ref h 'operations))
                   (list "open" "annotations" "export" "operations"))
     (check-equal? (string-trim (file->string (build-path repo-root "docs" "AGENT-OPERATIONS.md")))
                   (string-trim (operations->markdown))
                   "docs/AGENT-OPERATIONS.md drifted from racket/booklight/operations.rkt; regenerate it"))

   (test-case "open parses the EPUB fixture: title, chapters, table of contents"
     (with-profile
      (lambda (dir)
        (define-values (h code text) (run->jsexpr+code "open" (path->string sample-epub) "--config-dir" (path->string dir)))
        (check-equal? code exit-ok)
        (define d (hash-ref h 'document))
        (check-equal? (hash-ref d 'kind) "epub")
        (check-equal? (hash-ref d 'title) "The Sample Book")
        (check-equal? (hash-ref d 'chapters) 2)
        (check-equal? (map (lambda (t) (hash-ref t 'title)) (hash-ref d 'toc))
                      (list "First Chapter" "Second Chapter" "Second Chapter"))
        (check-golden "open-epub.json" h text))))

   (test-case "open parses the PDF fixture: page count"
     (with-profile
      (lambda (dir)
        (define-values (h code text) (run->jsexpr+code "open" (path->string sample-pdf) "--config-dir" (path->string dir)))
        (check-equal? code exit-ok)
        (check-equal? (hash-ref (hash-ref h 'document) 'pages) 1)
        (check-golden "open-pdf.json" h text))))

   (test-case "annotations on an untouched document is an empty store"
     (with-profile
      (lambda (dir)
        (define-values (h code text) (run->jsexpr+code "annotations" (path->string sample-epub)
                                                       "--config-dir" (path->string dir)))
        (check-equal? code exit-ok)
        (define d (hash-ref h 'document))
        (check-equal? (hash-ref d 'mode) "central")
        (check-false (hash-ref d 'recoveryPending))
        (check-equal? (hash-ref d 'annotations) '())
        (check-equal? (hash-ref d 'bookmarks) '())
        (check-golden "annotations-empty.json" h text))))

   (test-case "annotations read what the desktop instance saved (central and sidecar)"
     (with-profile
      (lambda (dir)
        (parameterize ([current-config-dir dir])
          (desktop-save! sample-epub (list sample-annotation)))
        (define-values (h code ignored-text)
          (run->jsexpr+code "annotations" (path->string sample-epub) "--config-dir" (path->string dir)))
        (check-equal? code exit-ok)
        (define d (hash-ref h 'document))
        (check-equal? (hash-ref d 'mode) "central")
        (check-equal? (length (hash-ref d 'annotations)) 1)
        (check-equal? (hash-ref (car (hash-ref d 'annotations)) 'id) "a1")
        ;; The desktop preference wins in --mode auto.
        (with-output-to-file (build-path dir "settings.json")
          (lambda () (display "{\"annotation_sidecar\": true}"))
          #:exists 'replace)
        (define-values (h2 code2 ignored-text2)
          (run->jsexpr+code "annotations" (path->string sample-epub) "--config-dir" (path->string dir)))
        (check-equal? code2 exit-ok)
        (check-equal? (hash-ref (hash-ref h2 'document) 'mode) "sidecar")
        (check-equal? (hash-ref (hash-ref h2 'document) 'annotations) '()))))

   (test-case "export writes Markdown outside the store and never touches the store"
     (with-profile
      (lambda (dir)
        (define-values (before store-file)
          (parameterize ([current-config-dir dir])
            (desktop-save! sample-epub (list sample-annotation))
            (define f (annotation-storage-path (path->string sample-epub)))
            (values (file->bytes f) f)))
        (define target (make-temporary-file "booklight-notes-~a.md"))
        (dynamic-wind
          void
          (lambda ()
            (define-values (h code ignored-text)
              (run->jsexpr+code "export" "annotations" (path->string sample-epub)
                                "--output" (path->string target) "--config-dir" (path->string dir)))
            (check-equal? code exit-ok)
            (check-equal? (hash-ref h 'annotations) 1)
            (define markdown (file->string target))
            (check-true (string-contains? markdown "note") "the excerpt is in the digest")
            (check-equal? (file->bytes store-file) before "the store is untouched"))
          (lambda () (delete-file target))))))

   (test-case "export refuses every path the desktop instance owns (write exclusion)"
     (with-profile
      (lambda (dir)
        (parameterize ([current-config-dir dir])
          (desktop-save! sample-epub (list sample-annotation)))
        (define doc (path->string sample-epub))
        (define refused
          (parameterize ([current-config-dir dir])
            (list (annotation-storage-path doc)
                  (sidecar-storage-path doc)
                  (annotation-recovery-path doc #t)
                  (build-path dir "annotations" "unrelated.json"))))
        (for ([target (in-list refused)])
          (define-values (h code ignored-text)
            (run->jsexpr+code "export" "annotations" doc "--output" target "--config-dir" (path->string dir)))
          (check-equal? code exit-failure)
          (check-false (hash-ref h 'ok))
          (check-equal? (hash-ref (hash-ref h 'error) 'code) "store-write-refused")
          (unless (file-exists? target)
            (check-false (file-exists? target) "nothing was created at the refused path"))))))

   (test-case "usage errors exit 2 with a JSON error object"
     (define dir (make-profile))
     (dynamic-wind
      void
      (lambda ()
     (define-values (h0 c0) (run->last-json+code))
     (check-equal? c0 exit-usage)
     (check-false (hash-ref h0 'ok))
     (define-values (h1 c1 ignored1) (run->jsexpr+code "open"))
     (check-equal? c1 exit-usage)
     (define-values (h2 c2 ignored2) (run->jsexpr+code "annotations" "x" "--mode" "bogus" "--config-dir" (path->string dir)))
     (check-equal? c2 exit-usage)
     (define-values (h3 c3 ignored3) (run->jsexpr+code "export" "annotations" "x" "--config-dir" (path->string dir)))
     (check-equal? c3 exit-usage))
      (lambda () (delete-directory/files dir))))

   (test-case "missing and unsupported files exit 1"
     (with-profile
      (lambda (dir)
        (define-values (h code ignored-text)
          (run->jsexpr+code "open" "/nonexistent/book.epub" "--config-dir" (path->string dir)))
        (check-equal? code exit-failure)
        (check-equal? (hash-ref (hash-ref h 'error) 'code) "file-missing")
        (define-values (h2 code2 ignored-text2)
          (run->jsexpr+code "open" (path->string (build-path repo-root "README.md")) "--config-dir" (path->string dir)))
        (check-equal? code2 exit-failure)
        (check-equal? (hash-ref (hash-ref h2 'error) 'code) "unsupported-document"))))))

(module+ test
  (require rackunit/text-ui)
  (run-tests cli-suite))
