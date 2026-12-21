#lang racket/base
;; Release-asset gate for the component bridge feed (#116).
;;
#|
The glaze CLI gate cannot express this feed: check-release-assets crashes
on component-less artifacts (symbol->string of #f) and treats the bridge's
deliberate app+legacy pairs over one physical file as "multiple identities
point to the same file". This gate keeps the essential invariants and adds
the bridge's own:

  - the manifest signature authenticates under the release public key
    (and the key id / application id when given);
  - every signed URL is a safe single-segment file under the base URL,
    which must be an immutable release location (no .../latest);
  - every referenced asset is a regular staged file (no symlinks)
    matching the signed size and SHA-256;
  - every (platform, architecture, installer) target carries exactly one
    'app entry and at most one component-less legacy twin, and the twin
    must name the same file with the same digest as its 'app entry — the
    twin is an alias for the same bits, never a second artifact.

Usage:
  racket scripts/verify-release-assets.rkt <manifest> <public-key> <dir>
      --base-url <url> [--application-id <id>] [--key-id <id>] [--json]

<public-key> is the Ed25519 release public key as SPKI DER or PEM.
|#

(require crypto
         (only-in crypto/libcrypto libcrypto-factory)
         json
         net/base64
         racket/file
         racket/list
         racket/match
         racket/path
         racket/string
         rivet/distribution)
(crypto-factories (list libcrypto-factory))

;; ---------- command line ----------

(define (usage-error message)
  (eprintf "verify-release-assets: ~a\n" message)
  (eprintf "usage: verify-release-assets.rkt <manifest> <public-key> <release-dir> --base-url <url> [--application-id <id>] [--key-id <id>] [--json]\n")
  (exit 2))

(define-values (manifest-path key-path release-dir options)
  (let parse ([pending (vector->list (current-command-line-arguments))]
              [positional '()]
              [opts (hasheq)])
    (cond
      [(null? pending)
       (unless (= (length positional) 3)
         (usage-error "expected <manifest> <public-key> <release-dir>"))
       (define base-url (hash-ref opts 'base-url #f))
       (unless base-url (usage-error "--base-url is required"))
       (define args (reverse positional))
       (values (first args) (second args) (third args) opts)]
      [(member (first pending) '("--base-url" "--application-id" "--key-id"))
       (when (or (null? (rest pending)) (string-prefix? (second pending) "--"))
         (usage-error (format "~a needs a value" (first pending))))
       (parse (rest (rest pending)) positional
              (hash-set opts
                        (string->symbol (substring (first pending) 2))
                        (second pending)))]
      [(equal? (first pending) "--json")
       (parse (rest pending) positional (hash-set opts 'json? #t))]
      [(string-prefix? (first pending) "--")
       (usage-error (format "unknown option ~a" (first pending)))]
      [else (parse (rest pending) (cons (first pending) positional) opts)])))

;; ---------- key loading (SPKI DER or PEM) ----------

(define (load-public-key path)
  (define raw (file->bytes path))
  (define der
    (if (regexp-match? #"-----BEGIN" raw)
        (let* ([text (bytes->string/utf-8 raw)]
               [lines
                (for/list ([line (in-list (string-split text "\n"))]
                           #:when (regexp-match? #px"^[A-Za-z0-9+/]+={0,2}$" (string-trim line)))
                  (string-trim line))])
          (base64-decode (string->bytes/utf-8 (string-append* lines))))
        raw))
  (bytes->ed25519-public-key der))

;; ---------- URL helpers (ported from the glaze gate's invariants) ----------

(define (installer-extension installer)
  (case installer
    [(exe) ".exe"] [(msi) ".msi"] [(zip) ".zip"] [(dmg) ".dmg"]
    [(appimage) ".AppImage"] [(deb) ".deb"] [(rpm) ".rpm"] [(pkg) ".pkg"]
    [(tar.gz) ".tar.gz"]
    [else #f]))

(define (release-base-url-problems base-url)
  (define problems '())
  (define (problem! message) (set! problems (cons message problems)))
  (cond
    [(not (regexp-match? #px"^https://[^/]+/.+" base-url))
     (problem! "release base URL must be an HTTPS URL with a path")]
    [(regexp-match? #px"[?#]" base-url)
     (problem! "release base URL must not contain a query or fragment")]
    [(and (regexp-match? #px"^https://github[.]com/" base-url)
          (not (and (regexp-match? #px"^https://github[.]com/[^/]+/[^/]+/releases/download/[^/]+$" base-url)
                    (not (regexp-match? #px"/releases/download/latest$" base-url)))))
     (problem! "GitHub release base URL must pin an immutable tag (.../releases/download/<tag>, not latest)")])
  (reverse problems))

(define (github-release-tag base-url)
  (match (regexp-match #px"/releases/download/([^/]+)$" base-url)
    [(list _ tag) tag]
    [_ #f]))

;; Extract the literal single-segment filename a signed URL points at
;; under the release base; do not decode escapes or let a signed path
;; escape the release directory.
(define (asset-name-for-url url base-url)
  (let ([prefix (string-append (string-trim base-url "/" #:right? #t) "/")])
    (and (string-prefix? url prefix)
         (let ([name (substring url (string-length prefix))])
           (and (regexp-match? #px"^[A-Za-z0-9][A-Za-z0-9._+-]*$" name)
                (not (member name '("." "..")))
                name)))))

;; ---------- the gate ----------

(define (run-gate!)
  (define problems '())
  (define (problem! fmt . args)
    (set! problems (cons (apply format fmt args) problems)))

  (define base-url (hash-ref options 'base-url))
  (for ([p (in-list (release-base-url-problems base-url))])
    (problem! "~a" p))

  (define manifest
    (call-with-input-file manifest-path
      (lambda (in)
        (verify-signed-manifest in (load-public-key key-path)
                                #:key-id (hash-ref options 'key-id #f)))))
  (define version (update-manifest-version manifest))
  (define application-id (update-manifest-application-id manifest))
  (when (hash-ref options 'application-id #f)
    (unless (string=? (hash-ref options 'application-id) application-id)
      (problem! "signed application identity ~a does not match expected ~a"
                application-id (hash-ref options 'application-id))))
  (define gh-tag (github-release-tag base-url))
  (when gh-tag
    (unless (string=? gh-tag (string-append "v" version))
      (problem! "GitHub release tag ~a does not match signed manifest version (expected v~a)"
                gh-tag version)))

  (define artifacts (update-manifest-artifacts manifest))

  ;; Per-asset facts: existence, regular-file, size, digest.
  (define asset-rows
    (for/list ([artifact (in-list artifacts)])
      (define url (update-artifact-url artifact))
      (define name (asset-name-for-url url base-url))
      (define asset-problems '())
      (define (aproblem! fmt . args)
        (set! asset-problems (cons (apply format fmt args) asset-problems)))
      (define path (and name (build-path release-dir name)))
      (cond
        [(not name)
         (aproblem! "signed asset URL ~a is not a safe single-segment file under the release base" url)]
        [(not (file-exists? path))
         (aproblem! "signed release asset ~a is missing" name)]
        [(link-exists? path)
         (aproblem! "release asset ~a must be a regular file, not a symlink" name)]
        [else
         (define ext (installer-extension (update-artifact-installer artifact)))
         (when (and ext (not (string-suffix? (string-downcase name) (string-downcase ext))))
           (aproblem! "asset ~a does not match installer ~a (expected extension ~a)"
                      name (update-artifact-installer artifact) ext))
         (unless (= (file-size path) (update-artifact-size artifact))
           (aproblem! "release asset ~a size mismatch (expected ~a, actual ~a)"
                      name (update-artifact-size artifact) (file-size path)))
         (unless (string-ci=? (sha256-file/hex path) (update-artifact-sha256 artifact))
           (aproblem! "release asset ~a SHA-256 does not match the signed manifest" name))])
      (for ([p (in-list (reverse asset-problems))]) (problem! "~a" p))
      (hasheq 'name (or name url)
              'platform (symbol->string (update-artifact-platform artifact))
              'architecture (symbol->string (update-artifact-architecture artifact))
              'installer (symbol->string (update-artifact-installer artifact))
              'component (let ([component (update-artifact-component artifact)])
                           (if component (symbol->string component) "legacy"))
              'ok (null? asset-problems)
              'problems (reverse asset-problems))))

  ;; Bridge shape: per (platform, architecture, installer) target exactly
  ;; one 'app entry, at most one legacy twin, and the twin must be a pure
  ;; alias — same file name, size, and digest as its 'app entry.
  (define by-target
    (for/fold ([table (hash)])
              ([artifact (in-list artifacts)])
      (define key (list (update-artifact-platform artifact)
                        (update-artifact-architecture artifact)
                        (update-artifact-installer artifact)))
      (hash-update table key (lambda (rows) (cons artifact rows)) '())))
  (for ([(target rows) (in-hash by-target)])
    (define components (map update-artifact-component rows))
    (unless (= (count (lambda (c) (eq? c 'app)) components) 1)
      (problem! "target ~a must carry exactly one 'app entry (found ~a)"
                (string-join (map symbol->string target) ":")
                (count (lambda (c) (eq? c 'app)) components)))
    (unless (<= (count not components) 1)
      (problem! "target ~a carries more than one legacy twin"
                (string-join (map symbol->string target) ":")))
    (for ([component (in-list components)])
      (unless (memq component '(app #f))
        (problem! "target ~a carries unsupported component ~a"
                  (string-join (map symbol->string target) ":") component)))
    (define app-row (findf (lambda (a) (eq? (update-artifact-component a) 'app)) rows))
    (define twin-row (findf (lambda (a) (not (update-artifact-component a))) rows))
    (when (and app-row twin-row)
      (unless (and (string=? (asset-name-for-url (update-artifact-url app-row) base-url)
                             (asset-name-for-url (update-artifact-url twin-row) base-url))
                   (= (update-artifact-size app-row) (update-artifact-size twin-row))
                   (string-ci=? (update-artifact-sha256 app-row) (update-artifact-sha256 twin-row)))
        (problem! "target ~a: the legacy twin must alias the 'app entry's file, size, and digest"
                  (string-join (map symbol->string target) ":")))))

  (define report
    (hasheq 'ok (null? problems)
            'problems (reverse problems)
            'version version
            'application-id application-id
            'base-url base-url
            'assets asset-rows))
  (if (hash-ref options 'json? #f)
      (begin (write-json report) (newline))
      (begin
        (if (hash-ref report 'ok)
            (printf "verified ~a signed release asset entries for ~a ~a\n"
                    (length asset-rows) application-id version)
            (begin
              (printf "release asset verification FAILED for ~a ~a:\n" application-id version)
              (for ([p (in-list (hash-ref report 'problems))])
                (printf "  - ~a\n" p))))
        (flush-output)))
  (if (hash-ref report 'ok) (exit 0) (exit 1)))

(with-handlers ([exn:fail?
                 (lambda (e)
                   (eprintf "release asset verification FAILED: ~a\n" (exn-message e))
                   (exit 1))])
  (run-gate!))
