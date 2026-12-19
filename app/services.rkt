#lang racket/base

;; Booklight application services. Streaming workers emit JSON DTOs via a
;; service-owned event sink; stop-stream cancels the worker custodian.
;; Preserve existing scaled integer values and annotation byte formats.

(require json
         racket/file
         racket/list
         racket/string
         "api-values.rkt"
         (rename-in "../racket/booklight/agent.rkt"
                    (agent-export-record agent-session-export))
         (prefix-in epub: "../racket/booklight/epub.rkt")
         (prefix-in llm: "../racket/booklight/llm.rkt")
         (prefix-in pdfedit: "../racket/booklight/pdfedit.rkt")
         (prefix-in prompts: "../racket/booklight/prompts.rkt")
         (prefix-in recents: "../racket/booklight/recents.rkt")
         (prefix-in annotations: "../racket/booklight/annotations.rkt")
         "../racket/booklight/i18n.rkt"
         "../racket/booklight/providers.rkt"
         "../racket/booklight/settings.rkt"
         "updater.rkt"
         "version.rkt")

(provide service-annotation-recovery-pending
         service-chat
         service-check-updates
         service-edit-append-doc
         service-edit-bake-text
         service-edit-delete-pages
         service-edit-extract-pages
         service-edit-insert-blank-after
         service-edit-rotate-pages
         service-epub-chapter-html
         service-epub-chapter-text
         service-epub-doc-text
         service-epub-open
         service-export-annotations
         service-get-annotations
         service-get-recents
         service-get-settings
         service-initialize
         service-list-presets
         service-load-annotations
         service-preview-ai-send
         service-save-api-key
         service-save-reading-prefs
         service-save-settings
         service-set-annotations
         service-set-locale
         service-split-paragraphs
         service-start-download
         service-stop-stream
         service-summarize-text
         service-test-connection
         service-translate-text
         service-update-recents
         service-update-state
         service-agent-state
         service-agent-connect
         service-agent-revoke
         service-agent-start
         service-agent-stop
         service-agent-takeover
         service-agent-resume
         service-agent-new-task
         service-agent-update-proposal
         service-agent-propose-layout
         service-agent-reject-proposal
         service-agent-reject-selected
         service-agent-apply-preview
         service-agent-apply
         service-agent-undo
         service-agent-refresh-proposals
         service-agent-export-record
         set-service-event-sink! start-services! stop-services! call-with-service-lifetime)

;; ---- schema ----


;; A network request is never started by this RPC.  The native hosts use the
;; returned, backend-counted values to present a native confirmation surface
;; before they invoke translate-text, summarize-text or chat.  Counts are
;; Unicode characters in the exact user-content strings that the subsequent
;; RPC receives (Booklight's own provider instructions are intentionally not
;; presented as document content).
;; effective app appearance, paper/night force the light/dark reader page
;; surface. Font scale crosses as permille for the stable API contract.


