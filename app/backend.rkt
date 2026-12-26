#lang racket/base

;; PDFGist Rivet backend: the hosts' single data channel. Everything that
;; lived in the old Rust backend (AI streaming, settings, annotations store,
;; recents) plus what is naturally server-side in the new architecture
;; (prompt assembly, provider presets, URL normalization, SSE decode).
;;
;; Streaming model: translate-text/summarize-text/chat return a StreamStart
;; immediately and run the HTTP stream on a worker thread that emits
;; stream-chunk events, then exactly one terminal event:
;;   - stream-done  after [DONE]/EOF, or after stop-stream cancelled it
;;   - stream-error with the provider error message on failure
;; If the host cancels the RPC itself (RVT1 cancel), Rivet tears down the
;; request custodian, the worker dies with it, and Rivet reports the
;; "request cancelled" error — no terminal event is emitted in that path.
;;
;; Scaling conventions at the RPC boundary (RVT1 has no floats):
;;   - RecentEntry.scroll-ratio-scaled = round(scroll_ratio * 100000)
;;   - RecentEntry.last-read-ms        = last_read (unix s) * 1000
;; Annotations cross as raw JSON bytes, so annotation rects keep their
;; page-space floats verbatim; no milli-unit conversion applies there.

(require json
         racket/file
         racket/list
         racket/string
         rivet/backend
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

(provide start
         start-stdio)

;; ---- schema ----

(define-enum TargetLanguage (zh zh-hant en ja ko fr de es))
(define-enum SummarizeMode (page selection doc))
(define-enum AISendAction (translate summarize chat))
(define-enum AISendScope (selection page chapter document))

;; A network request is never started by this RPC.  The native hosts use the
;; returned, backend-counted values to present a native confirmation surface
;; before they invoke translate-text, summarize-text or chat.  Counts are
;; Unicode characters in the exact user-content strings that the subsequent
;; RPC receives (Booklight's own provider instructions are intentionally not
;; presented as document content).
(define-record AISendPreview
  ([action : AISendAction]
   [scope : AISendScope]
   [content-chars : Int64]
   [history-chars : Int64]
   [message-chars : Int64]
   [total-chars : Int64]))

(define-record ProviderPreset
  ([id : String]
   [label : String]
   [base-url : String]
   [default-model : String]
   [needs-key : Bool]))

(define-record RecentEntry
  ([path : String]
   [page : Int64]
   [scroll-ratio-scaled : Int64]
   [last-read-ms : Int64]))

;; Reading-theme values mirror the settings store: system follows the
;; effective app appearance, paper/night force the light/dark reader page
;; surface. Font scale crosses as permille because RVT1 has no floats.
(define-enum ReadingTheme (system paper night sepia))

(define-record SettingsView
  ([provider : String]
   [base-url : String]
   [model : String]
   [target-language : TargetLanguage]
   [view-mode : String]
   [annotation-sidecar : Bool]
   [reading-theme : ReadingTheme]
   [reading-font-scale-permille : Int64]
   [has-api-key : Bool]
   [recent : (List RecentEntry)]))

(define-record SettingsUpdate
  ([provider : String]
   [base-url : String]
   [model : String]
   [target-language : TargetLanguage]
   [view-mode : String]
   [annotation-sidecar : Bool]))

(define-record AnnotationDocument
  ([data : Bytes]
   [recovery-pending : Bool]))

(define-record StreamStart ([request-id : Int64]))

(define-record TestResult
  ([ok : Bool]
   [error : (Optional String)]
   [models : (Optional (List String))]))

(define-record StreamChunk
  ([request-id : Int64]
   [delta : String]
   [is-reasoning : Bool]))

(define-record StreamDone ([request-id : Int64]))

(define-record StreamError
  ([request-id : Int64]
   [message : String]))

(define-event stream-chunk : StreamChunk)
(define-event stream-done : StreamDone)
(define-event stream-error : StreamError)

;; Hosts can read the active backend locale (zh default); set-locale updates
;; it. The state is named backend-locale because the C++ name of the `locale`
;; setter (set_locale) collided with the set-locale RPC.
(define-state backend-locale : String "zh")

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
(define-rpc (initialize : Void)
  ;; Startup must never clone a legacy settings tree or materialize a shelf.
  ;; Existing user files/configuration remain in place; no implicit migration.
  (make-directory* (config-dir-path))
  (void))

(define-rpc (list-presets : (List ProviderPreset))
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
(define-rpc (test-connection [base-url : String]
                             [api-key : String]
                             [model : String]
                             : TestResult)
  (with-handlers
      ([exn:fail?
        (lambda (e) (TestResult #f (exn-message e) (void)))])
    (define models (llm:list-models base-url api-key))
    (TestResult #t (void) models)))

;; Describe the user-provided data that a host is about to send.  History is
;; the same [role content] shape accepted by chat; only the content element is
;; user data, while the role is transport metadata.
(define-rpc (preview-ai-send [action : AISendAction]
                             [scope : AISendScope]
                             [content-text : String]
                             [history : (List (List String))]
                             [user-message : String]
                             : AISendPreview)
  (define content-chars (string-length content-text))
  (define history-chars
    (for/sum ([message (in-list history)]
              #:when (and (pair? message) (pair? (cdr message))))
      (string-length (cadr message))))
  (define message-chars (string-length user-message))
  (AISendPreview action scope content-chars history-chars message-chars
                 (+ content-chars history-chars message-chars)))

(define-rpc (translate-text [text : String]
                            [target : TargetLanguage]
                            : StreamStart)
  (define lang
    (language-code->name (symbol->string (enum-case target))))
  (launch-llm-stream! (prompts:translate-messages text lang)))

(define-rpc (summarize-text [text : String]
                            [mode : SummarizeMode]
                            : StreamStart)
  (define lang (settings-language-name))
  (define messages
    (case (enum-case mode)
      [(page) (prompts:summary-page-messages text lang)]
      [(selection) (prompts:summary-selection-messages text lang)]
      [(doc) (prompts:summary-doc-messages text lang)]))
  (launch-llm-stream! messages))

;; context-label feeds the `=== 文档内容（label）===` header so the prompt
;; matches the old UI byte for byte (第 N 页 / 选区 / 全文前 N 页).
;; History elements cross the wire as [role content] pairs: Rivet converts
;; named records only at the top level of an argument, so a
;; (List (List String)) shape is what the generated clients produce.
(define-rpc (chat [context-text : String]
                  [context-label : String]
                  [history : (List (List String))]
                  [user-message : String]
                  : StreamStart)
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
(define-rpc (stop-stream [request-id : Int64] : Void)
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
(define-rpc (split-paragraphs [text : String] : (List String))
  (prompts:split-paragraphs text))

(define-rpc (get-settings : SettingsView)
  (settings->view (load-settings)))

;; Preserves the stored api key and recents; hosts never send secrets here.
;; Reading prefs have their own narrow RPC (save-reading-prefs) so the
;; A+/A- steps never round-trip the full settings record.
(define-rpc (save-settings [update : SettingsUpdate] : SettingsView)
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
(define-rpc (save-reading-prefs [theme : ReadingTheme]
                                [font-scale-permille : Int64]
                                : SettingsView)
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
(define-rpc (save-api-key [key : String] : Void)
  (update-settings!
   (lambda (current) (set-api-key! current key)))
  (void))

;; Annotations cross the boundary as validated JSON bytes, so the on-disk
;; format (including page-space float rects) stays byte-compatible with v1.
(define-rpc (get-annotations [pdf-path : String] [sidecar : Bool] : Bytes)
  (annotations:load-document-bytes pdf-path sidecar))

;; New hosts load the bytes and their recovery state atomically. Keeping this
;; as one request matters for single-channel embedded transports and also
;; prevents an external writer from changing which copy wins between two
;; separate reads. The older narrow RPCs remain for compatible clients.
(define-rpc (load-annotations [pdf-path : String]
                              [sidecar : Bool]
                              : AnnotationDocument)
  (AnnotationDocument
   (annotations:load-document-bytes pdf-path sidecar)
   (annotations:annotation-recovery-pending? pdf-path sidecar)))

;; Hosts use this after loading to distinguish an ordinary stored document
;; from an app-owned recovery draft.  The bytes still come from
;; get-annotations so the established data format and old clients remain
;; compatible; this narrow status RPC only drives visible retry/export UI.
(define-rpc (annotation-recovery-pending [pdf-path : String]
                                         [sidecar : Bool]
                                         : Bool)
  (annotations:annotation-recovery-pending? pdf-path sidecar))

(define-rpc (set-annotations [pdf-path : String]
                             [sidecar : Bool]
                             [data : Bytes]
                             : Void)
  (annotations:store-document-bytes! pdf-path sidecar data)
  (void))

;; The host sends the annotation document it currently holds (unsaved
;; edits included — no flush race) and gets back a Markdown digest.
(define-rpc (export-annotations [data : Bytes] [title : String] : String)
  (annotations:document-bytes->markdown data title))

;; scroll-ratio-scaled: round(ratio * 100000); last-read-ms: unix seconds on
;; disk multiplied by 1000 on the wire.
(define-rpc (update-recents [path : String]
                            [page : Int64]
                            [scroll-ratio-scaled : Int64]
                            : Void)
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
(define-rpc (get-recents : (List RecentEntry))
  (map recent-entry->dto (settings-recent-files (load-settings))))

;; The retired bookshelf RPC surface (library-import / get-library /
;; library-remove / library-relink / library-scan / library-collection-* /
;; library-book-collection / library-collections) is gone: the three-host
;; client sync completed and packaged acceptance passed, so the temporary
;; wire-compatibility stubs were removed (issue #63). File-first Booklight
;; owns no catalog, cover cache, collections or database; existing
;; library.json files are deliberately left untouched for manual recovery.

;; Backend-side error/status strings follow this locale ("zh" | "en").
(define-rpc (set-locale [code : String] : Void)
  (set-locale! code)
  (state-set! backend-locale code)
  (void))

;; ---- EPUB reading (domain parses, hosts render) ----

(define-record EpubTocItem
  ([title : String]
   [chapter : Int64]      ; 1-based spine index
   [level : Int64]))

(define-record EpubView
  ([title : String]
   [chapters : Int64]
   [toc : (List EpubTocItem)]))

(define-rpc (epub-open [path : String] : EpubView)
  (define book (epub:open-epub (file->bytes path) path))
  (EpubView
   (epub:epub-book-title book)
   (length (epub:epub-book-spine book))
   (map (λ (t) (EpubTocItem (epub:epub-toc-item-title t)
                            (epub:epub-toc-item-chapter t)
                            (epub:epub-toc-item-level t)))
        (epub:epub-book-toc book))))

;; sanitized chapter body HTML; the host wraps it with the reading CSS
(define-rpc (epub-chapter-html [path : String] [index : Int64] : Bytes)
  (epub:epub-chapter-html (epub:open-epub (file->bytes path) path) index))

;; plain chapter text — selection/chapter AI scope and whole-book search
(define-rpc (epub-chapter-text [path : String] [index : Int64] : String)
  (epub:epub-chapter-text (epub:open-epub (file->bytes path) path) index))

;; v1 getDocText: first N chapters, each capped, "--- 第 i 章 ---" separators
(define-rpc (epub-doc-text [path : String]
                           [max-chapters : Int64]
                           [cap-chars : Int64]
                           : String)
  (epub:epub-doc-text (epub:open-epub (file->bytes path) path)
                      max-chapters cap-chars))

;; ---- page-level editing (issue #1: the domain layer owns PDF surgery;
;; hosts render and save, never reimplement) ----

(define-record EditTextBox
  ([page : Int64]
   [x-ratio-milli : Int64]   ; 0..1000
   [y-ratio-milli : Int64]
   [text : String]
   [size : Int64]))          ; points

;; All editors take the source path (backend reads the bytes) and return
;; the edited document as bytes — the host decides where to save them.
(define-rpc (edit-delete-pages [path : String] [pages : (List Int64)] : Bytes)
  (pdfedit:edit-delete-pages (file->bytes path) pages))

(define-rpc (edit-rotate-pages [path : String]
                               [pages : (List Int64)]
                               [delta : Int64]
                               : Bytes)
  (pdfedit:edit-rotate-pages (file->bytes path) pages delta))

(define-rpc (edit-insert-blank-after [path : String] [page : Int64] : Bytes)
  (pdfedit:edit-insert-blank-after (file->bytes path) page))

(define-rpc (edit-extract-pages [path : String] [pages : (List Int64)] : Bytes)
  (pdfedit:edit-extract-pages (file->bytes path) pages))

(define-rpc (edit-append-doc [path : String] [other-path : String] : Bytes)
  (pdfedit:edit-append-doc (file->bytes path) (file->bytes other-path)))

(define-rpc (edit-bake-text [path : String]
                            [watermark-text : String]
                            [watermark-size : Int64]
                            [watermark-opacity-milli : Int64]
                            [boxes : (List EditTextBox)]
                            : Bytes)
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

(define-rpc (check-updates [force : Bool] : Bytes)
  (define last (last-update-check-at))
  (define throttled
    (and (not force)
         (exact-integer? last)
         (< (- (current-seconds) last) auto-check-interval-seconds)))
  (if throttled
      (jsexpr->bytes (hasheq 'status "throttled"))
      (jsexpr->bytes (perform-check!))))

(define-rpc (start-download : Void)
  (start-download!)
  (void))

(define-rpc (update-state : Bytes)
  (jsexpr->bytes (update-state-snapshot)))

;; ---- agent tasks (session-scoped demo engine, AGENT-INTERFACE.md §12) ----

;; RVT1 has no floats: anchor rects cross as normalized CropBox milli-units
;; (0..1000, top-left origin). Status/type enums project as strings. The
;; engine owns all state; these RPCs are thin typed wrappers.

(define-enum AgentTaskStatus (running review completed paused cancelled failed no-results))
(define-enum AgentProposalType (annotation layout))
(define-enum AgentProposalStatus (pending applied rejected undone))

(define-record AgentBlock
  ([page : Int64]
   [title : String]
   [text : String]
   [rect-milli : (List Int64)]))

(define-record AgentDocInfo
  ([id : String]
   [name : String]
   [pages : Int64]
   [revision : Int64]
   [blocks : (List AgentBlock)]))

(define-record AgentGrant
  ([docs : (List String)]
   [read : Bool]
   [annotate : Bool]
   [edit : Bool]))

(define-record AgentAnchor
  ([document-id : String]
   [revision : Int64]
   [page-index : Int64]
   [page-label : String]
   [rect-milli : (List Int64)]
   [quote : String]))

(define-record AgentEvidence
  ([id : String]
   [document-id : String]
   [anchor : AgentAnchor]))

(define-record AgentProposal
  ([id : String]
   [type : AgentProposalType]
   [document-id : String]
   [base-revision : Int64]
   [anchor : AgentAnchor]
   [note : String]
   [before : (Optional String)]
   [after : (Optional String)]
   [selected : Bool]
   [status : AgentProposalStatus]))

(define-record AgentPageNote
  ([document-id : String]
   [page : Int64]
   [note : String]))

(define-record AgentLayoutState
  ([key : String]
   [value : String]))

(define-record AgentTransaction
  ([id : String]
   [proposal-count : Int64]
   [documents : (List String)]
   [after-revisions : (List Int64)]))

(define-record AgentAuditEntry
  ([id : String]
   [at-ms : Int64]
   [task-id : String]
   [action : String]
   [message : String]))

(define-record AgentTaskView
  ([id : String]
   [objective : String]
   [keywords : String]
   [docs : (List String)]
   [status : AgentTaskStatus]
   [phase : Int64]
   [error : (Optional String)]))

(define-record AgentSnapshot
  ([connected : Bool]
   [grant : AgentGrant]
   [grant-version : Int64]
   [docs : (List AgentDocInfo)]
   [task : (Optional AgentTaskView)]
   [evidence : (List AgentEvidence)]
   [proposals : (List AgentProposal)]
   [notes : (List AgentPageNote)]
   [layouts : (List AgentLayoutState)]
   [transactions : (List AgentTransaction)]
   [audit : (List AgentAuditEntry)]))

;; The apply-review plan: what the confirm dialog shows, plus `blocked` —
;; a localized staleness message that replaces the whole plan when the
;; proposals can no longer be located reliably.
(define-record AgentApplyPlan
  ([blocked : (Optional String)]
   [annotation-count : Int64]
   [layout-count : Int64]
   [documents : (List String)]
   [revisions : (List Int64)]
   [one-time : Bool]
   [grant-version : Int64]))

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

(define-rpc (agent-state : AgentSnapshot)
  (agent-snapshot->dto (agent-snapshot)))

(define-rpc (agent-connect [grant : AgentGrant] : AgentSnapshot)
  (agent-snapshot->dto
   (agent-connect!
    (record-ref grant 'docs)
    (record-ref grant 'read)
    (record-ref grant 'annotate)
    (record-ref grant 'edit))))

(define-rpc (agent-revoke : AgentSnapshot)
  (agent-snapshot->dto (agent-revoke!)))

(define-rpc (agent-start [objective : String]
                         [keywords : String]
                         [docs : (List String)]
                         : AgentSnapshot)
  (agent-snapshot->dto
   (agent-start! objective keywords docs)))

(define-rpc (agent-stop : AgentSnapshot)
  (agent-snapshot->dto (agent-stop!)))

(define-rpc (agent-takeover : AgentSnapshot)
  (agent-snapshot->dto (agent-takeover!)))

(define-rpc (agent-resume : AgentSnapshot)
  (agent-snapshot->dto (agent-resume!)))

(define-rpc (agent-new-task : AgentSnapshot)
  (agent-snapshot->dto (agent-new-task!)))

(define-rpc (agent-update-proposal [id : String]
                                   [note : String]
                                   [selected : Bool]
                                   : AgentSnapshot)
  (agent-snapshot->dto (agent-update-proposal! id note selected)))

;; A duplicate layout proposal is not an error: the RPC returns the
;; unchanged snapshot and the UI (which holds it) surfaces the toast.
(define-rpc (agent-propose-layout [evidence-id : String] : AgentSnapshot)
  (agent-propose-layout! evidence-id)
  (agent-snapshot->dto (agent-snapshot)))

(define-rpc (agent-reject-proposal [id : String] : AgentSnapshot)
  (agent-snapshot->dto (agent-reject-proposal! id)))

(define-rpc (agent-reject-selected : AgentSnapshot)
  (agent-snapshot->dto (agent-reject-selected!)))

(define-rpc (agent-apply-preview [ids : (List String)] : AgentApplyPlan)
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

(define-rpc (agent-apply [ids : (List String)]
                         [one-time : Bool]
                         [grant-version : Int64]
                         : AgentSnapshot)
  (agent-snapshot->dto
   (agent-apply! ids one-time grant-version)))

(define-rpc (agent-undo : AgentSnapshot)
  (agent-snapshot->dto (agent-undo!)))

(define-rpc (agent-refresh-proposals : AgentSnapshot)
  (agent-snapshot->dto (agent-refresh-proposals!)))

;; JSON bytes of the whole session record (the §12 export path).
;; the RPC name collides with the engine function; the session exporter
;; is renamed on import so the handler calls the engine, not itself
(define-rpc (agent-export-record : Bytes)
  (jsexpr->bytes (agent-session-export)))

;; ---- transports ----

;; Native embedded hosts pass anonymous pipe file descriptors here.
(define (start in-fd out-fd)
  (serve-fds in-fd out-fd))

;; The managed development host speaks the exact same RVT1 protocol over
;; stdin/stdout.
(define (start-stdio)
  (serve (current-input-port) (current-output-port)))

(module+ main
  (start-stdio))
