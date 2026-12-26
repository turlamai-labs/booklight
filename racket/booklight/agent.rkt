#lang racket/base

;; Session-scoped agent task engine (AGENT-INTERFACE.md §12 scope): the local
;; demo agent over two authored sample documents. Human and agent share the
;; same corpus view: tasks run staged phases on a backend thread, every result
;; carries an anchor (document revision, page, normalized rect, exact quote),
;; modifications only exist as proposals until the user reviews them, and
;; every applied batch is a reversible transaction with version checks.
;;
;; Honest boundaries (declared, not hidden): no MCP/CLI transport, no OCR,
;; no external send, and the corpus is authored sample text — not extracted
;; from real PDFs. State is session-scoped by contract: refresh loses it, so
;; the UI offers the JSON record export instead of implying persistence.
;;
;; Revision model: the corpus structs stay immutable; every document's live
;; revision is its corpus revision plus the session bump count recorded in
;; the state (applies bump, undo un-bumps). Anchors and proposals carry the
;; effective revision they were made against, so staleness checks compare
;; one number per document.
;;
;; Error messages cross as localized strings (backend.error.agent.* keys via
;; tr); stable outcome codes (return symbols like 'duplicate) stay internal
;; to the engine/UI boundary.

(require racket/list
         racket/string
         "i18n.rkt")

(provide (struct-out agent-doc)
         (struct-out agent-block)
         (struct-out agent-anchor)
         (struct-out agent-evidence)
         (struct-out agent-proposal)
         (struct-out agent-page-note)
         (struct-out agent-layout)
         (struct-out agent-transaction)
         (struct-out agent-audit-entry)
         (struct-out agent-task)
         (struct-out agent-grant)
         current-agent-phase-delay
         agent-snapshot
         agent-connect!
         agent-revoke!
         agent-start!
         agent-stop!
         agent-takeover!
         agent-resume!
         agent-new-task!
         agent-update-proposal!
         agent-propose-layout!
         agent-reject-proposal!
         agent-reject-selected!
         agent-apply-preview!
         agent-apply!
         agent-undo!
         agent-refresh-proposals!
         agent-export-record)

;; ---- records ----

;; Sample-corpus documents; rect-milli is [x y w h] in normalized CropBox
;; milli-units (top-left origin).
(struct agent-doc (id name pages revision blocks) #:transparent)
(struct agent-block (page title text rect-milli) #:transparent)

;; page-index is 0-based (§4); page-label is the display label.
(struct agent-anchor (document-id revision page-index page-label rect-milli quote) #:transparent)
(struct agent-evidence (id document-id anchor) #:transparent)
;; before/after are layout directions ("portrait"/"landscape") for layout
;; proposals; #f for annotation proposals.
(struct agent-proposal (id type document-id base-revision anchor note before after selected status) #:transparent)
(struct agent-page-note (document-id page note) #:transparent)
(struct agent-layout (key value) #:transparent)
(struct agent-transaction (id proposal-ids documents after-revisions) #:transparent)
(struct agent-audit-entry (id at-ms task-id action message) #:transparent)
(struct agent-task (id objective keywords docs status phase cursor error) #:transparent)
(struct agent-grant (docs read annotate edit) #:transparent)

;; ---- session state ----
;; One state hash under a semaphore. Every mutation (including the task
;; thread's phase ticks) claims the lock, so a revoke racing a search tick
;; still produces exactly one terminal task state. A single update-state!
;; call per action keeps every intermediate observation consistent.

(define agent-lock (make-semaphore 1))
(define state-box
  (box (hasheq 'connected #f
               'grant (agent-grant '() #f #f #f)
               'grant-version 0
               ;; equal?-based: doc-id strings arrive as distinct literal
               ;; objects (task args vs corpus), so eq?-hashing would miss
               'revisions (hash)
               'task #f
               'evidence '()
               'proposals '()
               'notes '()
               'layouts '()
               'transactions '()
               'audit '()
               'epoch 0)))

(define (locked thunk)
  (call-with-semaphore agent-lock thunk))

(define (current-state) (unbox state-box))

;; update! mutates under the caller's lock and returns the fresh snapshot —
;; the mutators' return value at the RPC boundary. Internal callers (task
;; phase ticks, audit chains) ignore it. Every caller is inside `locked`.
(define (update! f)
  (set-box! state-box (f (current-state)))
  (agent-snapshot))

;; Phase cadence of the prototype (800 ms per stage); tests collapse it.
(define current-agent-phase-delay (make-parameter 0.8))

(define (next-id prefix)
  (format "~a-~a-~a" prefix (current-seconds) (random 1000000)))

(define (now-ms)
  (inexact->exact (round (current-inexact-milliseconds))))

;; audit!: pure state -> state, always applied inside the action's update!.
(define (audit! state task-id action message)
  (hash-update state 'audit
               (lambda (entries)
                 (append entries
                         (list (agent-audit-entry (next-id "event") (now-ms)
                                                  (or task-id "") action message))))))

(define (doc-by-id id)
  (findf (lambda (d) (string=? (agent-doc-id d) id)) agent-corpus))

(define (corpus-revision id)
  (agent-doc-revision (doc-by-id id)))

;; The one live revision of a document: corpus base + session bumps.
(define (effective-revision state id)
  (+ (corpus-revision id) (hash-ref (hash-ref state 'revisions) id 0)))

(define (block-for doc page)
  (findf (lambda (b) (= (agent-block-page b) page)) (agent-doc-blocks doc)))

(define (make-anchor state doc block)
  (agent-anchor (agent-doc-id doc)
                (effective-revision state (agent-doc-id doc))
                (sub1 (agent-block-page block))
                (number->string (agent-block-page block))
                (agent-block-rect-milli block)
                (agent-block-text block)))

(define (can-read? state doc-id)
  (and (hash-ref state 'connected)
       (agent-grant-read (hash-ref state 'grant))
       (member doc-id (agent-grant-docs (hash-ref state 'grant))) #t))

(define (write-permitted? state p)
  (define grant (hash-ref state 'grant))
  (and (hash-ref state 'connected)
       (member (agent-proposal-document-id p) (agent-grant-docs grant)) #t
       (if (equal? 'annotation (agent-proposal-type p))
           (agent-grant-annotate grant)
           (agent-grant-edit grant))))

(define (agent-error message-key)
  ;; a bare exn:fail keeps the localized message intact across the RPC
  ;; boundary (no "agent:" symbol prefix in user-visible errors)
  (raise (exn:fail (tr message-key "agent error") (current-continuation-marks))))

;; ---- corpus: two authored PDF-layout samples (AGENT-INTERFACE.md §12) ----
;; Rects are [x y w h] in milli-units of the normalized CropBox
;; (top-left origin, 0..1000) — the demo counterpart of §4's normalized
;; anchor geometry. Authored placement, not measured extraction.

(define (corpus-block page title text)
  (agent-block page title text '(120 280 760 180)))

(define agent-corpus
  (list
   (agent-doc
    "lab-a" "光学实验记录" 3 1
    (list
     (corpus-block 1 "实验目标与记录范围"
                   "为了比较不同时间的测量结果，需要同时记录光路、采样方式与环境条件。实验记录应让另一个读者能够理解测量发生的背景。")
     (corpus-block 2 "测量条件"
                   "测量条件包括环境温度、振动状态、采样率和采样窗口。只有这些条件保持一致，测量结果才具有直接可比性。")
     (corpus-block 3 "原始记录与复核"
                   "分析测量差异前，应保留原始数据与处理步骤。发现异常时，先复核环境条件与设备配置，再判断观测差异的来源。")))
   (agent-doc
    "lab-b" "复测与误差核对" 3 1
    (list
     (corpus-block 1 "复测的前提"
                   "复测并非简单重复一次读数。开始复测之前，应核对仪器设置、参考光路和样品位置，并说明与首次测量相比有哪些变化。")
     (corpus-block 2 "跨次测量的可比性"
                   "环境条件的变化可能影响测量的可比性。比较两组结果时，应将温度、振动与采样设置作为共同的核对项目。")
     (corpus-block 3 "结论的边界"
                   "记录可以支持条件范围内的结论，但不应把未经核对的变化直接归结为单一原因。对存在疑问的证据，应标记并保留原文出处。")))))

;; ---- snapshot ----

(define (agent-snapshot)
  (define state (current-state))
  (hasheq 'connected (hash-ref state 'connected)
          'grant (hash-ref state 'grant)
          'grant-version (hash-ref state 'grant-version)
          'docs agent-corpus
          'task (hash-ref state 'task)
          'evidence (hash-ref state 'evidence)
          'proposals (hash-ref state 'proposals)
          'notes (hash-ref state 'notes)
          'layouts (hash-ref state 'layouts)
          'transactions (hash-ref state 'transactions)
          'audit (hash-ref state 'audit)))

;; ---- grant lifecycle ----

(define (agent-connect! doc-ids read annotate edit)
  (define ids (remove-duplicates doc-ids))
  (when (null? ids) (agent-error "backend.error.agent.grant-empty"))
  (for ([id (in-list ids)])
    (unless (doc-by-id id) (agent-error "backend.error.agent.unknown-doc")))
  (locked
   (lambda ()
     (update!
      (lambda (state)
        (audit!
         ((compose
           (lambda (s) (hash-set s 'connected #t))
           (lambda (s) (hash-set s 'grant (agent-grant ids read annotate edit)))
           (lambda (s) (hash-set s 'grant-version (add1 (hash-ref s 'grant-version)))))
          state)
         #f 'grant.updated "user updated the session grant"))))))

(define (agent-revoke!)
  (locked
   (lambda ()
     (update!
      (lambda (state)
        (define task (hash-ref state 'task))
        (define running? (and task (equal? 'running (agent-task-status task))))
        (define msg (tr "backend.error.agent.grant-revoked-mid-task"
                        "read grant revoked"))
        (define base
          ((compose
            (lambda (s) (hash-set s 'connected #f))
            (lambda (s) (hash-set s 'grant-version (add1 (hash-ref s 'grant-version))))
            (lambda (s) (hash-set s 'epoch (add1 (hash-ref s 'epoch)))))
           state))
        (if running?
            (audit!
             (hash-set base 'task
                       (struct-copy agent-task task [status 'failed] [error msg]))
             (agent-task-id task) 'task.failed msg)
            (audit! base #f 'grant.revoked "user revoked the session grant")))))))

;; ---- task lifecycle ----

(define (agent-start! objective keywords doc-ids)
  (define obj (string-trim objective))
  (define kws (string-trim keywords))
  (define ids (remove-duplicates doc-ids))
  (when (or (string=? obj "") (string=? kws "") (null? ids))
    (agent-error "backend.error.agent.form-incomplete"))
  (locked
   (lambda ()
     (define state (current-state))
     (for ([id (in-list ids)])
       (unless (can-read? state id)
         (agent-error "backend.error.agent.not-authorized")))
     (define task (agent-task (next-id "task") obj kws ids 'running 0 0 #f))
     (define new-epoch (add1 (hash-ref state 'epoch)))
     (update!
      (lambda (s)
        ((compose
          (lambda (s) (hash-set s 'task task))
          (lambda (s) (hash-set s 'evidence '()))
          (lambda (s) (hash-set s 'proposals '()))
          (lambda (s) (hash-set s 'transactions '()))
          (lambda (s) (hash-set s 'epoch new-epoch))
          (lambda (s) (audit! s (agent-task-id task) 'task.created
                              "local task created; no external calls")))
         s)))
     ;; Spawn outside the state mutation but still under the lock: the loop
     ;; sleeps one phase before its first locked tick, so it cannot deadlock
     ;; against us.
     (spawn-task-loop! new-epoch task)
     (agent-snapshot))))

(define (agent-stop!)
  (locked
   (lambda ()
     (define task (hash-ref (current-state) 'task))
     (when (and task (equal? 'running (agent-task-status task)))
       (update!
        (lambda (s)
          (audit!
           ((compose
             (lambda (s) (hash-set s 'epoch (add1 (hash-ref s 'epoch))))
             (lambda (s)
               (hash-set s 'task (struct-copy agent-task (hash-ref s 'task)
                                             [status 'cancelled]))))
            s)
           (agent-task-id task) 'task.cancelled
           (tr "backend.agent.stopped" "task stopped; evidence kept")))))
     (agent-snapshot))))

(define (agent-takeover!)
  (locked
   (lambda ()
     (define task (hash-ref (current-state) 'task))
     (when (and task (equal? 'running (agent-task-status task)))
       (update!
        (lambda (s)
          (audit!
           ((compose
             (lambda (s) (hash-set s 'epoch (add1 (hash-ref s 'epoch))))
             (lambda (s)
               (hash-set s 'task (struct-copy agent-task (hash-ref s 'task)
                                             [status 'paused]))))
            s)
           (agent-task-id task) 'task.paused
           (tr "backend.agent.taken-over"
               "user took over; automatic steps paused")))))
     (agent-snapshot))))

(define (agent-resume!)
  (define spawn-epoch
    (locked
     (lambda ()
       (define state (current-state))
       (define task (hash-ref state 'task))
       (unless task (agent-error "backend.error.agent.no-task"))
       (unless (member (agent-task-status task) '(paused cancelled failed))
         (agent-error "backend.error.agent.not-resumable"))
       (for ([id (in-list (agent-task-docs task))])
         (unless (can-read? state id)
           (agent-error "backend.error.agent.not-authorized")))
       (define resumed
         (struct-copy agent-task task
                      [status (if (>= (agent-task-phase task) 4) 'review 'running)]
                      [error #f]))
       (define new-epoch (add1 (hash-ref state 'epoch)))
       (update!
        (lambda (s)
          (audit! (hash-set (hash-set s 'task resumed) 'epoch new-epoch)
                  (agent-task-id task) 'task.resumed
                  "task resumed after user review")))
       (and (equal? 'running (agent-task-status resumed)) new-epoch))))
  (when spawn-epoch
    (locked
     (lambda ()
       (spawn-task-loop! spawn-epoch (hash-ref (current-state) 'task)))))
  (agent-snapshot))

(define (agent-new-task!)
  (locked
   (lambda ()
     ;; Applied annotations, layouts and the audit trail survive; the working
     ;; set (task, evidence, proposals, transactions) resets (§12 semantics).
     (update!
      (lambda (s)
        ((compose
          (lambda (s) (hash-set s 'task #f))
          (lambda (s) (hash-set s 'evidence '()))
          (lambda (s) (hash-set s 'proposals '()))
          (lambda (s) (hash-set s 'transactions '()))
          (lambda (s) (hash-set s 'epoch (add1 (hash-ref s 'epoch))))
          (lambda (s) (audit! s #f 'task.new "previous record stays exportable")))
         s))))))

;; ---- phase thread ----
;; Captures the epoch at spawn; every tick re-checks it, so stop/takeover/
;; revoke/new-task (all bump the epoch) retire the thread without waiting.

(define (spawn-task-loop! epoch task)
  (thread
   (lambda ()
     (let loop ()
       (sleep (current-agent-phase-delay))
       (define proceed?
         (locked
          (lambda ()
            (define state (current-state))
            (define t (hash-ref state 'task))
            (cond
              [(or (not (hash-ref state 'connected))
                   (not (equal? epoch (hash-ref state 'epoch)))
                   (not t)
                   (not (equal? (agent-task-id t) (agent-task-id task)))
                   (not (equal? 'running (agent-task-status task))))
               #f]
              ;; A revoked/shrunk read grant fails the task on its next tick
              ;; (the prototype's mid-task revocation path).
              [(not (andmap (lambda (id) (can-read? state id))
                            (agent-task-docs t)))
               (define msg (tr "backend.error.agent.grant-revoked-mid-task"
                               "read grant revoked"))
               (update!
                (lambda (s)
                  (audit!
                   (hash-set s 'task (struct-copy agent-task (hash-ref s 'task)
                                                 [status 'failed] [error msg]))
                   (agent-task-id t) 'task.failed msg)))
               #f]
              [else
               (advance-phase! t)
               (equal? 'running
                       (agent-task-status (hash-ref (current-state) 'task)))]))))
       (when proceed? (loop))))))

;; Caller holds the lock and re-validated the task.
(define (advance-phase! t)
  (case (agent-task-phase t)
    [(0) (update!
          (lambda (s)
            (audit! (hash-set s 'task (struct-copy agent-task (hash-ref s 'task)
                                                  [phase 1]))
                    (agent-task-id t) 'scope.checked
                    (format "checked read access to ~a documents"
                            (length (agent-task-docs t))))))]
    [(1) (search-next-document! t)]
    [(2) (update!
          (lambda (s)
            (define ev (hash-ref s 'evidence))
            (audit! (hash-set s 'task (struct-copy agent-task (hash-ref s 'task)
                                                  [phase 3]))
                    (agent-task-id t) 'evidence.resolved
                    (format "checked ~a evidence anchor(s) against the current revisions"
                            (length ev)))))]
    [(3) (prepare-proposals! t)]))

(define (search-next-document! t)
  (define cursor (agent-task-cursor t))
  (define doc-id (list-ref (agent-task-docs t) cursor))
  (define doc (doc-by-id doc-id))
  (define terms
    (filter (lambda (s) (not (string=? s "")))
            (string-split (string-downcase (agent-task-keywords t)))))
  (define hits
    (filter
     (lambda (b)
       (and (ormap (lambda (term)
                     (string-contains? (string-downcase (agent-block-text b)) term))
                   terms)
            ;; one evidence per document page (prototype dedupe rule)
            (not (findf (lambda (e)
                          (and (string=? (agent-evidence-document-id e) doc-id)
                               (= (agent-anchor-page-index (agent-evidence-anchor e))
                                  (sub1 (agent-block-page b)))))
                        (hash-ref (current-state) 'evidence)))))
     (agent-doc-blocks doc)))
  (update!
   (lambda (s)
     (define new-evidence
       (append (hash-ref s 'evidence)
               (for/list ([b (in-list hits)])
                 (agent-evidence (next-id "evidence") doc-id (make-anchor s doc b)))))
     (define next-cursor (add1 cursor))
     (define done? (>= next-cursor (length (agent-task-docs t))))
     (define next-task
       (struct-copy agent-task (hash-ref s 'task)
                    [cursor next-cursor]
                    [phase (if done? 2 1)]))
     (audit! (hash-set (hash-set s 'evidence new-evidence) 'task next-task)
             (agent-task-id t) 'document.searched
             (format "searched 《~a》; kept quotes and pages" (agent-doc-name doc))))))

(define (prepare-proposals! t)
  (update!
   (lambda (s)
     (define ev (hash-ref s 'evidence))
     (define existing (hash-ref s 'proposals))
     ;; One annotation proposal per evidence: match by document + page (the
     ;; anchor's stable coordinates), not by evidence id.
     (define additions
       (for/list ([e (in-list ev)]
                  #:unless (findf
                            (lambda (p)
                              (and (equal? 'annotation (agent-proposal-type p))
                                   (string=? (agent-proposal-document-id p)
                                             (agent-evidence-document-id e))
                                   (= (agent-anchor-page-index
                                       (agent-proposal-anchor p))
                                      (agent-anchor-page-index
                                       (agent-evidence-anchor e)))))
                            existing))
         (agent-proposal (next-id "proposal") 'annotation
                         (agent-evidence-document-id e)
                         (agent-anchor-revision (agent-evidence-anchor e))
                         (agent-evidence-anchor e)
                         (tr "backend.agent.draft-note"
                             "待核对：这段原文说明了测量比较需要关注的条件。")
                         #f #f #t 'pending)))
     (define next-status (if (null? ev) 'no-results 'review))
     (define msg
       (if (null? ev)
           (tr "backend.agent.no-matches" "no matching evidence; proposals skipped")
           (tr "backend.agent.proposals-ready" "proposals prepared; awaiting review")))
     (audit! (hash-set (hash-set s 'proposals (append existing additions))
                       'task (struct-copy agent-task (hash-ref s 'task)
                                          [phase 4] [status next-status]))
             (agent-task-id t) 'proposal.prepared msg))))

;; ---- proposal review ----

(define (agent-update-proposal! id note selected)
  (locked
   (lambda ()
     (update!
      (lambda (s)
        (hash-update s 'proposals
                     (lambda (ps)
                       (for/list ([p (in-list ps)])
                         (if (and (string=? (agent-proposal-id p) id)
                                  (equal? 'pending (agent-proposal-status p)))
                             (struct-copy agent-proposal p
                                          [note note] [selected selected])
                             p)))))))))

(define (layout-of state doc-id page)
  (define key (format "~a:~a" doc-id page))
  (define entry (findf (lambda (l) (string=? (agent-layout-key l) key))
                       (hash-ref state 'layouts)))
  (if entry (agent-layout-value entry) "portrait"))

(define (agent-propose-layout! evidence-id)
  (locked
   (lambda ()
     (define state (current-state))
     (define e (findf (lambda (e) (string=? (agent-evidence-id e) evidence-id))
                      (hash-ref state 'evidence)))
     (unless e (agent-error "backend.error.agent.no-evidence"))
     (define doc-id (agent-evidence-document-id e))
     (define page (add1 (agent-anchor-page-index (agent-evidence-anchor e))))
     (define dup?
       (findf (lambda (p)
                (and (equal? 'layout (agent-proposal-type p))
                     (equal? 'pending (agent-proposal-status p))
                     (string=? (agent-proposal-document-id p) doc-id)
                     (= (agent-anchor-page-index (agent-proposal-anchor p))
                        (sub1 page))))
              (hash-ref state 'proposals)))
     (if dup?
         'duplicate
         (let ()
           (define before (layout-of state doc-id page))
           (update!
            (lambda (s)
              ((compose
                (lambda (s)
                  (hash-update s 'proposals
                               (lambda (ps)
                                 (append ps
                                         (list (agent-proposal
                                                (next-id "proposal") 'layout
                                                doc-id
                                                (effective-revision s doc-id)
                                                (struct-copy agent-anchor
                                                             (agent-evidence-anchor e)
                                                             [revision
                                                              (effective-revision s doc-id)])
                                                "" before
                                                (if (string=? before "landscape")
                                                    "portrait" "landscape")
                                                #t 'pending))))))
                (lambda (s)
                  (define t (hash-ref s 'task))
                  (if (and t (equal? 'completed (agent-task-status t)))
                      (hash-set s 'task (struct-copy agent-task t [status 'review]))
                      s))
                (lambda (s)
                  (audit! s (agent-task-id (hash-ref s 'task #f)) 'layout.proposed
                          "user requested a page-direction proposal")))
               s)))
           'ok)))))

(define (agent-reject-proposal! id)
  (locked
   (lambda ()
     (update!
      (lambda (s)
        (define ps
          (for/list ([p (in-list (hash-ref s 'proposals))])
            (if (and (string=? (agent-proposal-id p) id)
                     (equal? 'pending (agent-proposal-status p)))
                (struct-copy agent-proposal p [status 'rejected] [selected #f])
                p)))
        (audit! (complete-if-no-pending (hash-set s 'proposals ps))
                (agent-task-id (hash-ref s 'task #f)) 'proposal.rejected
                "user rejected a proposal"))))))

(define (agent-reject-selected!)
  (locked
   (lambda ()
     (update!
      (lambda (s)
        (define ps
          (for/list ([p (in-list (hash-ref s 'proposals))])
            (if (and (equal? 'pending (agent-proposal-status p))
                     (agent-proposal-selected p))
                (struct-copy agent-proposal p [status 'rejected] [selected #f])
                p)))
        (audit! (complete-if-no-pending (hash-set s 'proposals ps))
                (agent-task-id (hash-ref s 'task #f)) 'proposal.rejected
                "user rejected the selected proposals"))))))

;; A review task with no pending proposals left is completed (prototype rule).
(define (complete-if-no-pending s)
  (define t (hash-ref s 'task))
  (if (and t
           (member (agent-task-status t) '(running review))
           (not (findf (lambda (p) (equal? 'pending (agent-proposal-status p)))
                       (hash-ref s 'proposals))))
      (hash-set s 'task (struct-copy agent-task t [status 'completed]))
      s))

;; ---- apply / undo ----

;; §4 staleness check: revision drift or a changed quote both block the
;; batch; the UI offers refresh instead of guessing.
(define (proposal-problem state p)
  (define doc (doc-by-id (agent-proposal-document-id p)))
  (cond
    [(not doc) "backend.error.agent.doc-unavailable"]
    [(not (= (effective-revision state (agent-doc-id doc))
             (agent-proposal-base-revision p)))
     "backend.error.agent.version-changed"]
    [else
     (define b (block-for doc (add1 (agent-anchor-page-index (agent-proposal-anchor p)))))
     (if (and b (string=? (agent-block-text b)
                          (agent-anchor-quote (agent-proposal-anchor p))))
         #f
         "backend.error.agent.quote-changed")]))

(define (pending-chosen state ids)
  (for/list ([id (in-list ids)])
    (define p (findf (lambda (p) (string=? (agent-proposal-id p) id))
                     (hash-ref state 'proposals)))
    (unless p (agent-error "backend.error.agent.no-proposal"))
    (unless (equal? 'pending (agent-proposal-status p))
      (agent-error "backend.error.agent.not-pending"))
    p))

(define (agent-apply-preview! ids)
  (locked
   (lambda ()
     (define state (current-state))
     (define chosen (pending-chosen state ids))
     (define blocked
       (let find ([ps chosen])
         (cond
           [(null? ps) #f]
           [(proposal-problem state (car ps))]
           [else (find (cdr ps))])))
     (if blocked
         (hasheq 'blocked blocked 'grant-version (hash-ref state 'grant-version))
         (let ()
           (define doc-ids
             (remove-duplicates (map agent-proposal-document-id chosen)))
           (hasheq 'blocked #f
                   'annotation-count
                   (count (lambda (p) (equal? 'annotation (agent-proposal-type p)))
                          chosen)
                   'layout-count
                   (count (lambda (p) (equal? 'layout (agent-proposal-type p)))
                          chosen)
                   'documents (map (lambda (id) (agent-doc-name (doc-by-id id)))
                                   doc-ids)
                   'revisions (map (lambda (id) (effective-revision state id))
                                   doc-ids)
                   'one-time (not (andmap (lambda (p) (write-permitted? state p))
                                          chosen))
                   'grant-version (hash-ref state 'grant-version)))))))

(define (agent-apply! ids one-time grant-version)
  (locked
   (lambda ()
     (define state (current-state))
     (unless (= grant-version (hash-ref state 'grant-version))
       (agent-error "backend.error.agent.grant-changed"))
     (define chosen (pending-chosen state ids))
     (for ([p (in-list chosen)])
       (define problem (proposal-problem state p))
       (when problem (agent-error problem))
       (unless (or (write-permitted? state p) one-time)
         (agent-error "backend.error.agent.permission-required")))
     ;; Atomic within the lock: notes/layouts land, the touched documents'
     ;; session revisions advance, proposals flip to applied, and the
     ;; transaction keeps the undo path. The original corpus and real files
     ;; are never touched.
     (define touched
       (remove-duplicates (map agent-proposal-document-id chosen)))
     (define proposal-ids (map agent-proposal-id chosen))
     ;; after-revisions are the NEW revisions this apply produces (each
     ;; touched document bumps exactly once), so undo's guard compares
     ;; against the state the apply leaves behind.
     (define tx
       (agent-transaction (next-id "transaction") proposal-ids touched
                          (map (lambda (id) (add1 (effective-revision state id)))
                               touched)))
     (define one-time? one-time)
     ;; compose applies the last listed function first, so the audits below
     ;; sit at the head of the list and run after the state has landed.
     (update!
      (lambda (s)
        ((compose
          (lambda (s)
            (if one-time?
                (audit! s (agent-task-id (hash-ref s 'task #f)) 'grant.one-time
                        "one-time approval covered this batch only")
                s))
          (lambda (s)
            (audit! s (agent-task-id (hash-ref s 'task #f)) 'changes.applied
                    (format "applied ~a reviewed change(s) across ~a document(s)"
                            (length chosen) (length touched))))
          (lambda (s) (complete-if-no-pending s))
          (lambda (s)
            (hash-update s 'proposals
                         (lambda (ps)
                           (for/list ([p (in-list ps)])
                             (if (member (agent-proposal-id p) proposal-ids)
                                 (struct-copy agent-proposal p
                                              [status 'applied] [selected #f])
                                 p)))))
          (lambda (s)
            (hash-update s 'transactions
                         (lambda (txs) (append txs (list tx)))))
          (lambda (s) (bump-revisions s touched))
          (lambda (s) (hash-set s 'layouts (collect-layouts s chosen)))
          (lambda (s) (hash-set s 'notes (collect-notes s chosen))))
         s))))))

(define (collect-notes s chosen)
  (append
   (hash-ref s 'notes)
   (for/list ([p (in-list chosen)]
              #:when (equal? 'annotation (agent-proposal-type p)))
     (agent-page-note (agent-proposal-document-id p)
                      (add1 (agent-anchor-page-index (agent-proposal-anchor p)))
                      (agent-proposal-note p)))))

(define (collect-layouts s chosen)
  (append
   (hash-ref s 'layouts)
   (for/list ([p (in-list chosen)]
              #:when (equal? 'layout (agent-proposal-type p)))
     (agent-layout (format "~a:~a"
                           (agent-proposal-document-id p)
                           (add1 (agent-anchor-page-index (agent-proposal-anchor p))))
                   (agent-proposal-after p)))))

;; bumps the session revision counters (state-hash in, state-hash out)
(define (bump-revisions s doc-ids)
  (hash-set s 'revisions
            (for/fold ([revs (hash-ref s 'revisions)])
                      ([id (in-list doc-ids)])
              (hash-update revs id add1 0))))

(define (agent-undo!)
  (locked
   (lambda ()
     (define state (current-state))
     (define txs (hash-ref state 'transactions))
     (unless (pair? txs) (agent-error "backend.error.agent.no-transaction"))
     (define tx (last txs))
     ;; A later change to any touched document blocks the direct undo
     ;; (prototype semantics): the after-revisions recorded at apply time
     ;; must still be the documents' current revisions.
     (for ([id (in-list (agent-transaction-documents tx))]
           [i (in-naturals)])
       (unless (= (effective-revision state id)
                  (list-ref (agent-transaction-after-revisions tx) i))
         (agent-error "backend.error.agent.version-changed")))
     (define undo-ids (agent-transaction-proposal-ids tx))
     (define touched (agent-transaction-documents tx))
     (define tx-layout-keys
       (for/list ([p (in-list (hash-ref state 'proposals))]
                  #:when (member (agent-proposal-id p) undo-ids)
                  #:when (equal? 'layout (agent-proposal-type p)))
         (format "~a:~a"
                 (agent-proposal-document-id p)
                 (add1 (agent-anchor-page-index (agent-proposal-anchor p))))))
     (update!
      (lambda (s)
        ((compose
          ;; un-bump the session revision counters
          (lambda (s)
            (hash-set s 'revisions
                      (for/fold ([revs (hash-ref s 'revisions)])
                                ([id (in-list touched)])
                        (hash-update revs id (lambda (n) (max 0 (sub1 n))) 0))))
          ;; remove the annotation notes this tx created: match by document,
          ;; page and note text of the undone annotation proposals
          (lambda (s)
            (hash-set s 'notes
                      (let* ([removed-slots
                              (for/list ([p (in-list (hash-ref s 'proposals))]
                                         #:when (member (agent-proposal-id p) undo-ids)
                                         #:when (equal? 'annotation
                                                       (agent-proposal-type p)))
                                (list (agent-proposal-document-id p)
                                      (add1 (agent-anchor-page-index
                                             (agent-proposal-anchor p)))
                                      (agent-proposal-note p)))])
                        (filter (lambda (n)
                                  (not (member
                                        (list (agent-page-note-document-id n)
                                              (agent-page-note-page n)
                                              (agent-page-note-note n))
                                        removed-slots)))
                                (hash-ref s 'notes)))))
          ;; remove the layout states this tx created
          (lambda (s)
            (hash-set s 'layouts
                      (filter (lambda (l)
                                (not (member (agent-layout-key l) tx-layout-keys)))
                              (hash-ref s 'layouts))))
          (lambda (s) (hash-set s 'transactions (drop-right txs 1)))
          (lambda (s)
            (hash-update s 'proposals
                         (lambda (ps)
                           (for/list ([p (in-list ps)])
                             (if (member (agent-proposal-id p) undo-ids)
                                 (struct-copy agent-proposal p [status 'undone])
                                 p)))))
          (lambda (s)
            (audit! s (agent-task-id (hash-ref s 'task #f)) 'changes.undone
                    "user undid the last applied transaction")))
         s))))))

(define (agent-refresh-proposals!)
  (locked
   (lambda ()
     (update!
      (lambda (s)
        (define ps
          (for/list ([p (in-list (hash-ref s 'proposals))])
            (if (not (equal? 'pending (agent-proposal-status p)))
                p
                (let ()
                  (define doc (doc-by-id (agent-proposal-document-id p)))
                  (define b
                    (and doc (block-for doc
                                        (add1 (agent-anchor-page-index
                                               (agent-proposal-anchor p))))))
                  (if (and doc b
                           (string=? (agent-block-text b)
                                     (agent-anchor-quote (agent-proposal-anchor p))))
                      ;; still locatable: rebase onto the current revision
                      (let ()
                        (define rev (effective-revision s (agent-doc-id doc)))
                        (define before
                          (if (equal? 'layout (agent-proposal-type p))
                              (layout-of s (agent-doc-id doc)
                                         (add1 (agent-anchor-page-index
                                                (agent-proposal-anchor p))))
                              #f))
                        (struct-copy
                         agent-proposal p
                         [base-revision rev]
                         [anchor (struct-copy agent-anchor
                                              (agent-proposal-anchor p)
                                              [revision rev])]
                         [before before]
                         [after (and before
                                     (if (string=? before "landscape")
                                         "portrait" "landscape"))]))
                      ;; no longer locatable: the proposal is rejected, never
                      ;; guessed (§4 anchor_unresolved → the UI surfaces it)
                      (struct-copy agent-proposal p [status 'rejected]))))))
        (audit! (hash-set s 'proposals ps)
                (agent-task-id (hash-ref s 'task #f)) 'proposal.refreshed
                (tr "backend.agent.refreshed" "locatable proposals refreshed")))))))

;; ---- export ----
;; JSON task record (§12): session record + declared limitations, so the
;; session loss on refresh never silently eats the user's evidence trail.

(define (anchor->jsexpr a)
  (hasheq 'document_id (agent-anchor-document-id a)
          'revision (agent-anchor-revision a)
          'page_index (agent-anchor-page-index a)
          'page_label (agent-anchor-page-label a)
          'coordinate_space "normalized-cropbox-top-left-unrotated-milli"
          'rects_milli (agent-anchor-rect-milli a)
          'quote (hasheq 'exact (agent-anchor-quote a))
          'extraction "authored-demo-text"
          'confidence #f))

(define (task->jsexpr task)
  (and task
       (hasheq 'id (agent-task-id task)
               'objective (agent-task-objective task)
               'keywords (agent-task-keywords task)
               'docs (agent-task-docs task)
               'status (symbol->string (agent-task-status task))
               'phase (agent-task-phase task)
               'error (agent-task-error task))))

(define (agent-export-record)
  (define state (current-state))
  (hasheq 'kind "booklight-local-agent-record-v1"
          'task (task->jsexpr (hash-ref state 'task))
          'docs (for/list ([d (in-list agent-corpus)])
                  (hasheq 'id (agent-doc-id d)
                          'name (agent-doc-name d)
                          'pages (agent-doc-pages d)
                          'revision (effective-revision state (agent-doc-id d))))
          'evidence (for/list ([e (in-list (hash-ref state 'evidence))])
                      (hasheq 'id (agent-evidence-id e)
                              'document_id (agent-evidence-document-id e)
                              'anchor (anchor->jsexpr (agent-evidence-anchor e))))
          'proposals (for/list ([p (in-list (hash-ref state 'proposals))])
                       (hasheq 'id (agent-proposal-id p)
                               'type (symbol->string (agent-proposal-type p))
                               'document_id (agent-proposal-document-id p)
                               'base_revision (agent-proposal-base-revision p)
                               'anchor (anchor->jsexpr (agent-proposal-anchor p))
                               'note (agent-proposal-note p)
                               'status (symbol->string (agent-proposal-status p))))
          'annotations (for/list ([n (in-list (hash-ref state 'notes))])
                         (hasheq 'document_id (agent-page-note-document-id n)
                                 'page (agent-page-note-page n)
                                 'note (agent-page-note-note n)))
          'layouts (for/list ([l (in-list (hash-ref state 'layouts))])
                     (hasheq 'key (agent-layout-key l)
                             'value (agent-layout-value l)))
          'audit (for/list ([a (in-list (hash-ref state 'audit))])
                   (hasheq 'id (agent-audit-entry-id a)
                           'at_ms (agent-audit-entry-at-ms a)
                           'task (agent-audit-entry-task-id a)
                           'action (symbol->string (agent-audit-entry-action a))
                           'message (agent-audit-entry-message a)))
          'limitations '("authored sample content"
                         "no MCP server"
                         "no PDF parser or OCR"
                         "no network calls"
                         "session-scoped state; export before closing")))
