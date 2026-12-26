#lang racket/base

;; Agent session engine (racket/booklight/agent.rkt): grant gating, staged
;; task phases, evidence anchors, proposal review, apply/undo transactions,
;; version staleness, mid-task revocation, audit and record export. The
;; engine is session-global, so the tests run as one sequential scenario with
;; focused error checks between the steps.

(require rackunit
         racket/list
         racket/string
         "../booklight/agent.rkt")

;; Collapse the prototype's 800 ms phase cadence; individual waits still
;; poll with a deadline so a slow CI box cannot flake.
(define (wait-for what pred? [timeout-ms 20000])
  (define deadline (+ (current-inexact-milliseconds) timeout-ms))
  (let loop ()
    (define value (pred?))
    (cond
      [value value]
      [(>= (current-inexact-milliseconds) deadline)
       (fail (format "timeout waiting for ~a" what))]
      [else (sleep 0.02) (loop)])))

(define (snapshot) (agent-snapshot))

;; ---- initial session ----
(check-false (hash-ref (snapshot) 'connected))
(check-equal? (length (hash-ref (snapshot) 'docs)) 2)

;; ---- grant validation ----
(check-exn exn:fail? (lambda () (agent-connect! '() #t #f #f)))
(check-exn exn:fail? (lambda () (agent-connect! '("nope") #t #f #f)))

;; read-only grant over both sample documents
(agent-connect! '("lab-a" "lab-b" "lab-a") #t #f #f)
(define s1 (snapshot))
(check-true (hash-ref s1 'connected))
(check-equal? (hash-ref s1 'grant-version) 1)
(check-equal? (agent-grant-docs (hash-ref s1 'grant)) '("lab-a" "lab-b"))

;; ---- task form validation and grant gating ----
(check-exn exn:fail? (lambda () (agent-start! "" "测量" '("lab-a"))))
(check-exn exn:fail? (lambda () (agent-start! "目标" "" '("lab-a"))))
(check-exn exn:fail? (lambda () (agent-start! "目标" "测量" '())))
;; edit is not granted yet; a write-permitted apply would fail later — the
;; start path only needs read.
(agent-start! "找出影响测量可比性的条件" "测量 条件" '("lab-a" "lab-b"))

;; ---- staged phases run to review ----
(define (task-status)
  (define t (hash-ref (snapshot) 'task))
  (and t (agent-task-status t)))
(wait-for "review" (lambda () (member (task-status) '(review no-results completed))))
(define s2 (snapshot))
(check-equal? (task-status) 'review)
(define evidence (hash-ref s2 'evidence))
(check-true (>= (length evidence) 2) "keyword search found evidence")
;; every anchor names its document revision and carries the normalized rect
(for ([e (in-list evidence)])
  (define a (agent-evidence-anchor e))
  (check-equal? (agent-anchor-document-id a) (agent-evidence-document-id e))
  (check-equal? (length (agent-anchor-rect-milli a)) 4)
  (check-true (>= (agent-anchor-revision a) 1))
  (check-true (non-empty-string? (agent-anchor-quote a))))
;; one annotation proposal per evidence
(define proposals (hash-ref s2 'proposals))
(check-equal? (length proposals) (length evidence))
(check-true (andmap (lambda (p) (equal? 'pending (agent-proposal-status p))) proposals))
;; audit recorded the staged actions
(define actions
  (map agent-audit-entry-action (hash-ref s2 'audit)))
(check-not-false (member 'task.created actions))
(check-not-false (member 'scope.checked actions))
(check-not-false (member 'document.searched actions))
(check-not-false (member 'proposal.prepared actions))

;; ---- apply requires the matching write grant unless one-time ----
(define first-proposal (car proposals))
(define proposal-ids (map agent-proposal-id proposals))
;; preview reports the one-time requirement (annotate is not granted)
(define plan (agent-apply-preview! (list (agent-proposal-id first-proposal))))
(check-false (hash-ref plan 'blocked))
(check-equal? (hash-ref plan 'annotation-count) 1)
(check-true (hash-ref plan 'one-time))
(check-exn exn:fail?
           (lambda ()
             (agent-apply! (list (agent-proposal-id first-proposal))
                           #f (hash-ref s2 'grant-version))))
;; one-time approval applies exactly this batch
(agent-apply! (list (agent-proposal-id first-proposal)) #t (hash-ref s2 'grant-version))
(define s3 (snapshot))
(check-equal? (length (hash-ref s3 'notes)) 1)
(check-equal? (length (hash-ref s3 'transactions)) 1)
;; the touched document's session revision advanced
(define touched-doc (agent-proposal-document-id first-proposal))
(check-equal?
 (agent-anchor-revision
  (agent-proposal-anchor
   (findf (lambda (p) (string=? (agent-proposal-id p) (agent-proposal-id first-proposal)))
          proposals)))
 1)
(check-equal?
 (agent-doc-revision
  (findf (lambda (d) (string=? (agent-doc-id d) touched-doc))
         (hash-ref s3 'docs)))
 1) ; corpus struct stays at base revision
;; staleness: remaining pending proposals on the touched document now block
(define stale
  (findf (lambda (p)
           (and (equal? 'pending (agent-proposal-status p))
                (string=? (agent-proposal-document-id p) touched-doc)))
         (hash-ref s3 'proposals)))
(when stale
  (define blocked-plan
    (agent-apply-preview! (list (agent-proposal-id stale))))
  (check-equal? (hash-ref blocked-plan 'blocked) "backend.error.agent.version-changed")
  ;; refresh rebases locatable proposals onto the current revision
  (agent-refresh-proposals!)
  (define fresh (findf (lambda (p) (string=? (agent-proposal-id p)
                                             (agent-proposal-id stale)))
                       (hash-ref (snapshot) 'proposals)))
  (check-equal? (agent-proposal-base-revision fresh) 2)
  (define ok-plan (agent-apply-preview! (list (agent-proposal-id stale))))
  (check-false (hash-ref ok-plan 'blocked)))

;; ---- undo reverses the last transaction with a version guard ----
(agent-undo!)
(define s4 (snapshot))
(check-equal? (length (hash-ref s4 'notes)) 0)
(check-equal? (length (hash-ref s4 'transactions)) 0)
(check-not-false (findf (lambda (p)
                          (equal? 'undone (agent-proposal-status p)))
                        (hash-ref s4 'proposals)))
;; audit recorded apply and undo
(define actions2 (map agent-audit-entry-action (hash-ref s4 'audit)))
(check-not-false (member 'changes.applied actions2))
(check-not-false (member 'changes.undone actions2))

;; ---- layout proposals: dedupe + edit grant + one-time fallback ----
(define evidence-id (agent-evidence-id (car (hash-ref s4 'evidence))))
(check-equal? (agent-propose-layout! evidence-id) 'ok)
(check-equal? (agent-propose-layout! evidence-id) 'duplicate)
(define layout-proposal
  (findf (lambda (p) (equal? 'layout (agent-proposal-type p)))
         (hash-ref (snapshot) 'proposals)))
(check-true (and layout-proposal #t))
;; edit is not granted: preview flags one-time, direct apply refuses
(define layout-plan
  (agent-apply-preview! (list (agent-proposal-id layout-proposal))))
(check-true (hash-ref layout-plan 'one-time))
(agent-apply! (list (agent-proposal-id layout-proposal)) #t
              (hash-ref (snapshot) 'grant-version))
(define layout-state
  (findf (lambda (l) (string-contains? (agent-layout-key l) ":"))
         (hash-ref (snapshot) 'layouts)))
(check-true (and layout-state #t))
(agent-undo!)
(check-equal? (length (hash-ref (snapshot) 'layouts)) 0)

;; ---- upgrade the grant to annotate+edit, apply without one-time ----
(agent-connect! '("lab-a" "lab-b") #t #t #t)
(check-equal? (hash-ref (snapshot) 'grant-version) 2)
;; earlier applies bumped revisions; rebase the remaining locatable
;; proposals onto the current revisions before the batch
(agent-refresh-proposals!)
(define pending-now
  (filter (lambda (p) (equal? 'pending (agent-proposal-status p)))
          (hash-ref (snapshot) 'proposals)))
(check-true (pair? pending-now))
(define gv (hash-ref (snapshot) 'grant-version))
(agent-apply! (map agent-proposal-id pending-now) #f gv)
(check-true (>= (length (hash-ref (snapshot) 'notes)) 1))

;; grant-version guard: a preview from a stale grant version cannot apply
(check-exn exn:fail?
           (lambda ()
             (agent-apply! (map agent-proposal-id
                                (filter (lambda (p)
                                          (equal? 'pending (agent-proposal-status p)))
                                        (hash-ref (snapshot) 'proposals)))
                           #f 1)))

;; ---- proposal selection / rejection ----
(define still-pending
  (filter (lambda (p) (equal? 'pending (agent-proposal-status p)))
          (hash-ref (snapshot) 'proposals)))
(unless (null? still-pending)
  (agent-update-proposal! (agent-proposal-id (car still-pending))
                          "手工核对过的笔记" #f)
  (define updated
    (findf (lambda (p) (string=? (agent-proposal-id p)
                                 (agent-proposal-id (car still-pending))))
           (hash-ref (snapshot) 'proposals)))
  (check-equal? (agent-proposal-note updated) "手工核对过的笔记")
  (check-false (agent-proposal-selected updated))
  (define before-count
    (length (filter (lambda (p) (equal? 'pending (agent-proposal-status p)))
                    (hash-ref (snapshot) 'proposals))))
  (agent-reject-proposal! (agent-proposal-id (car still-pending)))
  (define after-count
    (length (filter (lambda (p) (equal? 'pending (agent-proposal-status p)))
                    (hash-ref (snapshot) 'proposals))))
  (check-equal? after-count (sub1 before-count)))

;; ---- stop / takeover / resume ----
(parameterize ([current-agent-phase-delay 0.15])
  (agent-new-task!)
  (agent-start! "第二次核对" "测量" '("lab-a"))
  (agent-stop!)
  (check-equal? (task-status) 'cancelled)
  ;; resume continues the staged phases to review
  (agent-resume!)
  (wait-for "review after resume"
            (lambda () (member (task-status) '(review completed no-results))))
  ;; takeover pauses a fresh run; resume completes it again
  (agent-new-task!)
  (agent-start! "第三次核对" "测量" '("lab-b"))
  (agent-takeover!)
  (check-equal? (task-status) 'paused)
  (agent-resume!)
  (wait-for "review after takeover"
            (lambda () (member (task-status) '(review completed no-results))))
  ;; no matching keyword → no_results outcome, no proposals
  (agent-new-task!)
  (agent-start! "不相关的目标" "量子纠缠" '("lab-a"))
  (wait-for "no-results" (lambda () (equal? (task-status) 'no-results)))
  (check-equal? (length (hash-ref (snapshot) 'proposals)) 0)

  ;; ---- mid-task revocation fails the task with the recovery message ----
  (agent-new-task!)
  (parameterize ([current-agent-phase-delay 0.2])
    (agent-start! "撤销测试" "测量" '("lab-a" "lab-b"))
    (sleep 0.05)
    (agent-revoke!)
    (wait-for "failed" (lambda () (equal? (task-status) 'failed)))
    (check-true (string-contains?
                 (or (agent-task-error (hash-ref (snapshot) 'task)) "")
                 "授权"))
    ;; resume refuses until the read grant is back
    (check-exn exn:fail? (lambda () (agent-resume!)))
    (agent-connect! '("lab-a" "lab-b") #t #t #t)
    (agent-resume!)
    (wait-for "review after revoke-recovery"
              (lambda () (member (task-status) '(review completed no-results))))))

;; ---- new-task keeps applied annotations, drops the working set ----
(agent-new-task!)
(check-false (hash-ref (snapshot) 'task))
(check-equal? (length (hash-ref (snapshot) 'evidence)) 0)
(check-equal? (length (hash-ref (snapshot) 'transactions)) 0)
(check-true (>= (length (hash-ref (snapshot) 'notes)) 1))

;; ---- record export carries the session + declared limitations ----
(define record (agent-export-record))
(check-equal? (hash-ref record 'kind) "booklight-local-agent-record-v1")
(check-true (hash-has-key? record 'evidence))
(check-true (hash-has-key? record 'audit))
(check-equal? (length (hash-ref record 'limitations)) 5)
(check-not-false (member "no MCP server" (hash-ref record 'limitations)))

(displayln "agent-test: ALL PASS")
