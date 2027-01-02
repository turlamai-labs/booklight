#lang racket/base

;; Secure-store seam: in-memory and owner-only file backends, secret deletion,
;; and the redaction helper that keeps provider errors out of support logs.

(require rackunit
         racket/port
         racket/system
         racket/file
         racket/path
         "../booklight/secure-store.rkt"
         "../booklight/llm.rkt")

(define service "site.jrtx.booklight")
(define account "api-key")

(test-case "memory secure store round-trips and removes"
  (define store (make-memory-secure-store))
  (check-true (secure-store-available? store))
  (check-false (secure-store-read store service account))
  (secure-store-write store service account #"sk-memory")
  (check-equal? (secure-store-read store service account) #"sk-memory")
  (secure-store-delete store service account)
  (check-false (secure-store-read store service account)))

(test-case "file secure store is owner-only on Unix"
  (define dir (make-temporary-file "booklight-secret-~a" 'directory))
  (dynamic-wind
   void
   (lambda ()
     (define path (build-path dir "api-key"))
     (define store (make-file-secure-store path))
     (secure-store-write store service account #"sk-file")
     (check-true (file-exists? path))
     (check-equal? (secure-store-read store service account) #"sk-file")
     (when (eq? (system-type) 'unix)
       (check-equal? (file-or-directory-permissions path 'bits) #o600))
     (secure-store-delete store service account)
     (check-false (file-exists? path)))
   (lambda () (delete-directory/files dir))))

(test-case "provider error redaction removes the credential"
  (check-equal? (redact-secret "bad key sk-live-123" "sk-live-123")
                "bad key [redacted]")
  (check-equal? (redact-secret "Authorization: Bearer sk-live-123" "sk-live-123")
                "Authorization: Bearer [redacted]")
  (check-equal? (redact-secret "no secret here" "") "no secret here")
  (check-equal? (redact-secret "no secret here" "sk-missing") "no secret here"))

;; On macOS the platform store shells out to security(1). Use a fake executable
;; on PATH to prove the password reaches it on stdin and never in argv, without
;; touching a real login keychain.
(when (eq? (system-type) 'macosx)
  (test-case "macOS Keychain password uses stdin, never argv"
    (define root (make-temporary-file "booklight-keychain-test-~a" 'directory))
    (define script (build-path root "security"))
    (define store-file (build-path root "item"))
    (define old-path (getenv "PATH"))
    (dynamic-wind
     void
     (lambda ()
       (call-with-output-file script
         (lambda (out)
           (display "#!/bin/sh\n" out)
           (display "cmd=\"$1\"\n" out)
           (display "case \"$cmd\" in\n" out)
           (display "  add-generic-password)\n" out)
           (display "    for arg in \"$@\"; do\n" out)
           (display "      case \"$arg\" in sk-*) exit 9;; esac\n" out)
           (display "    done\n" out)
           (display "    IFS= read -r one\n" out)
           (display "    IFS= read -r two\n" out)
           (display "    [ \"$one\" = \"$two\" ] || exit 3\n" out)
           (display "    printf '%s' \"$one\" > \"$BOOKLIGHT_FAKE_STORE\"\n" out)
           (display "    ;;\n" out)
           (display "  find-generic-password)\n" out)
           (display "    [ -f \"$BOOKLIGHT_FAKE_STORE\" ] || exit 44\n" out)
           (display "    cat \"$BOOKLIGHT_FAKE_STORE\"\n" out)
           (display "    ;;\n" out)
           (display "  delete-generic-password)\n" out)
           (display "    rm -f \"$BOOKLIGHT_FAKE_STORE\"\n" out)
           (display "    ;;\n" out)
           (display "  *) exit 2;;\n" out)
           (display "esac\n" out))
         #:exists 'truncate/replace)
       (file-or-directory-permissions script #o755)
       (putenv "PATH" (string-append (path->string root) ":" old-path))
       (putenv "BOOKLIGHT_FAKE_STORE" (path->string store-file))
       (define store (make-platform-secure-store root))
       (secure-store-write store "site.jrtx.booklight.test" "api-key"
                           #"sk-stdin-secret")
       (check-equal? (secure-store-read store "site.jrtx.booklight.test" "api-key")
                     #"sk-stdin-secret")
       (secure-store-delete store "site.jrtx.booklight.test" "api-key")
       (check-false (secure-store-read store "site.jrtx.booklight.test" "api-key")))
     (lambda ()
       (putenv "PATH" old-path)
       (delete-directory/files root)))))

;; Use isolated temporary profile namespaces and synthetic keys only.
(when (eq? (system-type) 'windows)
  (test-case "Windows migration verifies credentials and prevents resurrection"
    (define root (make-temporary-file "booklight-wincred-~a" 'directory))
    (define profile-a (build-path root "a"))
    (define profile-b (build-path root "b"))
    (make-directory* profile-a)
    (make-directory* profile-b)
    (define legacy (build-path profile-a "api-key"))
    (define marker (build-path profile-a "wincred-migrated-v1"))
    (define a (make-platform-secure-store profile-a))
    (define b (make-platform-secure-store profile-b))
    (dynamic-wind
     void
     (lambda ()
       (call-with-output-file legacy (lambda (out) (write-bytes #"synthetic-legacy" out)))
       (check-eq? (secure-store-backend-name a) 'wincred)
       (check-false (secure-store-read a "other-service" account))
       (check-true (file-exists? legacy))
       (check-equal? (secure-store-read a service account) #"synthetic-legacy")
       (check-true (file-exists? marker))
       (check-false (file-exists? legacy))
       (check-false (secure-store-read b service account))
       (define reopened (make-platform-secure-store profile-a))
       (check-equal? (secure-store-read reopened service account) #"synthetic-legacy")
       (check-exn exn:fail?
                  (lambda () (secure-store-write reopened service account (make-bytes 2561))))
       (check-equal? (secure-store-read reopened service account) #"synthetic-legacy")
       (check-false (file-exists? legacy))
       (secure-store-delete reopened service account)
       (call-with-output-file legacy (lambda (out) (write-bytes #"stale-legacy" out)))
       (check-false (secure-store-read (make-platform-secure-store profile-a) service account)))
     (lambda ()
       (secure-store-delete a service account)
       (secure-store-delete b service account)
       (delete-directory/files root)))))

(when (eq? (system-type) 'windows)
  (test-case "Windows migrates a real CurrentUser DPAPI blob"
    (define root (make-temporary-file "booklight-dpapi-~a" 'directory))
    (define legacy (build-path root "api-key.dpapi"))
    (define store (make-platform-secure-store root))
    (define powershell (find-executable-path "powershell.exe"))
    (dynamic-wind
     void
     (lambda ()
       (unless powershell (error 'test "PowerShell required for legacy fixture"))
       (define-values (proc stdout stdin stderr)
         (subprocess #f #f #f powershell "-NoProfile" "-NonInteractive" "-Command"
                     (string-append
                      "Add-Type -AssemblyName System.Security;"
                      "$b=[Text.Encoding]::UTF8.GetBytes('synthetic-dpapi-key');"
                      "$p=[Security.Cryptography.ProtectedData]::Protect($b,$null,'CurrentUser');"
                      "[Convert]::ToBase64String($p)")))
       (close-output-port stdin)
       (define blob (port->bytes stdout))
       (define diagnostic (port->bytes stderr))
       (close-input-port stdout)
       (close-input-port stderr)
       (subprocess-wait proc)
       (check-equal? (subprocess-status proc) 0)
       (check-true (positive? (bytes-length blob)))
       (call-with-output-file legacy (lambda (out) (write-bytes blob out)))
       (check-equal? (secure-store-read store service account) #"synthetic-dpapi-key")
       (check-false (file-exists? legacy))
       (check-equal? (secure-store-read (make-platform-secure-store root) service account)
                     #"synthetic-dpapi-key"))
     (lambda ()
       (secure-store-delete store service account)
       (delete-directory/files root)))))
