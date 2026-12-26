#lang racket/base
;; Migration coordinator independent of the native backend. Only the known
;; legacy identity may consume the single-slot legacy credential.
(require racket/file)
(provide make-migrating-store)
(define (make-migrating-store read-new write-new delete-new read-old retire-old
                              completed? mark-completed! legacy-identity?)
  (define lock (make-semaphore 1))
  (define (verified-write service account secret)
    (write-new service account secret)
    (unless (equal? (read-new service account) secret)
      (error 'credential-store "Credential read-back verification failed")))
  (define (finish service account)
    (when (legacy-identity? service account)
      (mark-completed!)
      (retire-old)))
  (define (read service account)
    (call-with-semaphore lock
      (lambda ()
        (define current (read-new service account))
        (cond
          [current current]
          [(or (not (legacy-identity? service account)) (completed?)) #f]
          [else
           (define old (read-old))
           (when old
             (verified-write service account old)
             (finish service account))
           old]))))
  (define (write service account secret)
    (call-with-semaphore lock
      (lambda ()
        (verified-write service account secret)
        (finish service account))))
  (define (delete service account)
    (call-with-semaphore lock
      (lambda ()
        ;; Retire legacy sources before removing the current credential.
        ;; Failure leaves the current credential intact.
        (finish service account)
        (delete-new service account)
        (when (read-new service account)
          (error 'credential-store "Credential deletion verification failed")))))
  (values read write delete))
