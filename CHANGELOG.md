# Changelog

All notable changes to Booklight are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versioning is semver.

## [Unreleased]

### Added

- **命令行入口（issue #117）**：`racket cli/main.rkt` 提供 `open`（解析 EPUB/PDF：标题、章节或页数、目录）、`annotations`（列出已保存的批注与书签，`--mode auto|central|sidecar`）、`export annotations --output <md>`（批注导出为 Markdown）、`operations`（agent 操作表）四个一次性命令，每条输出一个按键排序的 JSON 对象，退出码 0 成功 / 1 失败 / 2 用法错误；`--config-dir` 指定配置目录。CLI 不写批注库，与桌面实例可同时运行，`export` 目标落在批注库内会被拒绝。操作表真源 `racket/booklight/operations.rkt`，`docs/AGENT-OPERATIONS.md` 由它生成，CI 对漂移报错；契约测试 `racket/tests/cli-test.rkt`（固定夹具 `sample.epub`、新增 `sample.pdf`，golden 在 `racket/tests/golden/`）。AGENTS.md 交付表的 agent CLI 行由"不适用"改为实际入口。

### Fixed

- **在线更新链路修复并迁移到组件化契约**（rivet #271、glaze #259）：已发布的
  v0.1.0/v0.2.0 客户端实际上无法解析线上 feed —— 生产脚本手工拼装的 payload
  在每条 artifact 里泄漏了 `"signature": null`，而客户端 rivet 将其拒绝为未知
  字段，导致每次检查更新都以解析错误告终。发布流水线现在直接经
  `rivet/distribution` 组装并签名（`update-manifest` → `manifest->payload-bytes`
  → `write-signed-manifest`），与客户端运行同一套线格式校验与 Ed25519 代码，
  写盘后按客户端路径回读自检后才允许发布。feed 每个目标平台同时发布
  `"component": "app"` 条目（本版起客户端按 `#:component 'app` 选择）与省略
  component 键的遗留孪生条目，已在装场的 0.1.0/0.2.0（`#:component #f`）
  客户端仍能选中更新；rivet 的条目身份含 component，双条目合法。发布门禁
  `raco glaze verify-release-assets` 无法表达桥接 feed（组件-less 条目上
  `symbol->string` 直接崩溃、且把 app+孪生对同一物理文件的引用判为重复），
  换成 rivet 原生 `scripts/verify-release-assets.rkt`：保留签名/尺寸/
  摘要/单段文件名/固定 tag 等原有不变量，并新增桥接不变量（每目标恰一条
  `app`、至多一条孪生、孪生必须与 `app` 条目同文件同摘要）。CI 新增无密钥
  冒烟：用一次性密钥在临时根里完整跑通生产脚本与门禁（含损坏资产负例）。
  CI 与发布钉版同步升级：rivet `0db8b76…` → `cb4ce9b…`（组件化契约 +
  Waybill 0.4.4 传输委托主线，#544–#548），glaze `f23a404…` →
  `3d350ca…`。随之把更新测试的下载件服务从明文 HTTP 回环改为真实
  回环 TLS（自签 localhost 证书经 `#:trusted-ca-file` 注入传输层，与
  rivet 自家传输测试同构）——Waybill 对每一跳强制 HTTPS 与证书校验。

## [0.2.0] - 2026-11-30

The prototype's Agent task feature ships (#101, #92): human and agent share
one corpus, and every modification is a reviewed, reversible transaction.

### Added

- **Agent 任务 screen** (prototype `agent.html` is the contract): scoped
  session grants per sample document (read / annotate / page edits, granted
  separately), staged tasks (scope → search → resolve → proposals) with
  stop / take-over / resume, evidence cards with anchors (revision, page,
  normalized rect, exact quote), editable annotation proposals, page-direction
  proposals, batch review with one-time approval when write grants are
  missing, version-staleness blocking with proposal refresh, per-transaction
  undo, an audit trail and a JSON task-record export. Boundaries are declared
  in the UI per AGENT-INTERFACE.md §12: local sample corpus only, no MCP/CLI
  transport, no OCR, no external send, session-scoped state.