;; Hosts can read the active backend locale (zh default); set-locale updates
;; it. The state is named backend-locale because the C++ name of the `locale`
;; setter (set_locale) collided with the set-locale RPC.
;; Application-owned workers must outlive the HTTP/native request that
;; launched them. Do not inherit a short-lived request custodian.
(define service-owner-lock (make-semaphore 1))
(define service-owner (box #f))
(define application-parent (current-custodian))
(define (start-services!)
  (call-with-semaphore
   service-owner-lock
   (lambda ()
     (unless (unbox service-owner)
       (set-box! service-owner (make-custodian application-parent)))))
  (void))
(define (call-with-service-lifetime thunk)
  (define owner
    (call-with-semaphore service-owner-lock (lambda () (unbox service-owner))))
  (unless owner (error 'api "application services not started"))
  (parameterize ([current-custodian owner]) (thunk)))

(define service-event-sink (box void))
(define (set-service-event-sink! sink) (set-box! service-event-sink sink))
(define (stream-chunk value) ((unbox service-event-sink) "stream-chunk" (encode-value 'StreamChunk value)))
(define (stream-done value) ((unbox service-event-sink) "stream-done" (encode-value 'StreamDone value)))
(define (stream-error value) ((unbox service-event-sink) "stream-error" (encode-value 'StreamError value)))

;; ---- stream bookkeeping ----
;;
;; request-id -> (vector custodian state-box). The state box makes the
;; running -> finished|error|stopped transition the single owner of the
;; terminal event, so a stop-stream racing a completing stream can never
;; emit two terminal events.

(define streams-lock (make-semaphore 1))
(define streams (make-hash))
(define next-stream-id (box 0))

(define (with-streams-lock thunk)
  (call-with-semaphore streams-lock thunk))

(define (allocate-stream-id!)
  (with-streams-lock
   (lambda ()
     (define id (add1 (unbox next-stream-id)))
     (set-box! next-stream-id id)
     id)))

;; body: (lambda (emit-chunk) ...) on a worker thread owned by a dedicated
;; custodian; raising inside body turns into stream-error.
(define (start-stream! body)
  (define id (allocate-stream-id!))
  (define cust (make-custodian))
  (with-streams-lock
   (lambda () (hash-set! streams id (vector cust (box 'running)))))
  (parameterize ([current-custodian cust])
    (thread
     (lambda ()
       (with-handlers
           ([exn:fail?
             (lambda (e) (finish-stream! id 'error (exn-message e)))])
         (body
          (lambda (text is-reasoning)
            (stream-chunk (StreamChunk id text is-reasoning))))
         (finish-stream! id 'done)))))
  (StreamStart id))

;; Claims the terminal transition under the lock; only the claimant emits.
(define (finish-stream! id kind [message ""])
  (define claimed?
    (with-streams-lock
     (lambda ()
       (define entry (hash-ref streams id #f))
       (cond
         [(not entry) #f]
         [else
          (define running? (eq? 'running (unbox (vector-ref entry 1))))
          (hash-remove! streams id)
          running?]))))
  (when claimed?
    (if (eq? kind 'done)
        (stream-done (StreamDone id))
        (stream-error (StreamError id message))))
  (void))

;; ---- LLM plumbing ----

(define (launch-llm-stream! messages)
  (define settings (load-settings))
  (define provider (settings-provider settings))
  (start-stream!
   (lambda (emit-chunk)
     (llm:stream-chat!
      #:base-url (provider-config-base-url provider)
      #:api-key (provider-config-api-key provider)
      #:model (provider-config-model provider)
      #:messages messages
      #:on-chunk emit-chunk))))

(define (settings-language-name)
  (settings-target-language (load-settings)))

;; ---- DTO conversion ----

(define (recent-entry->dto recent)
  (RecentEntry
   (recents:recent-file-path recent)
   (recents:recent-file-page recent)
   (inexact->exact (round (* 100000 (recents:recent-file-scroll-ratio recent))))
   (* 1000 (recents:recent-file-last-read recent))))

(define (settings->view settings)
  (define provider (settings-provider settings))
  (SettingsView
   (provider-config-name provider)
   (provider-config-base-url provider)
   (provider-config-model provider)
   (TargetLanguage
    (string->symbol (language-name->code (settings-target-language settings))))
   (settings-view-mode settings)
   (settings-annotation-sidecar settings)
   (ReadingTheme
    (string->symbol (settings-reading-theme settings)))
   (inexact->exact
    (round (* 1000 (settings-reading-font-scale settings))))
   (not (string=? (provider-config-api-key provider) ""))
   (map recent-entry->dto (settings-recent-files settings))))

;; ---- RPCs ----

;; Ensures the config directory exists; cheap warm-up for hosts.
(define (service-initialize)
  ;; Startup must never clone a legacy settings tree or materialize a shelf.
  ;; Existing user files/configuration remain in place; no implicit migration.
  (make-directory* (config-dir-path))
  (void))

(define (service-list-presets)
  (for/list ([preset (in-list all-provider-presets)])
    (ProviderPreset
     (provider-preset-id preset)
     (tr (string-append "backend.provider." (provider-preset-id preset))
         (provider-preset-label-zh preset))
     (provider-preset-base-url preset)
     (provider-preset-default-model preset)
     (provider-preset-needs-key? preset))))

;; Parity with list_models in llm.rs: a GET /models round trip. `model` is
;; accepted for future validation but the old connection test never used it.
(define (service-test-connection base-url api-key model)
  (with-handlers
      ([exn:fail?
        (lambda (e) (TestResult #f (exn-message e) (void)))])
    (define models (llm:list-models base-url api-key))
    (TestResult #t (void) models)))

;; Describe the user-provided data that a host is about to send.  History is
;; the same [role content] shape accepted by chat; only the content element is
;; user data, while the role is transport metadata.
(define (service-preview-ai-send action scope content-text history user-message)
  (define content-chars (string-length content-text))
  (define history-chars
    (for/sum ([message (in-list history)]
              #:when (and (pair? message) (pair? (cdr message))))
      (string-length (cadr message))))
  (define message-chars (string-length user-message))
  (AISendPreview action scope content-chars history-chars message-chars
                 (+ content-chars history-chars message-chars)))

(define (service-translate-text text target)
  (define lang
    (language-code->name (symbol->string (enum-case target))))
  (launch-llm-stream! (prompts:translate-messages text lang)))

(define (service-summarize-text text mode)
  (define lang (settings-language-name))
  (define messages
    (case (enum-case mode)
      [(page) (prompts:summary-page-messages text lang)]
      [(selection) (prompts:summary-selection-messages text lang)]
      [(doc) (prompts:summary-doc-messages text lang)]))
  (launch-llm-stream! messages))

;; context-label feeds the `=== 文档内容（label）===` header so the prompt
;; matches the old UI byte for byte (第 N 页 / 选区 / 全文前 N 页).
;; History uses [role content] pairs to preserve the public JSON contract.
(define (service-chat context-text context-label history user-message)
  (define lang (settings-language-name))
  (define history-pairs
    (for/list ([message (in-list history)]
               #:when (and (pair? message) (pair? (cdr message))))
      (cons (car message) (cadr message))))
  (launch-llm-stream!
   (prompts:build-chat-messages
    context-text context-label lang history-pairs user-message)))

;; Cancels one in-flight stream. Unknown/finished ids are a no-op (parity
;; with llm_stop in the old stack).
(define (service-stop-stream request-id)
  (define entry
    (with-streams-lock
     (lambda ()
       (define entry (hash-ref streams request-id #f))
       (when entry
         (set-box! (vector-ref entry 1) 'stopped)
         (hash-remove! streams request-id))
       entry)))
  (when entry
    ;; Killing the custodian aborts in-flight port reads and closes the HTTP
    ;; connection; finish-stream! then finds no entry and stays silent.
    (custodian-shutdown-all (vector-ref entry 0))
    (stream-done (StreamDone request-id)))
  (void))

;; Pure helper for the host-side bilingual paragraph view.
(define (service-split-paragraphs text)
  (prompts:split-paragraphs text))

(define (service-get-settings)
  (settings->view (load-settings)))

;; Preserves the stored api key and recents; hosts never send secrets here.
;; Reading prefs have their own narrow RPC (save-reading-prefs) so the
;; A+/A- steps never round-trip the full settings record.
(define (service-save-settings update)
  (define lang-name
    (language-code->name
     (symbol->string (enum-case (record-ref update 'target-language)))))
  (define updated
    (update-settings!
     (lambda (current)
       (pdfgist-settings
        (provider-config
         (record-ref update 'provider)
         (record-ref update 'base-url)
         (provider-config-api-key (settings-provider current))
         (record-ref update 'model))
        lang-name
        (settings-recent-files current)
        (record-ref update 'view-mode)
        (record-ref update 'annotation-sidecar)
        (settings-reading-theme current)
        (settings-reading-font-scale current)))))
  (settings->view updated))

;; Reading page surface + EPUB font scale, writable independently of the
;; full settings pane (the typography buttons fire per click).
(define (service-save-reading-prefs theme font-scale-permille)
  (define updated
    (update-settings!
     (lambda (current)
       (pdfgist-settings
        (settings-provider current)
        (settings-target-language current)
        (settings-recent-files current)
        (settings-view-mode current)
        (settings-annotation-sidecar current)
        (symbol->string (enum-case theme))
        (normalize-reading-font-scale (/ (exact->inexact font-scale-permille) 1000.0))))))
  (settings->view updated))

;; The key is written through the secure-store seam (settings.rkt) and never
;; echoed back: get-settings only reports has-api-key.
(define (service-save-api-key key)
  (update-settings!
   (lambda (current) (set-api-key! current key)))
  (void))

;; Annotations cross the boundary as validated JSON bytes, so the on-disk
;; format (including page-space float rects) stays byte-compatible with v1.
(define (service-get-annotations pdf-path sidecar)
  (annotations:load-document-bytes pdf-path sidecar))

;; New hosts load the bytes and their recovery state atomically. Keeping this
;; as one request matters for single-channel embedded transports and also
;; prevents an external writer from changing which copy wins between two
;; separate reads. The older narrow RPCs remain for compatible clients.
(define (service-load-annotations pdf-path sidecar)
  (AnnotationDocument
   (annotations:load-document-bytes pdf-path sidecar)
   (annotations:annotation-recovery-pending? pdf-path sidecar)))

;; Hosts use this after loading to distinguish an ordinary stored document
;; from an app-owned recovery draft.  The bytes still come from
;; get-annotations so the established data format and old clients remain
;; compatible; this narrow status RPC only drives visible retry/export UI.
(define (service-annotation-recovery-pending pdf-path sidecar)
  (annotations:annotation-recovery-pending? pdf-path sidecar))

(define (service-set-annotations pdf-path sidecar data)
  (annotations:store-document-bytes! pdf-path sidecar data)
  (void))

;; The host sends the annotation document it currently holds (unsaved
;; edits included — no flush race) and gets back a Markdown digest.
(define (service-export-annotations data title)
  (annotations:document-bytes->markdown data title))

;; scroll-ratio-scaled: round(ratio * 100000); last-read-ms: unix seconds on
;; disk multiplied by 1000 on the wire.
(define (service-update-recents path page scroll-ratio-scaled)
  (define ratio
    (min 1.0
         (max 0.0 (/ (exact->inexact scroll-ratio-scaled) 100000.0))))
  (update-settings!
   (lambda (current)
     (pdfgist-settings
      (settings-provider current)
      (settings-target-language current)
      (recents:upsert-recent
       (settings-recent-files current)
       (recents:recent-file path
                            ""
                            (max 1 page)
                            ratio
                            (current-seconds)))
      (settings-view-mode current)
      (settings-annotation-sidecar current)
      (settings-reading-theme current)
      (settings-reading-font-scale current))))
  (void))

;; Recents come back newest-first (storage order).
(define (service-get-recents)
  (map recent-entry->dto (settings-recent-files (load-settings))))

;; The retired bookshelf RPC surface (library-import / get-library /
;; library-remove / library-relink / library-scan / library-collection-* /
;; library-book-collection / library-collections) is gone: the three-host
;; client sync completed and packaged acceptance passed, so the temporary
;; wire-compatibility stubs were removed (issue #63). File-first Booklight
;; owns no catalog, cover cache, collections or database; existing
;; library.json files are deliberately left untouched for manual recovery.

;; Backend-side error/status strings follow this locale ("zh" | "en").
(define (service-set-locale code)
  (set-locale! code)
  (void))

;; ---- EPUB reading (domain parses, hosts render) ----

(define (service-epub-open path)
  (define book (epub:open-epub (file->bytes path) path))
  (EpubView
   (epub:epub-book-title book)
   (length (epub:epub-book-spine book))
   (map (λ (t) (EpubTocItem (epub:epub-toc-item-title t)
                            (epub:epub-toc-item-chapter t)
                            (epub:epub-toc-item-level t)))
        (epub:epub-book-toc book))))

;; sanitized chapter body HTML; the host wraps it with the reading CSS
(define (service-epub-chapter-html path index)
  (epub:epub-chapter-html (epub:open-epub (file->bytes path) path) index))

;; plain chapter text — selection/chapter AI scope and whole-book search
(define (service-epub-chapter-text path index)
  (epub:epub-chapter-text (epub:open-epub (file->bytes path) path) index))

;; v1 getDocText: first N chapters, each capped, "--- 第 i 章 ---" separators
(define (service-epub-doc-text path max-chapters cap-chars)
  (epub:epub-doc-text (epub:open-epub (file->bytes path) path)
                      max-chapters cap-chars))

;; ---- page-level editing (issue #1: the domain layer owns PDF surgery;
;; hosts render and save, never reimplement) ----


;; All editors take the source path (backend reads the bytes) and return
;; the edited document as bytes — the host decides where to save them.
(define (service-edit-delete-pages path pages)
  (pdfedit:edit-delete-pages (file->bytes path) pages))

(define (service-edit-rotate-pages path pages delta)
  (pdfedit:edit-rotate-pages (file->bytes path) pages delta))

(define (service-edit-insert-blank-after path page)
  (pdfedit:edit-insert-blank-after (file->bytes path) page))

(define (service-edit-extract-pages path pages)
  (pdfedit:edit-extract-pages (file->bytes path) pages))

(define (service-edit-append-doc path other-path)
  (pdfedit:edit-append-doc (file->bytes path) (file->bytes other-path)))

(define (service-edit-bake-text path watermark-text watermark-size watermark-opacity-milli boxes)
  (pdfedit:edit-bake-text (file->bytes path)
                          #:watermark-text watermark-text
                          #:watermark-size watermark-size
                          #:watermark-opacity-milli watermark-opacity-milli
                          #:boxes
                          (map (λ (b) (pdfedit:edit-box
                                       (record-ref b 'page)
                                       (record-ref b 'x-ratio-milli)
                                       (record-ref b 'y-ratio-milli)
                                       (record-ref b 'text)
                                       (record-ref b 'size)))
                               boxes)))

;; ---- online updates (app/updater.rkt owns mechanics) ----

;; The Racket side verifies the Ed25519-signed channel manifest and streams
;; the portable archive on a background thread; the glaze carrier's install
;; path overlays the downloaded tarball/zip (docs/USER-GUIDE.md). The wire
;; payloads are raw jsexpr bytes so the web UI JSON-decodes them (same shape
;; as the payback family surface).

(define (jsexpr->bytes j)
  (string->bytes/utf-8 (jsexpr->string j)))

(define auto-check-interval-seconds (* 24 60 60))

(define (service-check-updates force)
  (define last (last-update-check-at))
  (define throttled
    (and (not force)
         (exact-integer? last)
         (< (- (current-seconds) last) auto-check-interval-seconds)))
  (if throttled
      (jsexpr->bytes (hasheq 'status "throttled"))
      (jsexpr->bytes (perform-check!))))

(define (service-start-download)
  (start-download!)
  (void))

(define (service-update-state)
  (jsexpr->bytes (update-state-snapshot)))

;; ---- agent tasks (session-scoped demo engine, AGENT-INTERFACE.md §12) ----

;; Anchor rects use normalized CropBox milli-units
;; (0..1000, top-left origin). Status/type enums project as strings. The
;; engine owns all state; these RPCs are thin typed wrappers.


;; a localized staleness message that replaces the whole plan when the
;; proposals can no longer be located reliably.
(define (agent-block->dto b)
  (AgentBlock (agent-block-page b)
              (agent-block-title b)
              (agent-block-text b)
              (agent-block-rect-milli b)))

(define (agent-doc->dto d)
  (AgentDocInfo (agent-doc-id d)
                (agent-doc-name d)
                (agent-doc-pages d)
                (agent-doc-revision d)
                (map agent-block->dto (agent-doc-blocks d))))

(define (agent-grant->dto g)
  (AgentGrant (agent-grant-docs g)
              (agent-grant-read g)
              (agent-grant-annotate g)
              (agent-grant-edit g)))

(define (agent-anchor->dto a)
  (AgentAnchor (agent-anchor-document-id a)
               (agent-anchor-revision a)
               (agent-anchor-page-index a)
               (agent-anchor-page-label a)
               (agent-anchor-rect-milli a)
               (agent-anchor-quote a)))

(define (agent-evidence->dto e)
  (AgentEvidence (agent-evidence-id e)
                 (agent-evidence-document-id e)
                 (agent-anchor->dto (agent-evidence-anchor e))))

;; Optional strings cross as void when absent (the engine uses #f).
(define (opt-str v) (if (eq? v #f) (void) v))

(define (agent-proposal->dto p)
  (AgentProposal (agent-proposal-id p)
                 (AgentProposalType (agent-proposal-type p))
                 (agent-proposal-document-id p)
                 (agent-proposal-base-revision p)
                 (agent-anchor->dto (agent-proposal-anchor p))
                 (agent-proposal-note p)
                 (opt-str (agent-proposal-before p))
                 (opt-str (agent-proposal-after p))
                 (agent-proposal-selected p)
                 (AgentProposalStatus (agent-proposal-status p))))

(define (agent-note->dto n)
  (AgentPageNote (agent-page-note-document-id n)
                 (agent-page-note-page n)
                 (agent-page-note-note n)))

(define (agent-tx->dto t)
  (AgentTransaction (agent-transaction-id t)
                    (length (agent-transaction-proposal-ids t))
                    (agent-transaction-documents t)
                    (agent-transaction-after-revisions t)))

(define (agent-audit->dto a)
  (AgentAuditEntry (agent-audit-entry-id a)
                   (agent-audit-entry-at-ms a)
                   (agent-audit-entry-task-id a)
                   (symbol->string (agent-audit-entry-action a))
                   (agent-audit-entry-message a)))

(define (agent-task->dto t)
  (AgentTaskView (agent-task-id t)
                 (agent-task-objective t)
                 (agent-task-keywords t)
                 (agent-task-docs t)
                 (AgentTaskStatus (agent-task-status t))
                 (agent-task-phase t)
                 (opt-str (agent-task-error t))))

(define (agent-snapshot->dto snap)
  (AgentSnapshot (hash-ref snap 'connected)
                 (agent-grant->dto (hash-ref snap 'grant))
                 (hash-ref snap 'grant-version)
                 (map agent-doc->dto (hash-ref snap 'docs))
                 (let ([t (hash-ref snap 'task)]) (if t (agent-task->dto t) (void)))
                 (map agent-evidence->dto (hash-ref snap 'evidence))
                 (map agent-proposal->dto (hash-ref snap 'proposals))
                 (map agent-note->dto (hash-ref snap 'notes))
                 (map (lambda (l) (AgentLayoutState (agent-layout-key l)
                                                    (agent-layout-value l)))
                      (hash-ref snap 'layouts))
                 (map agent-tx->dto (hash-ref snap 'transactions))
                 (map agent-audit->dto (hash-ref snap 'audit))))

(define (service-agent-state)
  (agent-snapshot->dto (agent-snapshot)))

(define (service-agent-connect grant)
  (agent-snapshot->dto
   (agent-connect!
    (record-ref grant 'docs)
    (record-ref grant 'read)
    (record-ref grant 'annotate)
    (record-ref grant 'edit))))

(define (service-agent-revoke)
  (agent-snapshot->dto (agent-revoke!)))

(define (service-agent-start objective keywords docs)
  (agent-snapshot->dto
   (agent-start! objective keywords docs)))

(define (service-agent-stop)
  (agent-snapshot->dto (agent-stop!)))

(define (service-agent-takeover)
  (agent-snapshot->dto (agent-takeover!)))

(define (service-agent-resume)
  (agent-snapshot->dto (agent-resume!)))

(define (service-agent-new-task)
  (agent-snapshot->dto (agent-new-task!)))

(define (service-agent-update-proposal id note selected)
  (agent-snapshot->dto (agent-update-proposal! id note selected)))

;; A duplicate layout proposal is not an error: the RPC returns the
;; unchanged snapshot and the UI (which holds it) surfaces the toast.
(define (service-agent-propose-layout evidence-id)
  (agent-propose-layout! evidence-id)
  (agent-snapshot->dto (agent-snapshot)))

(define (service-agent-reject-proposal id)
  (agent-snapshot->dto (agent-reject-proposal! id)))

(define (service-agent-reject-selected)
  (agent-snapshot->dto (agent-reject-selected!)))

(define (service-agent-apply-preview ids)
  (define plan (agent-apply-preview! ids))
  (if (hash-ref plan 'blocked)
      (AgentApplyPlan (hash-ref plan 'blocked) 0 0 '() '() #f
                      (hash-ref plan 'grant-version))
      (AgentApplyPlan (void)
                      (hash-ref plan 'annotation-count)
                      (hash-ref plan 'layout-count)
                      (hash-ref plan 'documents)
                      (hash-ref plan 'revisions)
                      (hash-ref plan 'one-time)
                      (hash-ref plan 'grant-version))))

(define (service-agent-apply ids one-time grant-version)
  (agent-snapshot->dto
   (agent-apply! ids one-time grant-version)))

(define (service-agent-undo)
  (agent-snapshot->dto (agent-undo!)))

(define (service-agent-refresh-proposals)
  (agent-snapshot->dto (agent-refresh-proposals!)))

;; JSON bytes of the whole session record (the §12 export path).
;; the RPC name collides with the engine function; the session exporter
;; is renamed on import so the handler calls the engine, not itself
(define (service-agent-export-record)
  (jsexpr->bytes (agent-session-export)))


(define (stop-services!)
  (define owner
    (call-with-semaphore
     service-owner-lock
     (lambda ()
       (define existing (unbox service-owner))
       (set-box! service-owner #f)
       existing)))
  ;; Allow the managed updater to cancel and remove its partial artifact
  ;; before terminating the application's remaining background resources.
  (when owner
    (dynamic-wind void reset-update-state!
                  (lambda () (custodian-shutdown-all owner))))
  (with-streams-lock (lambda () (hash-clear! streams)))
  (void))
