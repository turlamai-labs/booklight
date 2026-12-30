#lang racket/base

;; Trust-root contract for booklight. Every case fails closed: a manifest that is
;; not signed by the pinned key, with the pinned key id, over the exact
;; payload bytes, must never be accepted.
(module+ test
  (require rackunit
           racket/file
           json
           net/base64
           racket/port
           glaze/update
           glaze/signing)

  (define scratch (make-temporary-file "~a-update-test" 'directory))
  (dynamic-wind
   void
   (lambda ()
     (unless (openssl-available?)
       (printf "openssl 3 not available; skipping signature cases\n"))
     (define-values (private public)
       (if (openssl-available?)
           (signing-keygen #:private-key (build-path scratch "private.pem")
                           #:public-key (build-path scratch "public.pem"))
           (values #f #f)))
     (define foreign
       (and private
            (call-with-values (lambda () (signing-keygen #:private-key (build-path scratch "foreign.pem")
                            #:public-key (build-path scratch "foreign-public.pem"))) (lambda (private-public _public) private-public))))
     (define manifest
       (update-manifest "booklight" "9.9.9" 1 'stable "2026-01-01T00:00:00Z" "0.0.0" #f #t 100 '()))
     (define (signed key)
       (define payload (update-manifest->payload-bytes manifest))
       (define signature (sign-bytes payload #:private-key key))
       (string->bytes/utf-8
        (jsexpr->string
         (hasheq 'schema 1
                 'payload (bytes->string/utf-8 (base64-encode payload #""))
                 'signature (hasheq 'algorithm "ed25519" 'key_id "booklight" 'value signature)))))
     (define (verify bytes public-key #:key-id [key-id "booklight"])
       (call-with-input-bytes bytes
         (lambda (in) (verify-signed-update-manifest in public-key #:key-id key-id))))
     (when private
       (define good (signed private))
       (check-equal? (update-manifest-version (verify good public)) "9.9.9")
       ;; Another key id is rejected even though the signature is valid.
       (check-exn #rx"unexpected key" (lambda () (verify good public #:key-id "other")))
       ;; A foreign key is rejected.
       (check-exn #rx"verification failed" (lambda () (verify (signed foreign) public)))
       ;; One altered payload byte breaks the signature.
       (define wrapper (call-with-input-bytes good read-json))
       (define payload (hash-ref wrapper 'payload))
       (define tampered-payload
         (string-append (if (string=? (substring payload 0 1) "A") "B" "A")
                        (substring payload 1)))
       (define tampered
         (string->bytes/utf-8
          (jsexpr->string (hash-set wrapper 'payload tampered-payload))))
       (check-exn #rx"verification failed" (lambda () (verify tampered public)))))
   (lambda () (delete-directory/files scratch))))