- Engine: `racket/booklight/agent.rkt` owns all agent state (grant lifecycle,
  phase thread, evidence, proposals, transactions with revision guards,
  audit) behind 17 typed RPCs; the web UI only renders snapshots and forwards
  intent. `rivet-schema.json` grows 34 → 51 RPCs; `glaze-schema.json`
  regenerated; `scripts/check-rpc-surface.py` and the schema gate pass.
- Settings gains「Agent 连接与权限」; the titlebar gains the Agent entry with
  the live task status. All strings cross the `shared/i18n` single source
  (new `ui.agent.*` / `backend.error.agent.*` keys, zh + en).
- `host/verify.rkt` gains a 9-step agent journey with pixel evidence
  (`.glaze/verify/booklight-host-agent.png`); `racket/tests/agent-test.rkt`
  covers the engine (grants, staged phases, staleness, undo, mid-task
  revocation, audit, export).

### Fixed

- The product page no longer renders the prototype's review canvas inside
  the real carrier window: the fake traffic lights, the rounded floating
  1180×760 window shell and the gradient backdrop are prototype-presentation
  only; the UI now fills the native window's client area (#101, user-visible
  defect found during real-window acceptance). Dark tokens move to
  `<html>`, so the body backdrop and the dialogs follow the app appearance
  (dialogs previously stayed light in dark mode). The S2 journey is
  unaffected; the review canvas remains in `design/prototype/` where it
  belongs.

### Changed

- Intel macOS is dropped: macOS is Apple silicon only, so releases no longer build or ship the `macos-x64` DMG and ZIP, and the update feed carries the arm64 package alone.
- Prototype alignment (#92 product-side): `host/web/app.css` drops its
  sub-12px copies to meet the shared 12px floor (`.tiny`, `.fpath`,
  `.side-item small`, `.aloc`, `.hint`, `.sg`, `.deck .cnt`, `.ccard .csrc`,
  `.ficon` 9px→12px at 38×46, `.rcard .acts .btn` 11px/24px→12px/28px);
  `#themeBtn`/`#sidebarBtn` use inline SVG line icons (icon = current theme,
  label = target theme) on the quiet `.iconbtn` base; the product surface
  gains `:focus-visible` outlines and honors `prefers-reduced-motion`, with
  the S5 journey smooth-scroll assertion branching on it. Tokens come from
  the shared.css contrast pass (#93: `--accent`, `--danger`, `--success`,
  new `--accent-contrast`) and reach the UI through the carrier装配.
- Prototype-side cleanup (declared in #101): `research.html` drops the stale
  付费层 pill and title; the app shell's reading demo defaults align to the
  contract (17px / 608px); AGENT-INTERFACE.md's commercial sentence reflects
  the 2026-11-18 quality-first decision; shared.css header records the
  deliberate drift from the retired native-host mirror.

## [0.1.0] - 2026-11-23

Version line restarted at 0.1.0 with the glaze carrier (#75 S6). The native
macOS / Windows / Linux host legs are retired; every platform now ships the
single web UI on the glaze carrier as portable archives (macOS/Windows zip,
Linux tar.gz + Flatpak bundle), signed by `raco glaze manifest-sign` and
verified by the shipped updater. All prior releases and tags were removed;
0.1.0 is the first published release of the new line.

### Changed

- Release pipeline is glaze-only (#75 S6): `ci.yml` runs the contract gate
  plus the Racket engine tests; `release.yml` builds the five portable
  archives, the Linux Flatpak bundles, `SHA256SUMS` and the signed
  `update-manifest.json` (`scripts/make-update-manifest.sh`, key-id
  `booklight-2026-11`). `scripts/check-release-version.sh` aligns VERSION ==
  `app/version.rkt` == CHANGELOG (the retired `rivet.rktd` is gone).
- Published-upgrade qualification (#75 S6):
  `.github/workflows/upgrade-qualification.yml` +
  `scripts/qualification/upgrade-qualification.rkt` install the previous
  published release, drive its shipped updater against the live signed feed,
  overlay the N+1 tarball, boot both versions headlessly, execute the
  rollback and refuse a one-byte-tampered feed; evidence uploads per arch.
- Flatpak bundle rides the glaze portable tree (#75 S6): `command: booklight`
  through `flatpak/booklight.sh`, payload `bin/` + `lib/` (public/ assembled
  at runtime), desktop `Exec=booklight`.

### Removed

- Native host legs and their acceptance/e2e scaffolding (#75 S6):
  `macos-host/`, `windows/`, `linux/`, `rivet.rktd`, `rivet-acceptance.rktd`,
  the SwiftUI/AppImage acceptance workflows and `scripts/gen-*-strings.mjs`,
  `scripts/acceptance/`, `scripts/e2e/`. The web UI on the glaze carrier is
  the only surface; `scripts/locate-zlib.ps1` moves to `scripts/` for the
  Windows release build.

### Added

- Reading-quality pixel evidence (#75 S5): real-window stage asserts the
  reading typography against the kept contract at runtime — 608px measure
  with 40px top padding, Georgia/Source Han Serif stack at 17px/1.9 justified,
  citeblock 15px/1.8 with 3px rule at .88 opacity, paper/sepia/night
  backgrounds and inks equal to the `shared.css` reading tokens, font scale
  permille applied to computed px, highlight ink equal to `--hl-yellow` at
  0.45 opacity, underline ink equal to `--accent`, per-line selection→ink
  IoU ≥ 0.8, stable measure across chapters with no horizontal overflow, and
  smooth scroll feel — then leaves the sepia prose on screen for the capture
  (`booklight-host-s5.png`).
- Welcome drop-mask (#75 S5): drag-over overlay with the kept `ui.drop` /
  `ui.welcome.drop-open` strings; dropping a PDF/EPUB stages its bytes through
  the carrier scratch dir and opens it. Pixel-evidence stage
  (`booklight-host-drop.png`) leaves the mask over the library and proves the
  drop actually opens the document.
- Settings / research workbench / AI inspector (#75 S4): native-grouped
  settings form (provider presets, base URL, model + suggested models, API key
  save, connection test, reading theme / view mode / target language / UI
  language, annotation sidecar) over `get-settings` / `save-settings` /
  `save-reading-prefs` / `set-locale` / `save-api-key` / `test-connection` /
  `list-presets`; cross-document research workbench searching open documents
  in place (EPUB per chapter, PDF per page via pdf.js text content) with
  jump-to-source, copy-citation and a citation deck persisted as `cite`
  annotations; AI inspector (chat / summarize / translate tabs, selection /
  page / document scope) with the mandatory pre-send review sheet
  (`preview-ai-send`) and streamed answers over the carrier SSE bus
  (`stream-chunk` / `stream-done` / `stream-error`, `stop-stream`). Strings
  reuse the kept `shared/i18n` keys; surfaces mirror `settings.html` /
  `research.html` / `ai.html`. Real-window verify adds 8 S4 journey steps
  (29 total) plus a research pixel-evidence stage.
- Production PDF surface (#75 S3): pdf.js text layer + native selection mapped
  to PDF user-space rects; SelectionBar (three highlight colors, underline,
  strike, copy) persisting through the kept annotation store (sidecar/central,
  recovery retry); PendingEditBar for page surgery previews (rotate / delete /
  insert-blank / append / bake) with undo / discard / explicit save-as — the
  source is never overwritten implicitly; extract exports via save-as. Edit
  previews chain through carrier-managed scratch files so the kept pdfdoc
  domain core stays the only page-surgery implementation. Atomic save
  (`api/host/write`) + native save panel; real-window verify adds 8 S3 journey
  steps plus a pixel-evidence stage (highlight ink + pending bar on screen).
- Product web UI (#75 S2): library / welcome with file-first recents, reader
  chrome (titlebar, document tabs, sidebar 目录/批注 tabs, statusbar) and the
  EPUB surface (toc, chapter prose, chapter nav, reading theme + font scale)
  on the kept CSS contract (`design/prototype/shared.css` tokens served
  single-source; typography mirrors `reading.html` / `welcome.html`). PDF
  rides the S0-verified pdf.js render-only layer; page surgery and
  selection / pending-edit bars remain S3. Strings come from the
  `shared/i18n` single source via `api/host/i18n`; native open panel via
  glaze `make-dialog-routes`; read-only render bytes via `api/host/file`
  under a named capability. Real-window verify now runs the S1 probe journey
  plus a 13-step S2 product journey (`host/verify.rkt`).
- Glaze carrier (#75 S1): `host/` drives the kept rivet backend over
  in-process RVT1 through `rivet/bridge` (upstream extraction
  turlamai/rivet#493, glaze#159) and exposes all 34 RPCs 1:1 as typed glaze
  routes; `glaze-schema.json` baseline + `scripts/check-rpc-surface.py`
  gate; harness probe page + real-window verify on four platforms
  (`.github/workflows/host-ci.yml`). Bytes ride base64 strings at the JSON
  boundary; the product web UI lands in S2.

## [0.12.0] - 2026-11-19

### Added

- Multi-document research workbench on macOS, Windows and Linux (issues
  #56, #57): local search across open and recent documents, jump back to
  the exact source page/chapter, copy formatted citations and pin passages
  to a citation deck. Pinned citations are ordinary `cite` annotations on
  the source document and follow the same save/recovery contract. Ships
  free per the 2026-11-18 owner decision — no paid tier, no checkout.
  macOS opens a dedicated window from Tools (Option-Command-R); Windows
  and Linux use the Tools menu with Ctrl+Alt+R (new Windows accelerator).

### Changed

- EPUB reading typography is now identical on all three hosts: the
  Windows and Linux body size moves from 16 px to the prototype's 17 px
  (× user scale, 1.9 line height); macOS already matched. docs/DESIGN.md
  and design/DESIGN.md record the resolved contract (issue #58).
- User guides, READMEs and the product site describe the shipped product:
  the research workbench is documented in both languages, pricing-era
  "not delivered" claims are gone, the macOS note reflects the release
  pipeline's Developer ID signing + notarization, and links to the
  retired PRICING documents point at the 2026-11-18 non-commercial
  decision instead.
- The Linux x64 release leg builds on ubuntu-latest again (issue #64);
  the release Rivet pin carries the rpm 4.19 packaging fixes.

### Fixed

- The updater's Linux install-flavor probe recognizes Booklight package
  installs under `/opt/booklight`; the legacy `/opt/pdfgist` prefix is
  still accepted for old PDFGist debs.
- Re-injecting EPUB annotations skips citation entries, so research pins
  never render as reader highlights.

### Removed

- The retired bookshelf RPC surface (`library-import`, `get-library`,
  `library-remove`, `library-relink`, `library-scan`,
  `library-collection-create`, `library-collection-delete`,
  `library-book-collection`, `library-collections`) now that the
  three-host client sync and packaged acceptance are complete (issue
  #63). Old clients receive a clean "unknown RPC" error; existing
  `library.json` files and user documents are never touched.
- Internal-only exports of the llm module (`chat-completions-url`,
  `models-url`, `max-sse-line-bytes`, `default-connect-timeout-seconds`,
  `list-models-timeout-seconds`, `messages->jsexpr`); behavior unchanged.
- macOS brand leftovers: `GistPDFView` is now `BooklightPDFView` and
  `LibraryView.swift` is `FileWelcomeView.swift` (issue #63).

## [0.11.0] - 2026-11-18

### Changed

- The updater now runs on `rivet/distribution`'s managed `make-updater` state
  machine: candidate selection, the download worker, the stall/total
  watchdog, cancellation and the terminal state are shared family code.
  Booklight supplies its key, feed, staging path and the AppImage in-place
  swap through `#:destination`/`#:after-download`. The `update-state` wire
  shape is unchanged.
- Linux AppImage updates now select the **signed** AppImage artifact from
  the update manifest (the feed gained `appimage` entries for both
  architectures) instead of downloading a sibling `.AppImage` and trusting
  its detached `.sha256` sidecar. The sidecar is still published for manual
  verification, but updates no longer depend on it.
- Reader surfaces align with the design prototype on all three platforms
  (issue #56): EPUB body typography locks the contract measure (~608 px,
  justified, 1.9 line height) with the theme-aware cite-block rule,
  selection wash and prototype highlighter alphas; a floating selection
  bar offers three-color highlight / underline / strike / copy / AI over
  the selection with every action routed to the host; AI answer cards pin
  the excerpt's source page/chapter at send time and a tap on the cite
  chip jumps back to the source; unsaved PDF page edits show a persistent
  banner with Save As / Discard exits next to the native edited marker;
  the welcome surface gains a drag-hover state and the features line.

### Fixed

- An AppImage download reserves a unique staging name without leaving a
  pre-created empty file beside the running image; a failed verification no
  longer strands that file (the managed downloader cleans only its own
  `.partial`).
- Switching the provider preset now carries the preset endpoint and default
  model into Base URL and Model. The Windows handler compared the new
  ComboBox selection against itself and always returned early, so no switch
  ever updated the fields; the Linux pane kept its tracked preset id across
  settings re-syncs, so re-selecting the same preset was ignored and the
  per-preset stash could record another preset's fields. macOS already
  followed. Packaged acceptance on all three hosts now switches the preset
  and asserts Base URL/Model follow, including after the pane reloads or
  re-syncs stored settings.
- The sepia reading theme no longer silently falls back to an unstyled
  page on Windows and Linux: the reading-surface resolution already
  produced "sepia", but the page CSS and (on Linux) the settings selector
  never carried it.
- The macOS accessibility drivers no longer overflow the stack on cyclic
  accessibility trees; the Linux and Windows close-guard journeys anchor
  dialog detection to the modal itself so the persistent pending-edits
  banner cannot be mistaken for the dialog.

## [0.10.0] - 2026-11-09

### Removed

- Read-aloud and split view are gone from all three hosts. Both carried
  separate macOS, Windows and Linux implementations and preferences while
  sitting outside the core open/read/annotate/export loop.

### Security

- macOS Keychain writes now feed the password and its confirmation to the
  system `security` tool on stdin. The API key no longer appears in the
  process argument vector, shell history or any temporary file.

### Changed

- Windows and Linux now use the same welcome, reader, sidebar, annotation and
  settings information architecture as macOS while keeping their native
  WinUI/Fluent and GTK/Adwaita chrome. Windows moves Forms into the left
  sidebar, adopts a four-mode icon switcher, a two-column welcome and a
  grouped command row; Linux adopts the two-column welcome with a product
  mark and recent-file rows. Terms, ordering and shortcut semantics stay
  shared across the three hosts.
- Settings is now an app-level surface on all three hosts: the macOS Settings
  scene, the Windows gear-opened dialog and the Linux gear-opened window. The
  AI inspector keeps only Translate / Summarize / Chat, so the entry and the
  navigation model match instead of hiding Settings in a fourth AI tab.

### Tests

- Packaged macOS, Windows and Linux journeys now open the app-level Settings
  surface and assert the provider section, so the settings entry is covered
  by the same native accessibility evidence as reading and annotations.
- Linux's welcome uses a wrapping flow box: two columns when the window is
  wide enough, one column on narrow windows, instead of clipping fixed-width
  columns.

## [0.9.0] - 2026-11-04

### Added

- File-first product model: Booklight opens PDF and EPUB files in place
  from File > Open, drag-and-drop or the system file association, and
  remembers recent paths. The managed book catalog, cover library,
  reading-time tracking, goals and streaks are gone; existing
  `library.json` files are left untouched on disk and are no longer read
  or created.
- AI send review on macOS, Windows and Linux: before a translation,
  summary or chat request starts, a native dialog shows the exact action,
  scope (selection/page/chapter/document) and the precise Unicode
  character counts that will leave the machine; cancelling preserves the
  typed question and conversation, and no provider is contacted for the
  preview.
- Unsaved-PDF close guard on all three platforms: closing a window, tab
  or the application with in-memory page edits raises a
  Save As / Discard / Cancel dialog; Cancel keeps the document open and
  dirty, Save As writes only to an explicitly chosen destination, and the
  source file is never silently replaced. The Discard button carries the
  save-panel-convention Command+D shortcut on macOS.
- Multiple EPUB documents on Windows: each EPUB opens in its own native
  tab with independent chapter state and annotations; switching and
  closing tabs never replaces another book or leaks state across
  documents.
- Rotation shortcut: Tools > Rotate Page answers Command+R on macOS and
  Linux.
- Branded title-bar icon on Windows: the packaged executable's group
  icon is surfaced in the WinUI title bar instead of the generic
  placeholder.
- Recoverable annotation persistence on macOS, Windows and Linux. Booklight
  now stages an atomic app-owned recovery copy before replacing the selected
  central or sidecar store, restores a newer pending copy on reopen, and
  exposes saving, recovered and failed states in the native Notes pane with
  explicit retry and export actions.

### Changed

- Annotation save failures are no longer treated as success, and application
  shutdown flushes live PDF and EPUB annotation documents before the backend
  stops. Sidecars use the documented `.booklight.json` name while legacy
  `.pdfgist.json` files remain readable.

### Removed

- The Books-style home: shelf, catalog import, covers, reading-time
  ledger and goals are removed from all three hosts together with the
  library RPC surface behind the scenes. Recent original paths replace
  the bookshelf as the way back to a document.

## [0.8.0] - 2026-10-22

### Added

- **The outline follows you.** The outline's active entry — the deepest
  item at or before the current page, or the current chapter for EPUB —
  is highlighted and gently scrolled into view as the reading position
  changes, on all three platforms.
- **Sepia.** A third page surface (deep cream parchment) between paper
  and night; existing palettes untouched.
- **Night inverts PDF page content on macOS.** Windows and Linux already
  ran a PDF.js-style negative filter inside their PDFium pipelines; the
  macOS leg uses a custom PDFPage drawing a difference-blend pass, with
  the document re-opened in place (position, zoom, annotations kept).
- **EPUB annotations.** Selections anchor by chapter + character offsets
  (backward-compatible optional `anchor` in the annotations format —
  PDF files stay byte-identical), render as multi-segment marks in the
  page, and surface in the notes sidebar with the annotate-selection
  row (three highlight colors, underline, strike), one-step undo and
  the Markdown digest export.

### Documented boundaries

- The UI language switch keeps its relaunch-to-apply contract: a live
  switch would mean rebuilding both the WinUI and GTK window trees;
  the reasoning is recorded in docs/UX-BENCHMARKS.md.

## [0.7.0] - 2026-10-22

### Added

- **One-step undo for annotation deletes.** Deleting an annotation now
  shows a five-second 撤销 banner on every platform (taskly-benchmark
  interaction). Deletion still persists immediately; undo re-inserts the
  annotation at its old position and persists again. A new delete
  re-stages the window, switching documents dismisses it.

## [0.6.0] - 2026-10-22

### Added

- **Annotation export.** The notes pane gains 导出批注…: the domain core
  renders your highlights, underlines, strikes and notes — plus a
  bookmarks section — as a Markdown digest you keep beside the book.
  Pages ascend, content stays verbatim, and what lands in the file is
  exactly what the pane shows (unsaved edits included). Labels follow
  the interface language.

## [0.5.0] - 2026-10-22

### Added

- **Reading themes on every desktop.** The reader page surface is now a
  setting: paper / night, independent of the app chrome, with "system"
  following the app appearance. EPUB pages re-theme live and the PDF page
  canvas follows; the EPUB font scale (A+/A-/reset) persists through the
  settings store and every reopened book starts where you left the type.
- **Collection management completes itself.** Collections can now be
  deleted on all three platforms (macOS context menu, Windows context
  flyout, Linux right-click popover — one confirmation, books stay), and
  empty collections are finally visible: a new `library-collections` RPC
  feeds each sidebar the shelf's own stored list.
- **Reading Now.** A first-class smart view (opened but not finished) in
  the shelf sidebar on all three platforms.
- **Read aloud is configurable.** TTS gains a voice picker and speaking
  rate (0.5x–3.0x), persisted per host; Linux maps the rate onto
  speech-dispatcher.
- **UI language override on Windows and Linux.** The mac host's in-app
  中文/English switch reaches the other two hosts (applies on relaunch) —
  zh readers on an English system are no longer stuck.
- **Keyboard paging everywhere.** Windows catches up with PageUp/PageDown
  page flips; the EPUB zoom reset now exists on all three platforms.

### Changed

- The release pipeline refuses to publish without a signed update
  manifest (a warning became a hard gate, taskly-parity).
- The update contract is documented (shared/spec/UPDATE.md), and
  docs/UX-BENCHMARKS.md starts the booklight design-benchmark ledger.

## [0.4.0] - 2026-10-20

### Added

- **Complete EPUB shelf metadata.** EPUB imports now extract both cover art
  and `dc:creator` author metadata in the shared Racket domain core, so the
  macOS, Windows and Linux shelves stay consistent without host-side parsing.
- **Packaged product acceptance on every desktop platform.** CI now opens the
  sample EPUB through the real RVT1 backend in packaged macOS, Windows and
  Linux apps and verifies the parsed title and table of contents through each
  native accessibility tree.

### Changed

- Rivet is pinned to v0.12.0 for the build, packaging and acceptance toolchain.

### Fixed

- Linux defers startup file-open requests until the backend is ready.
- EPUB titles and outlines now propagate reliably through all three native
  hosts, including explicit WinUI reader-tab tracking and GTK sidebar timing.

## [0.3.0] - 2026-10-17

### Added

- **The reading timer returns — live.** The Books-style reading home
  ships on all three platforms: a per-second timer (mm:ss) toward a
  20-minute daily goal on a semicircular gauge, a weekday streak row
  (a day counts after a full minute), a black continue-reading pill
  that opens your last book, and a toolbar mini-ring tracking today's
  progress. Reading minutes accrue only while a reader window is
  focused, and stay device-local by design.

### Fixed

- Linux: the legacy watermark dialog sent opacity in the wrong unit
  (×10 instead of ×1000) — the same fix the newer sheet already had.

## [0.2.0] - 2026-10-17

### Added

- **The Books home layout on all three platforms** — a source-list
  sidebar (home / smart groups: want-to-read, finished, PDF, EPUB /
  my collections with creation) over a home digest (continue-reading
  and recently-added cover strips) or the cover grid for the selected
  scope. Closing the last book returns to the shelf.
- **Tools menu, all platforms**: watermark baking (text / size /
  opacity), export the current page as an image, export the document
  text as .txt — alongside page surgery and AcroForm filling.
- **Interface language setting** (follow system / 中文 / English).

### Changed

- **All-white reading chrome** — every surface uses Apple semantic
  colors; the terracotta accent is reserved for interactive elements.
  Dark mode follows the system.
- The reading timer from the early shelf build is gone — not this
  product's story.

### Fixed

- Windows: the update flow can no longer wedge the app (poller rides
  out transient RPC errors; installs only end the old process after
  the new one is confirmed running); SIGTERM works again.

## [0.1.0] - 2026-10-16

The first release of **Booklight** — the reading-first rebuild of what
briefly existed as PDFGist (its release history was retired with the old
identity; the shelf imports those books on first launch).

### Added

- **The shelf** — launch straight into your bookshelf: cover grid with
  reading progress, collections, search, and import that references your
  files in place (books are never copied; the shelf file is a single
  documented, stable `library.json` you can keep in your sync drive —
  see [DATA-FORMAT](shared/spec/DATA-FORMAT.md)).
- **Reading** — tabbed PDF (continuous scroll, two-page book view, zoom /
  fit-width, thumbnails, outline, full-text search) and EPUB (reflowable
  serif typography, chapter TOC, whole-book search) on macOS, Windows and
  Linux; continue-reading everywhere.
- **AI at your elbow** — selection translation, page / document summaries,
  and document chat, all streamed, all pointed at the provider you choose
  (GLM, DeepSeek, Kimi, Qwen, Doubao, SiliconFlow, Ollama, or any
  OpenAI-compatible endpoint). Your key stays on your machine.
- **Annotations** — three-color highlights, underline, strikeout, notes
  and bookmarks stored beside each book (sidecar JSON) or in the central
  store, ready for cloud-drive sync; byte-compatible across all three
  hosts.
- **Light editing** — a dedicated Tools menu: rotate, insert blank page,
  delete, extract, merge (in-memory; source files untouched) and AcroForm
  filling with export of the filled copy.
- **Comforts** — text-to-speech, printing, split view, password-protected
  PDFs, drag-and-drop import, interface language (follow system / 中文 /
  English), localized system chrome.
- **Signed self-updates on all three platforms** — Ed25519-verified
  manifest, SHA-256-checked download, installs only on your click.

### Local-first data

Books stay in your folders and sync drives; progress and annotations ride
beside each book in sidecars; the shelf is one documented file. No
account, no telemetry — see [DATA-FORMAT](shared/spec/DATA-FORMAT.md).
