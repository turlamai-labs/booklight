// Booklight product web UI (#75 S2): library, reader chrome/tabs, EPUB
// surface; PDF rides the S0-verified pdf.js render-only layer (page surgery
// and selection/pending-edit bars land in S3). All business goes through the
// typed RPC surface; strings come from the shared/i18n single source served
// by the carrier; tokens come from shared.css. No business logic here.
"use strict";

const $ = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => [...r.querySelectorAll(s)];
const params = new URLSearchParams(location.search);
const e2e = params.get("e2e") === "1";

let I18N = { zh: {}, en: {} };
let lang = localStorage.getItem("booklight-lang") || "zh";
const appThemeMedia = window.matchMedia("(prefers-color-scheme: dark)");
function loadAppThemePreference() {
  try {
    const value = localStorage.getItem("booklight-theme");
    return value === "dark" || value === "light" ? value : null;
  } catch { return null; }
}
let appThemePreference = loadAppThemePreference();
function resolveAppTheme() {
  return appThemePreference || (appThemeMedia.matches ? "dark" : "light");
}
let appTheme = resolveAppTheme();
let settings = null;
let docs = [];            // open documents: {path, kind, title, view, chapter, page}
let active = null;        // active doc
let sideTab = "toc";
let sideVisible = true;
let readTheme = "system";
let fontPermille = 1000;
let pdfjsReady = null;

function t(key, ...args) {
  let s = (I18N[lang] && I18N[lang][key]) || (I18N.zh && I18N.zh[key]) || key;
  args.forEach((a, i) => { s = s.split("{" + i + "}").join(String(a)); });
  return s;
}
function esc(s) {
  return String(s ?? "").replace(/[&<>"']/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}
function b64ToBytes(b64) {
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}
function b64ToText(b64) { return new TextDecoder("utf-8").decode(b64ToBytes(b64)); }
function fileName(p) { return p.split(/[\\/]/).pop(); }
function dirName(p) { const i = Math.max(p.lastIndexOf("/"), p.lastIndexOf("\\")); return i < 0 ? "" : p.slice(0, i + 1); }
function kindOf(p) { return /\.epub$/i.test(p) ? "epub" : "pdf"; }

async function rpc(name, args) {
  const t0 = performance.now();
  try {
    const res = await fetch("/api/rpc/" + name, {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify(args || {}),
      // e2e stages must fail loudly instead of hanging forever
      signal: e2e ? AbortSignal.timeout(30000) : undefined,
    });
    const text = await res.text();
    let json = null; try { json = JSON.parse(text); } catch (_) {}
    if (!res.ok) {
      const msg = (json && (json.error || json.message)) || text || ("HTTP " + res.status);
      throw new Error(msg);
    }
    return json;
  } finally {
    if (e2e) {
      (window.__rpcLog = window.__rpcLog || []).push(name + ":" + Math.round(performance.now() - t0) + "ms");
    }
  }
}
async function post(path, body) {
  const res = await fetch(path, {
    method: "POST", headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body || {}),
  });
  return { status: res.status, json: await res.json().catch(() => null) };
}
async function getJson(path) {
  const res = await fetch(path);
  return { status: res.status, json: await res.json().catch(() => null) };
}

function announce(msg) {
  $("#live").textContent = msg;
  const n = $("#toast"); n.textContent = msg; n.hidden = false;
  clearTimeout(announce._t); announce._t = setTimeout(() => { n.hidden = true; }, 3500);
}
function applyI18n() {
  document.documentElement.lang = lang === "zh" ? "zh" : "en";
  $$("[data-i18n]").forEach(el => { el.textContent = t(el.dataset.i18n); });
  $$("[data-i18n-title]").forEach(el => { el.title = t(el.dataset.i18nTitle); });
  $$("[data-i18n-ph]").forEach(el => { el.placeholder = t(el.dataset.i18nPh); });
  $("#prevChapter").textContent = t("ui.menu.prev-page");
  $("#nextChapter").textContent = t("ui.menu.next-page");
  $("#fontLabel").textContent = Math.round(fontPermille / 10) + "%";
}
// R1: the icon shows the theme you are in; the name is the theme a click switches to.
const THEME_ICONS = {
  light: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M15.5 12a3.5 3.5 0 1 1-7 0 3.5 3.5 0 0 1 7 0M12 2.5v2M12 19.5v2M4.6 4.6 6 6M18 18l1.4 1.4M2.5 12h2M19.5 12h2M4.6 19.4 6 18M18 6l1.4-1.4"/></svg>',
  dark: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M20 15.2A8.2 8.2 0 0 1 8.8 4a8.4 8.4 0 1 0 11.2 11.2Z"/></svg>'
};
function applyTheme() {
  // dark tokens live on the documentElement: the body backdrop and the
  // dialogs (siblings of #app) must follow the app appearance too
  document.documentElement.classList.toggle("dark", appTheme === "dark");
  const themeLabel = appTheme === "dark" ? t("ui.toolbar.theme-light") : t("ui.toolbar.theme-dark");
  $("#themeBtn").title = themeLabel;
  $("#themeBtn").setAttribute("aria-label", themeLabel);
  $("#themeBtn").innerHTML = THEME_ICONS[appTheme] || THEME_ICONS.light;
  const r = $("#reader");
  r.className = "reader " + (readTheme === "system" ? "system" : readTheme);
  r.style.setProperty("--read-size", (17 * fontPermille / 1000) + "px");
}

// ---- library -------------------------------------------------------------
function renderLibrary() {
  $("#view-library").hidden = false;
  $("#view-reader").hidden = true;
  $("#view-settings").hidden = true;
  $("#view-research").hidden = true;
  $("#inspector").hidden = true;
  $("#aiBtn").hidden = true;
  $("#tabbar").hidden = docs.length === 0;
  $("#docTitle").textContent = t("app.name");
  $("#docSub").textContent = "";
  $("#sidebar").hidden = true;
  const rec = (settings && settings.recent) || [];
  const list = $("#recList");
  list.innerHTML = "";
  if (!rec.length) {
    list.innerHTML = '<div class="empty"><div class="et"></div><div class="eh"></div></div>';
    $(".et", list).textContent = t("ui.welcome.no-recent");
    $(".eh", list).textContent = t("ui.welcome.no-recent-hint");
  } else {
    rec.forEach(r => {
      const b = document.createElement("button");
      b.className = "rrow"; b.dataset.path = r.path;
      b.innerHTML = '<span class="ficon"></span><span class="fmeta"><span class="fname"></span><span class="fpath"></span></span><span class="resume"></span><span class="chev">›</span>';
      $(".ficon", b).textContent = kindOf(r.path).toUpperCase();
      $(".fname", b).textContent = fileName(r.path);
      $(".fpath", b).textContent = dirName(r.path);
      $(".resume", b).textContent = kindOf(r.path) === "epub" ? t("ui.epub.chapter-n", r.page) : t("ui.welcome.resume", r.page);
      b.addEventListener("click", () => openPath(r.path));
      list.appendChild(b);
    });
  }
  $("#statusText").textContent = t("app.name");
  $("#statusSave").textContent = "";
}

// ---- tabs ----------------------------------------------------------------
function renderTabs() {
  const bar = $("#tabbar");
  bar.hidden = docs.length === 0;
  bar.innerHTML = "";
  docs.forEach(d => {
    const el = document.createElement("div");
    el.className = "doctab" + (d === active ? " active" : "");
    el.innerHTML = '<span class="tl"></span><button class="x" aria-label="' + esc(t("ui.menu.close-tab")) + '">✕</button>';
    $(".tl", el).textContent = d.title || fileName(d.path);
    el.addEventListener("click", e => { if (!e.target.closest(".x")) { active = d; renderReader(); } });
    $(".x", el).addEventListener("click", e => { e.stopPropagation(); closeDoc(d); });
    bar.appendChild(el);
  });
}
function closeDoc(d) {
  if (d.editBusy || d.annotationSave) return announce(t("ui.notes.save-pending"));
  if (d.recoveryPending) { announce(t("ui.notes.recovery-pending")); return; }
  if (d.dirty) { announce(t("ui.pdf.pending-body")); return; }
  hideSelbar();
  docs = docs.filter(x => x !== d);
  if (active === d) active = docs[docs.length - 1] || null;
  if (active) renderReader(); else renderLibrary();
}

// ---- open ----------------------------------------------------------------
async function openViaDialog() {
  const r = await post("/api/dialog/open", {
    title: t("ui.dialog.open"),
    filters: [[t("ui.filter.documents"), "*.epub", "*.pdf"]],
  });
  const p = r.json && r.json.path;
  if (p) await openPath(p);
}
async function openPath(p) {
  const kind = kindOf(p);
  try {
    let d = docs.find(x => x.path === p);
    if (!d) {
      d = { path: p, kind, title: fileName(p), chapter: 1, page: 1, view: null };
      if (kind === "epub") {
        d.view = await rpc("epub-open", { path: p });
        d.title = d.view.title || fileName(p);
        const rec = (settings && settings.recent || []).find(x => x.path === p);
        d.chapter = rec ? Math.max(1, rec.page) : 1;
      } else {
        const bytes = await post("/api/host/file", { path: p });
        if (!bytes.json || !bytes.json.data) throw new Error(t("ui.open-failed", p));
        d.bytes = b64ToBytes(bytes.json.data);
        d.originalBytes = d.bytes;
        d.undo = []; d.dirty = false;
        d.annotations = []; d.bookmarks = [];
      }
      docs.push(d);
    }
    hideSelbar();
    active = d;
    if (kind === "pdf" && !d.annotationsLoaded) await loadAnnotations(d);
    await rpc("update-recents", { path: p, page: kind === "epub" ? d.chapter : d.page, scrollRatioScaled: 0 });
    settings = await rpc("get-settings", {});
    await renderReader();
  } catch (err) {
    announce(kind === "epub" ? t("ui.epub.open-failed", err.message) : t("ui.open-failed", err.message));
  }
}

// ---- reader --------------------------------------------------------------
let readerRenderVersion = 0;
async function renderReader() {
  if (!active) return renderLibrary();
  const d = active;
  $("#statusSave").textContent = d.annotationSave ? t("ui.notes.save-pending") : d.recoveryPending ? t("ui.notes.recovery-pending") : "";
  const version = ++readerRenderVersion;
  const current = () => active === d && version === readerRenderVersion && !$("#view-reader").hidden;
  hideSelbar();
  d.shell = null;
  $("#prose").innerHTML = "";
  $("#pdfMenuBtn").hidden = true;
  $("#view-library").hidden = true;
  $("#view-reader").hidden = false;
  $("#view-settings").hidden = true;
  $("#view-research").hidden = true;
  $("#aiBtn").hidden = false;
  $("#sidebar").hidden = !sideVisible;
  renderTabs();
  $("#docTitle").textContent = active.title;
  if (active.kind === "epub") {
    $("#docSub").textContent = t("ui.viewer.epub-subtitle", active.chapter, active.view.chapters);
    $("#chapterStatus").textContent = t("ui.viewer.chapter-status", active.chapter, active.view.chapters);
    $("#prevChapter").disabled = active.chapter <= 1;
    $("#nextChapter").disabled = active.chapter >= active.view.chapters;
    $("#readTheme").disabled = false; $("#fontMinus").disabled = false; $("#fontPlus").disabled = false;
    $("#pdfMenuBtn").hidden = true; $("#pendingbar").hidden = true; hideSelbar();
    await renderChapter(d, current);
  } else {
    $("#docSub").textContent = t("ui.viewer.pdf-info", active.pageCount || "…");
    $("#chapterStatus").textContent = t("ui.viewer.page-status", active.page, active.pageCount || 0);
    $("#prevChapter").disabled = active.page <= 1;
    $("#nextChapter").disabled = active.page >= (active.pageCount || 1);
    $("#readTheme").disabled = true; $("#fontMinus").disabled = true; $("#fontPlus").disabled = true;
    await renderPdf(d, current);
  }
  if (!current()) return;
  renderSide();
  applyTheme();
}
async function renderChapter(d, current) {
  const chapter = d.chapter;
  const html = await rpc("epub-chapter-html", { path: d.path, index: chapter });
  if (!current() || d.chapter !== chapter) return;
  const doc = new DOMParser().parseFromString(b64ToText(html), "text/html");
  doc.querySelectorAll("script,style,link,iframe,object").forEach(n => n.remove());
  const prose = $("#prose");
  prose.innerHTML = "";
  [...doc.body.childNodes].forEach(n => prose.appendChild(document.importNode(n, true)));
  $("#reader").scrollTop = 0;
}
const PDF_FONTS = { cMapUrl: "/pdfjs/cmaps/", cMapPacked: true, standardFontDataUrl: "/pdfjs/standard_fonts/" };
async function ensurePdfjs() {
  if (pdfjsReady) return pdfjsReady;
  pdfjsReady = new Promise((resolve, reject) => {
    const s = document.createElement("script");
    s.src = "/pdfjs/legacy/build/pdf.min.js";
    s.onload = () => {
      window.pdfjsLib.GlobalWorkerOptions.workerSrc = "/pdfjs/legacy/build/pdf.worker.min.js";
      resolve(window.pdfjsLib);
    };
    s.onerror = () => reject(new Error("pdf.js load failed"));
    document.head.appendChild(s);
  });
  return pdfjsReady;
}
function bytesToB64(bytes) {
  let bin = "";
  for (let i = 0; i < bytes.length; i += 0x8000)
    bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
  return btoa(bin);
}
// PDF user-space (points, bottom-left, unrotated) <-> viewport px.
function rectToPdf(viewport, r, base) {
  const [x1, y1] = viewport.convertToPdfPoint(r.left - base.left, r.bottom - base.top);
  const [x2, y2] = viewport.convertToPdfPoint(r.right - base.left, r.top - base.top);
  return { x: Math.min(x1, x2), y: Math.min(y1, y2), width: Math.abs(x2 - x1), height: Math.abs(y2 - y1) };
}
function rectToView(viewport, r) {
  const [x1, y1] = viewport.convertToViewportPoint(r.x, r.y);
  const [x2, y2] = viewport.convertToViewportPoint(r.x + r.width, r.y + r.height);
  return { left: Math.min(x1, x2), top: Math.min(y1, y2), width: Math.abs(x2 - x1), height: Math.abs(y2 - y1) };
}
async function renderPdf(d, current) {
  const bytes = d.bytes;
  const pageNumber = d.page;
  const valid = () => current() && d.bytes === bytes && d.page === pageNumber;
  const lib = await ensurePdfjs();
  if (!valid()) return;
  if (!d.pdf) {
    const pdf = await lib.getDocument(Object.assign({ data: bytes.slice(0) }, PDF_FONTS)).promise;
    if (!valid()) { await pdf.destroy(); return; }
    d.pdf = pdf;
    d.pageCount = pdf.numPages;
  }
  const page = await d.pdf.getPage(pageNumber);
  if (!valid()) return;
  const viewport = page.getViewport({ scale: 1.5 });
  const prose = $("#prose");
  prose.innerHTML = "";
  const wrap = document.createElement("div");
  wrap.className = "pdf-page";
  wrap.style.width = viewport.width + "px";
  const canvas = document.createElement("canvas");
  canvas.width = viewport.width; canvas.height = viewport.height;
  canvas.style.width = viewport.width + "px"; canvas.style.height = viewport.height + "px";
  const tl = document.createElement("div");
  tl.className = "textLayer";
  tl.style.width = viewport.width + "px"; tl.style.height = viewport.height + "px";
  tl.style.setProperty("--scale-factor", viewport.scale);
  const hl = document.createElement("div");
  hl.className = "hl-layer";
  wrap.append(canvas, tl, hl);
  prose.appendChild(wrap);
  await Promise.all([
    page.render({ canvasContext: canvas.getContext("2d"), viewport }).promise,
    lib.renderTextLayer({ textContentSource: page.streamTextContent(), container: tl, viewport }).promise,
  ]);
  if (!valid()) return;
  d.shell = { wrap, canvas, tl, hl, viewport, page };
  paintAnnotations();
  $("#docSub").textContent = t("ui.viewer.pdf-info", active.pageCount);
  $("#chapterStatus").textContent = t("ui.viewer.page-status", active.page, active.pageCount);
  $("#nextChapter").disabled = active.page >= active.pageCount;
  $("#pdfMenuBtn").hidden = false;
  renderPendingBar();
}
function paintAnnotations() {
  if (!active || active.kind !== "pdf" || !active.shell) return;
  const { hl, viewport } = active.shell;
  hl.innerHTML = "";
  (active.annotations || []).filter(a => a.page === active.page && (a.rects || []).length).forEach(a => {
    a.rects.forEach(r => {
      const v = rectToView(viewport, r);
      const div = document.createElement("div");
      div.className = "hl " + (a.kind || "highlight") + " " + (a.color || "yellow");
      div.style.left = v.left + "px"; div.style.top = v.top + "px";
      div.style.width = v.width + "px"; div.style.height = v.height + "px";
      hl.appendChild(div);
    });
  });
}
async function loadAnnotations(d = active) {
  if (!d) return;
  if (d.annotationsLoaded) return;
  if (d.annotationLoad) return d.annotationLoad;
  d.annotationLoad = (async () => {
  const sidecar = !!(settings && settings.annotationSidecar);
  const doc = await rpc("load-annotations", { pdfPath: d.path, sidecar });
  const data = doc.data ? JSON.parse(b64ToText(doc.data)) : {};
  d.annotations = data.annotations || [];
  d.bookmarks = data.bookmarks || [];
  d.recoveryPending = !!doc.recoveryPending;
  d.annotationsLoaded = true;
  })();
  try { await d.annotationLoad; } finally { d.annotationLoad = null; }
}
async function saveAnnotations(d = active) {
  if (!d || !d.annotationsLoaded) throw new Error("Annotations not loaded");
  const sidecar = !!(settings && settings.annotationSidecar);
  const payload = { annotations: d.annotations || [], bookmarks: d.bookmarks || [] };
  const b64 = bytesToB64(new TextEncoder().encode(JSON.stringify(payload)));
  const previous = d.annotationSave || Promise.resolve();
  const job = previous.catch(() => {}).then(async () => {
    try {
      await rpc("set-annotations", { pdfPath: d.path, sidecar, data: b64 });
      d.recoveryPending = false;
    } catch (err) {
      d.recoveryPending = true;
      throw err;
    }
  });
  d.annotationSave = job;
  try { await job; } finally { if (d.annotationSave === job) d.annotationSave = null; }
}
function showSelbar(range) {
  const bar = $("#selbar");
  const reader = $("#reader");
  const rb = reader.getBoundingClientRect();
  const r = range.getBoundingClientRect();
  bar.hidden = false;
  bar.style.left = Math.max(8, (r.left - rb.left) + (r.width / 2) - 90) + "px";
  bar.style.top = Math.max(8, (r.top - rb.top) - 34 + reader.scrollTop) + "px";
}
function hideSelbar() { $("#selbar").hidden = true; pendingSelection = null; }
let pendingSelection = null;
function onPdfSelect() {
  if (!active || active.kind !== "pdf" || !active.shell) return;
  const sel = window.getSelection();
  if (!sel || sel.isCollapsed || !sel.rangeCount) { hideSelbar(); return; }
  const range = sel.getRangeAt(0);
  if (!active.shell.tl.contains(range.commonAncestorContainer)) { hideSelbar(); return; }
  const base = active.shell.wrap.getBoundingClientRect();
  const rects = [...range.getClientRects()].filter(r => r.width > 1 && r.height > 1)
    .map(r => rectToPdf(active.shell.viewport, r, base));
  if (!rects.length) { hideSelbar(); return; }
  pendingSelection = { page: active.page, rects, excerpt: sel.toString().trim().slice(0, 800) };
  showSelbar(range);
}
async function addAnnotation(color, kind) {
  if (!pendingSelection || !active || !active.annotationsLoaded) return;
  const d = active;
  const a = Object.assign({ id: "a-" + Date.now() + "-" + Math.floor(Math.random() * 10000), color, kind, note: "", created: Math.floor(Date.now() / 1000) }, pendingSelection);
  d.annotations = [...(d.annotations || []), a];
  window.getSelection().removeAllRanges();
  hideSelbar(); paintAnnotations();
  $("#statusSave").textContent = t("ui.notes.save-pending");
  try { await saveAnnotations(d); }
  catch (err) { /* document recovery flag is retained by saveAnnotations */ }
  if (active === d) {
    $("#statusSave").textContent = d.annotationSave ? t("ui.notes.save-pending") : d.recoveryPending ? t("ui.notes.save-failed", "") : "";
    renderSide();
  }
}
// ---- pending page edits (preview bytes; source untouched until save-as) --
function renderPendingBar() {
  const bar = $("#pendingbar");
  const dirty = active && active.kind === "pdf" && active.dirty;
  bar.hidden = !dirty;
  if (dirty) {
    $("#pendingText").textContent = t("ui.pdf.pending-body");
    $("#editUndo").textContent = t("ui.undo");
    $("#editDiscard").textContent = t("ui.pdf.discard");
    $("#editSave").textContent = t("ui.pdf.save-as");
    $("#editUndo").disabled = !(active.undo || []).length;
  }
}
async function scratchPath(bytes) {
  const r = await post("/api/host/scratch", { data: bytesToB64(bytes) });
  if (r.status < 200 || r.status >= 300 || !r.json || !r.json.path)
    throw new Error(t("ui.pages.edit-failed"));
  return r.json.path;
}
async function writeEditedBytes(dest, data) {
  const r = await post("/api/host/write", { path: dest, data });
  if (r.status < 200 || r.status >= 300)
    throw new Error(t("ui.pages.edit-failed"));
}
async function applyEdit(kind) {
  if (!active || active.kind !== "pdf" || active.editBusy) return;
  const d = active, old = d.bytes, page = d.page;
  d.editBusy = true;
  try {
  let next = null;
  const p = await scratchPath(old);
  if (kind === "rotate") next = await rpc("edit-rotate-pages", { path: p, pages: [page], delta: 90 });
  else if (kind === "delete") { if (d.pageCount <= 1) return announce(t("ui.pages.edit-failed")); next = await rpc("edit-delete-pages", { path: p, pages: [page] }); }
  else if (kind === "blank") next = await rpc("edit-insert-blank-after", { path: p, page: page });
  else if (kind === "append") {
    const r = await post("/api/dialog/open", { title: t("ui.pages.merge"), filters: [[t("ui.filter.pdf"), "*.pdf"]] });
    const other = r.json && r.json.path; if (!other) return;
    next = await rpc("edit-append-doc", { path: p, otherPath: other });
  } else if (kind === "extract") {
    const bytes = await rpc("edit-extract-pages", { path: p, pages: [page] });
    return await exportBytes(bytes, "extract.pdf");
  } else if (kind === "bake") {
    next = await rpc("edit-bake-text", { path: p, watermarkText: d.title, watermarkSize: 24, watermarkOpacityMilli: 300, boxes: [] });
  }
  if (!next || !docs.includes(d) || d.bytes !== old) return;
  d.undo = [...(d.undo || []), old];
  d.bytes = b64ToBytes(next);
  d.pdf = null; d.dirty = true;
  d.page = 1;
  if (active === d) await renderReader();
  } catch (err) { announce(t("ui.pages.edit-failed")); }
  finally { d.editBusy = false; }
}
async function exportBytes(b64, name) {
  const r = await post("/api/dialog/save", { defaultName: name });
  const dest = r.json && r.json.path; if (!dest) return;
  await writeEditedBytes(dest, b64);
  announce(t("ui.settings.saved"));
}
async function undoEdit() {
  if (!active || active.editBusy || !active.undo || !active.undo.length) return;
  active.bytes = active.undo.pop();
  active.pdf = null; active.dirty = active.undo.length > 0; active.page = 1;
  await renderReader();
}
async function discardEdit() {
  if (!active || active.editBusy) return;
  active.bytes = active.originalBytes; active.undo = []; active.pdf = null; active.dirty = false; active.page = 1;
  await renderReader();
}
async function saveEdit() {
  if (!active || active.kind !== "pdf" || active.editBusy) return;
  const d = active, bytes = d.bytes;
  d.editBusy = true;
  try {
    const r = await post("/api/dialog/save", { defaultName: fileName(d.path) });
    const dest = r.json && r.json.path; if (!dest) return;
    await writeEditedBytes(dest, bytesToB64(bytes));
    if (d.bytes === bytes) { d.dirty = false; d.undo = []; }
    if (active === d) renderPendingBar();
    announce(t("ui.settings.saved"));
  } catch (err) { announce(t("ui.pages.edit-failed")); }
  finally { d.editBusy = false; }
}
async function gotoChapter(n) {
  if (!active || active.kind !== "epub") return;
  active.chapter = Math.min(Math.max(1, n), active.view.chapters);
  const d = active, target = d.chapter;
  const rendering = renderReader();
  await Promise.all([rendering, rpc("update-recents", { path: d.path, page: target, scrollRatioScaled: 0 })]);
}
async function gotoPage(n) {
  if (!active || active.kind !== "pdf") return;
  active.page = Math.min(Math.max(1, n), active.pageCount || 1);
  const d = active, target = d.page;
  const rendering = renderReader();
  await Promise.all([rendering, rpc("update-recents", { path: d.path, page: target, scrollRatioScaled: 0 })]);
}

// ---- sidebar (toc / notes tabs) -----------------------------------------
function renderSide() {
  $$("#vswitch .v").forEach(v => v.classList.toggle("active", v.dataset.tab === sideTab));
  const list = $("#sideList"); list.innerHTML = "";
  if (!active) { $("#sideSect").textContent = ""; $("#sideFoot").textContent = ""; return; }
  if (sideTab === "toc") {
    if (active.kind === "epub") {
      const toc = (active.view && active.view.toc) || [];
      $("#sideSect").textContent = t("ui.viewer.outline");
      if (!toc.length) { list.innerHTML = '<div class="empty"></div>'; $(".empty", list).textContent = t("ui.epub.toc-empty"); }
      toc.forEach(item => {
        const b = document.createElement("button");
        b.className = "side-item lvl" + Math.min(2, Math.max(0, item.level)) + (item.chapter === active.chapter ? " active" : "");
        b.innerHTML = "<small></small><span></span>";
        $("small", b).textContent = t("ui.epub.chapter-n", item.chapter);
        $("span", b).textContent = item.title;
        b.addEventListener("click", () => gotoChapter(item.chapter));
        list.appendChild(b);
      });
    } else {
      $("#sideSect").textContent = t("ui.viewer.thumbs");
      for (let n = 1; n <= (active.pageCount || 0); n++) {
        const b = document.createElement("button");
        b.className = "side-item" + (n === active.page ? " active" : "");
        b.textContent = t("ui.viewer.page-status", n, active.pageCount);
        b.addEventListener("click", () => gotoPage(n));
        list.appendChild(b);
      }
    }
    $("#sideFoot").textContent = "";
  } else {
    $("#sideSect").textContent = t("ui.sidebar.annotations");
    renderNotes(list);
  }
}
async function renderNotes(list) {
  const d = active;
  const current = () => active === d && sideTab !== "toc";
  list.innerHTML = '<div class="empty"></div>';
  try {
    if (d.annotationsLoaded) {
      // cached in-session doc (includes unsaved edits); refresh recovery flag
      const sidecar = !!(settings && settings.annotationSidecar);
      const pend = await rpc("annotation-recovery-pending", { pdfPath: d.path, sidecar });
      if (pend) d.recoveryPending = true;
    } else {
      await loadAnnotations(d);
    }
    if (!current()) return;
    $("#sideFoot").textContent = d.recoveryPending ? t("ui.notes.recovery-pending") : "";
    const items = d.annotations || [];
    list.innerHTML = "";
    if (!items.length) { list.innerHTML = '<div class="empty"></div>'; $(".empty", list).textContent = t("ui.notes.empty"); }
    items.forEach(a => {
      const row = document.createElement("div");
      row.className = "arow";
      row.innerHTML = '<span class="adot"></span><span class="abody"><span class="aloc"></span><span class="aex"></span><span class="anote"></span></span>';
      const color = a.color === "blue" ? "var(--hl-blue)" : a.color === "green" ? "var(--hl-green)" : "var(--hl-yellow)";
      $(".adot", row).style.background = a.kind === "highlight" ? color : "var(--mute)";
      $(".aloc", row).textContent = a.page ? t("ui.notes.page", a.page) : (a.loc || "");
      $(".aex", row).textContent = a.excerpt || a.text || "";
      $(".anote", row).textContent = a.note || "";
      list.appendChild(row);
    });
    if (d.recoveryPending) {
      const retry = document.createElement("button");
      retry.className = "btn"; retry.textContent = t("ui.notes.retry-save");
      retry.addEventListener("click", async () => {
        try { await saveAnnotations(d); } catch (_) { /* keep retry available */ }
        if (current()) {
          $("#statusSave").textContent = d.annotationSave ? t("ui.notes.save-pending") : d.recoveryPending ? t("ui.notes.recovery-pending") : "";
          renderSide();
        }
      });
      list.appendChild(retry);
    }
  } catch (err) {
    if (!current()) return;
    list.innerHTML = '<div class="empty"></div>';
    $(".empty", list).textContent = t("ui.notes.empty");
    $("#sideFoot").textContent = "";
  }
}

// ---- prefs ---------------------------------------------------------------
async function setReadTheme(v) {
  readTheme = v; applyTheme();
  settings = await rpc("save-reading-prefs", { theme: v, fontScalePermille: fontPermille });
}
async function setFont(delta) {
  fontPermille = Math.min(2000, Math.max(700, fontPermille + delta));
  applyTheme(); applyI18n();
  settings = await rpc("save-reading-prefs", { theme: readTheme, fontScalePermille: fontPermille });
}

// ---- boot ----------------------------------------------------------------
// E2E pages report their own uncaught errors: a stage that dies must show
// up in the report as failed, never as a silent "waiting" hang.
if (e2e) {
  const reportError = err => {
    const msg = (err && (err.reason && err.reason.message || err.message)) || String(err);
    post("/api/host/e2e_report", { payload: { phase: "done", ok: false, stepCount: 0, steps: {},
      error: msg } }).catch(() => {});
  };
  window.addEventListener("error", ev => reportError(ev));
  window.addEventListener("unhandledrejection", ev => reportError(ev));
}

async function boot() {
  const i18n = await getJson("/api/host/i18n");
  if (i18n.json) I18N = i18n.json;
  await rpc("initialize", {});
  settings = await rpc("get-settings", {});
  readTheme = (settings && settings.readingTheme) || "system";
  fontPermille = (settings && settings.readingFontScalePermille) || 1000;
  $("#readTheme").value = readTheme;
  applyI18n(); applyTheme(); renderLibrary();
  wire(); wireS4(); wireDrop(); wireAgent();
  try { if (await readAgentSnapshot()) renderAgentChrome(); } catch (_) {}
  if (e2e) {
    const gate = await post("/api/host/e2e", {});
    if (gate.json && gate.json.enabled) {
      const stages = {
        pdf: runPdfStage, s4: runS4Stage, s5: runS5Stage,
        drop: runDropStage, agent: runAgentStage };
      const runStage = stages[params.get("stage")] || runJourney;
      runStage().catch(err => {
        // last-resort report: a stage that dies outside its own step
        // handling must still reach the verdict, never hang as "waiting"
        post("/api/host/e2e_report", { payload: { phase: "done", ok: false,
          stepCount: 0, steps: {}, error: err && err.message || String(err) } }).catch(() => {});
      });
    }
  }
}
function wire() {
  $("#openBtn").addEventListener("click", openViaDialog);
  $("#openCta").addEventListener("click", openViaDialog);
  $("#sidebarBtn").addEventListener("click", () => { sideVisible = !sideVisible; if (active) renderReader(); else $("#sidebar").hidden = !sideVisible; });
  $("#themeBtn").addEventListener("click", () => {
    appThemePreference = appTheme === "dark" ? "light" : "dark";
    try { localStorage.setItem("booklight-theme", appThemePreference); } catch { /* retain session preference */ }
    appTheme = resolveAppTheme();
    applyTheme();
  });
  appThemeMedia.addEventListener("change", () => {
    if (appThemePreference === null) {
      appTheme = resolveAppTheme();
      applyTheme();
    }
  });
  $("#langBtn").addEventListener("click", async () => {
    lang = lang === "zh" ? "en" : "zh";
    localStorage.setItem("booklight-lang", lang);
    await rpc("set-locale", { code: lang });
    applyI18n(); if (active) renderReader(); else renderLibrary();
  });
  $$("#vswitch .v").forEach(v => v.addEventListener("click", () => { sideTab = v.dataset.tab; renderSide(); }));
  $("#prevChapter").addEventListener("click", () => active && (active.kind === "epub" ? gotoChapter(active.chapter - 1) : gotoPage(active.page - 1)));
  $("#nextChapter").addEventListener("click", () => active && (active.kind === "epub" ? gotoChapter(active.chapter + 1) : gotoPage(active.page + 1)));
  $("#readTheme").addEventListener("change", e => setReadTheme(e.target.value));
  $("#fontMinus").addEventListener("click", () => setFont(-100));
  $("#fontPlus").addEventListener("click", () => setFont(100));
  // S3 PDF surface
  document.addEventListener("mouseup", () => setTimeout(onPdfSelect, 0));
  $$("#selbar .swatch").forEach(sw => sw.addEventListener("click", () => addAnnotation(sw.dataset.color, "highlight")));
  $$("#selbar .act[data-kind]").forEach(ac => ac.addEventListener("click", () => addAnnotation("", ac.dataset.kind)));
  $("#selCopy").addEventListener("click", () => {
    if (pendingSelection) navigator.clipboard && navigator.clipboard.writeText(pendingSelection.excerpt);
    hideSelbar();
  });
  $("#pdfMenuBtn").addEventListener("click", () => {
    $("#pdfMenuTitle").textContent = t("ui.viewer.page-status", active.page, active.pageCount);
    $("#pdfMenu").showModal();
  });
  $("#pdfMenuClose").addEventListener("click", () => $("#pdfMenu").close());
  $$("#pdfMenu [data-edit]").forEach(b => b.addEventListener("click", async () => {
    $("#pdfMenu").close();
    try { await applyEdit(b.dataset.edit); }
    catch (err) { announce(t("ui.pages.edit-failed") + " " + err.message); }
  }));
  $("#editUndo").addEventListener("click", undoEdit);
  $("#editDiscard").addEventListener("click", discardEdit);
  $("#editSave").addEventListener("click", saveEdit);
}

// ---- S2 e2e journey (harness only; ?e2e=1 + BOOKLIGHT_E2E=1) --------------
async function runJourney() {
  const steps = {};
  const step = async (id, fn) => {
    try { const detail = await fn(); steps[id] = { ok: true, detail: String(detail ?? "") }; }
    catch (err) { steps[id] = { ok: false, detail: err.message }; }
  };
  await step("i18n", () => { if (!I18N.zh["ui.viewer.recents"]) throw new Error("i18n missing"); return Object.keys(I18N.zh).length; });
  await step("library", () => { renderLibrary(); return $("#recList").children.length; });
  const fx = await post("/api/host/e2e_fixtures", {});
  const epub = fx.json && fx.json.epub, pdf = fx.json && fx.json.pdf;
  await step("open-epub", async () => { await openPath(epub); if (!active || active.kind !== "epub") throw new Error("not epub"); return active.view.chapters; });
  await step("toc", () => { const n = $$("#sideList .side-item").length; if (!n) throw new Error("empty toc"); return n; });
  await step("chapter-html", () => { const n = $("#prose").querySelectorAll("p").length; if (!n) throw new Error("no prose"); return n; });
  await step("chapter-next", async () => { const before = active.chapter; await gotoChapter(before + 1); if (active.chapter !== before + 1) throw new Error("nav failed"); return active.chapter; });
  await step("notes-tab", async () => { sideTab = "notes"; renderSide(); await new Promise(r => setTimeout(r, 300)); return $$("#sideList .arow, #sideList .empty").length; });
  await step("read-theme", async () => { await setReadTheme("sepia"); if (!$("#reader").classList.contains("sepia")) throw new Error("theme not applied"); return readTheme; });
  await step("font-scale", async () => { const before = fontPermille; await setFont(100); if (fontPermille !== before + 100) throw new Error("font not applied"); return fontPermille; });
  await step("open-pdf", async () => { await openPath(pdf); if (!active || active.kind !== "pdf") throw new Error("not pdf"); await new Promise(r => setTimeout(r, 500)); return active.pageCount; });
  await step("pdf-canvas", () => { const c = $("#prose canvas"); if (!c || !c.width) throw new Error("no canvas"); const ctx = c.getContext("2d"); const d = ctx.getImageData(0, 0, c.width, c.height).data; let nonBlank = 0; for (let i = 3; i < d.length; i += 40) if (d[i] > 0) nonBlank++; if (!nonBlank) throw new Error("blank canvas"); return nonBlank; });
  const selectSpans = (a, b) => {
    const spans = active.shell.tl.querySelectorAll("span");
    if (spans.length < 2) throw new Error("text layer <2 spans");
    const range = document.createRange();
    range.setStart(spans[a], 0); range.setEnd(spans[b], spans[b].childNodes.length || 1);
    const sel = window.getSelection(); sel.removeAllRanges(); sel.addRange(range);
    onPdfSelect();
    return sel;
  };
  await step("sel-highlight", async () => {
    selectSpans(0, 1);
    if (!pendingSelection) throw new Error("no pending selection");
    await addAnnotation("yellow", "highlight");
    if ((active.annotations || []).length !== 1) throw new Error("annotation not added");
    return $$("#prose .hl-layer .hl").length;
  });
  await step("sel-underline", async () => {
    selectSpans(1, Math.min(2, active.shell.tl.querySelectorAll("span").length - 1));
    await addAnnotation("", "underline");
    if (!active.annotations.some(a => a.kind === "underline")) throw new Error("underline missing");
    return active.annotations.length;
  });
  await step("ann-persist", async () => {
    const sidecar = !!(settings && settings.annotationSidecar);
    const doc = await rpc("load-annotations", { pdfPath: active.path, sidecar });
    const data = JSON.parse(b64ToText(doc.data));
    if ((data.annotations || []).length < 2) throw new Error("not persisted");
    return data.annotations.length;
  });
  await step("edit-rotate", async () => {
    await applyEdit("rotate");
    if (!active.dirty) throw new Error("not dirty");
    if (active.shell.viewport.rotation !== 90) throw new Error("rotation " + active.shell.viewport.rotation);
    return active.shell.viewport.rotation;
  });
  await step("edit-undo", async () => {
    await undoEdit();
    if (active.dirty) throw new Error("still dirty");
    if (active.shell.viewport.rotation !== 0) throw new Error("rotation not restored");
    return active.shell.viewport.rotation;
  });
  await step("edit-delete", async () => {
    const before = active.pageCount;
    await applyEdit("delete");
    if (active.pageCount !== before - 1) throw new Error("page not deleted");
    return active.pageCount;
  });
  await step("edit-save", async () => {
    const sc = await post("/api/host/scratch", { data: bytesToB64(active.bytes) });
    const dest = sc.json.path;
    await post("/api/host/write", { path: dest, data: bytesToB64(active.bytes) });
    const back = await post("/api/host/file", { path: dest });
    if (b64ToBytes(back.json.data).length !== active.bytes.length) throw new Error("save roundtrip mismatch");
    return active.bytes.length;
  });
  await step("edit-discard", async () => {
    await discardEdit();
    if (active.dirty) throw new Error("still dirty after discard");
    if (active.bytes.length !== active.originalBytes.length) throw new Error("source not restored");
    return active.bytes.length;
  });
  await runS4Steps(step);
  await step("tabs", () => { const n = $$("#tabbar .doctab").length; if (n !== 2) throw new Error("tabs=" + n); return n; });
  await step("tab-close", async () => { const d = docs.find(x => x.kind === "pdf"); closeDoc(d); if (docs.length !== 1) throw new Error("close failed"); return docs.length; });
  const ok = Object.values(steps).every(s => s.ok);
  await post("/api/host/e2e_report", { payload: { phase: "done", ok, stepCount: Object.keys(steps).length, steps } });
}

// Pixel-evidence stage: leave the PDF surface on screen with highlight ink
// and the pending-edit bar visible, then report (verify captures after).
async function runPdfStage() {
  const steps = {};
  const step = async (id, fn) => {
    try { const detail = await fn(); steps[id] = { ok: true, detail: String(detail ?? "") }; }
    catch (err) { steps[id] = { ok: false, detail: err.message }; }
  };
  const fx = await post("/api/host/e2e_fixtures", {});
  await step("open-pdf", async () => { await openPath(fx.json.pdf); return active.pageCount; });
  await step("ink", async () => {
    const spans = active.shell.tl.querySelectorAll("span");
    const range = document.createRange();
    range.setStart(spans[0], 0); range.setEnd(spans[1], spans[1].childNodes.length || 1);
    const sel = window.getSelection(); sel.removeAllRanges(); sel.addRange(range);
    onPdfSelect(); await addAnnotation("yellow", "highlight");
    const r2 = document.createRange();
    r2.setStart(spans[1], 0); r2.setEnd(spans[Math.min(2, spans.length - 1)], 1);
    sel.removeAllRanges(); sel.addRange(r2);
    onPdfSelect(); await addAnnotation("", "underline");
    window.getSelection().removeAllRanges();
    return $$("#prose .hl-layer .hl").length;
  });
  await step("pending", async () => { await applyEdit("rotate"); return active.dirty; });
  const ok = Object.values(steps).every(s => s.ok);
  await post("/api/host/e2e_report", { payload: { phase: "done", ok, stepCount: Object.keys(steps).length, steps,
    state: { readerHidden: $("#view-reader").hidden, libHidden: $("#view-library").hidden, active: active && active.kind, dirty: active && active.dirty, hl: $$("#prose .hl-layer .hl").length } } });
}

// ---- S4: settings / research workbench / AI inspector ---------------------
let presets = [];
let aiMode = "chat";
let aiScope = "page";
let aiHistory = [];
let aiStreamId = null;
let aiBubble = null;
let aiPending = null;
let sse = null;
const pdfTextCache = new Map();

function showOnly(view) {
  ["library", "reader", "settings", "research", "agent", "agent-doc"].forEach(v => { $("#view-" + v).hidden = v !== view; });
  $("#inspector").hidden = true;
  $("#aiBtn").hidden = view !== "reader";
  $("#sidebar").hidden = view !== "reader" || !sideVisible;
}

async function showSettings() {
  showOnly("settings");
  $("#docTitle").textContent = t("ui.tab.settings");
  $("#docSub").textContent = "";
  settings = await rpc("get-settings", {});
  presets = await rpc("list-presets", {});
  const ps = $("#setPreset"); ps.innerHTML = "";
  presets.forEach(p => { const o = document.createElement("option"); o.value = p.id; o.textContent = p.label; ps.appendChild(o); });
  ps.value = settings.provider;
  $("#setBaseUrl").value = settings.baseUrl;
  $("#setModel").value = settings.model;
  $("#setKey").value = "";
  $("#setKey").placeholder = settings.hasApiKey ? t("ui.settings.api-key-saved") : "";
  $("#setTarget").innerHTML = "";
  ["zh", "zh-hant", "en", "ja", "ko", "fr", "de", "es"].forEach(c => {
    const o = document.createElement("option"); o.value = c; o.textContent = c; $("#setTarget").appendChild(o);
  });
  $("#setTarget").value = settings.targetLanguage;
  $("#setLocale").value = lang;
  $("#setSidecar").checked = !!settings.annotationSidecar;
  $$("#setTheme button").forEach(b => b.classList.toggle("on", b.dataset.v === readTheme));
  $$("#setView button").forEach(b => b.classList.toggle("on", b.dataset.v === settings.viewMode));
  $("#setSuggest").innerHTML = "";
  $("#testMsg").hidden = true; $("#savedMsg").hidden = true;
  $("#statusText").textContent = t("ui.settings.privacy");
  try {
    await readAgentSnapshot();
    renderAgentSettings();
    renderAgentChrome();
  } catch (_) {}
}

function settingsUpdate() {
  return {
    provider: $("#setPreset").value,
    baseUrl: $("#setBaseUrl").value,
    model: $("#setModel").value,
    targetLanguage: $("#setTarget").value,
    viewMode: ($$("#setView button").find(b => b.classList.contains("on")) || {}).dataset?.v || "single",
    annotationSidecar: $("#setSidecar").checked,
  };
}
async function saveSettings() {
  settings = await rpc("save-settings", { update: settingsUpdate() });
  $("#savedMsg").hidden = false;
  announce(t("ui.settings.saved"));
}
async function saveKey() {
  const k = $("#setKey").value;
  if (!k) { announce(t("ui.settings.need-input")); return; }
  await rpc("save-api-key", { key: k });
  $("#setKey").value = "";
  settings = await rpc("get-settings", {});
  $("#setKey").placeholder = t("ui.settings.api-key-saved");
  announce(t("ui.settings.api-key-saved"));
}
async function testConnection() {
  $("#testMsg").hidden = false; $("#testMsg").textContent = t("ui.settings.fetching");
  try {
    const r = await rpc("test-connection", { baseUrl: $("#setBaseUrl").value, apiKey: $("#setKey").value, model: $("#setModel").value });
    if (!r.ok) throw new Error(r.error || t("ui.settings.test"));
    const models = r.models || [];
    $("#testMsg").textContent = models.length ? t("ui.settings.test-ok", models.length) : t("ui.settings.test-ok-no-list");
    const sg = $("#setSuggest"); sg.innerHTML = "";
    models.slice(0, 6).forEach(m => {
      const s = document.createElement("span"); s.className = "sg"; s.textContent = m;
      s.addEventListener("click", () => { $("#setModel").value = m; });
      sg.appendChild(s);
    });
  } catch (err) { $("#testMsg").textContent = err.message; }
}

// ---- research ------------------------------------------------------------
async function pdfDocFor(path) {
  if (pdfTextCache.has(path)) return pdfTextCache.get(path);
  await ensurePdfjs();
  const f = await post("/api/host/file", { path });
  const doc = await pdfjsLib.getDocument({ data: b64ToBytes(f.json.data) }).promise;
  pdfTextCache.set(path, doc);
  return doc;
}
async function docUnits(d) {
  const units = [];
  if (d.kind === "epub") {
    for (let c = 1; c <= d.view.chapters; c++) {
      const text = await rpc("epub-chapter-text", { path: d.path, index: c });
      units.push({ loc: t("ui.epub.chapter-n", c), page: c, text });
    }
  } else {
    const doc = await pdfDocFor(d.path);
    for (let p = 1; p <= doc.numPages; p++) {
      const tc = await doc.getPage(p).then(pg => pg.getTextContent());
      units.push({ loc: t("ui.notes.page", p), page: p, text: tc.items.map(i => i.str).join(" ") });
    }
  }
  return units;
}
let resHits = [];
async function runSearch() {
  const q = $("#resQuery").value.trim();
  const terms = q.split(/\s+/).filter(Boolean);
  const box = $("#resResults"); box.innerHTML = "";
  resHits = [];
  if (!docs.length) {
    box.innerHTML = '<div class="noresult"><div class="nr-t"></div><div class="nr-h"></div></div>';
    $(".nr-t", box).textContent = t("ui.research.no-docs");
    $(".nr-h", box).textContent = t("ui.research.no-docs-hint");
    $("#statusText").textContent = t("ui.research.footer");
    return 0;
  }
  if (!terms.length) return 0;
  const t0 = performance.now();
  for (const d of docs) {
    const units = await docUnits(d);
    const mine = [];
    for (const u of units) {
      for (const term of terms) {
        const i = u.text.indexOf(term);
        if (i < 0) continue;
        const a = Math.max(0, i - 30), b = Math.min(u.text.length, i + term.length + 40);
        mine.push({ path: d.path, title: d.title, kind: d.kind, loc: u.loc, page: u.page,
          excerpt: u.text.slice(a, b), term });
        break;
      }
      if (mine.length >= 8) break;
    }
    if (!mine.length) continue;
    const head = document.createElement("div"); head.className = "rdoc";
    head.textContent = t("ui.research.hits", d.title, mine.length);
    box.appendChild(head);
    for (const h of mine) {
      resHits.push(h);
      const card = document.createElement("div"); card.className = "rcard";
      const ex = document.createElement("div"); ex.className = "ex";
      const pre = h.excerpt.slice(0, h.excerpt.indexOf(h.term));
      const post = h.excerpt.slice(h.excerpt.indexOf(h.term) + h.term.length);
      ex.append("…" + pre);
      const mk = document.createElement("mark"); mk.textContent = h.term; ex.appendChild(mk);
      ex.append(post + "…");
      card.appendChild(ex);
      const src = document.createElement("span"); src.className = "src"; src.textContent = h.loc + " ↗";
      src.addEventListener("click", () => jumpHit(h));
      card.appendChild(src);
      const acts = document.createElement("div"); acts.className = "acts";
      const jump = document.createElement("button"); jump.className = "btn"; jump.textContent = t("ui.research.jump");
      jump.addEventListener("click", () => jumpHit(h));
      const copy = document.createElement("button"); copy.className = "btn"; copy.textContent = t("ui.research.cite");
      copy.addEventListener("click", () => { navigator.clipboard && navigator.clipboard.writeText(citeText(h)); announce(t("ui.card.copied")); });
      const pin = document.createElement("button"); pin.className = "btn"; pin.textContent = t("ui.research.pin");
      pin.addEventListener("click", async () => { await pinHit(h); pin.classList.add("pinned"); pin.textContent = t("ui.research.pinned"); });
      acts.append(jump, copy, pin);
      card.appendChild(acts);
      box.appendChild(card);
    }
  }
  if (!resHits.length) {
    box.innerHTML = '<div class="noresult"><div class="nr-t"></div><div class="nr-h"></div></div>';
    $(".nr-t", box).textContent = t("ui.research.no-result-title");
    $(".nr-h", box).textContent = t("ui.research.no-result-hint");
  }
  const secs = ((performance.now() - t0) / 1000).toFixed(1);
  $("#statusText").textContent = t("ui.research.stats", docs.length, resHits.length, secs);
  return resHits.length;
}
function citeText(h) { return t("ui.research.cite-format", h.title, h.loc, h.excerpt); }
async function jumpHit(h) {
  await openPath(h.path);
  if (active.kind === "epub") await gotoChapter(h.page); else await gotoPage(h.page);
}
async function pinHit(h) {
  const sidecar = !!(settings && settings.annotationSidecar);
  const doc = await rpc("load-annotations", { pdfPath: h.path, sidecar });
  const data = JSON.parse(b64ToText(doc.data));
  data.annotations = data.annotations || [];
  data.annotations.push({ id: "cite-" + Date.now() + "-" + Math.random().toString(36).slice(2, 6),
    page: h.page, rects: [], excerpt: h.excerpt, color: "", kind: "cite", note: "", created: new Date().toISOString() });
  await rpc("set-annotations", { pdfPath: h.path, sidecar, data: bytesToB64(new TextEncoder().encode(JSON.stringify(data))) });
  const d = docs.find(x => x.path === h.path);
  if (d) d.annotations = data.annotations;
  await renderDeck();
}
async function renderDeck() {
  const list = $("#deckList"); list.innerHTML = "";
  let n = 0;
  const sidecar = !!(settings && settings.annotationSidecar);
  for (const d of docs) {
    const doc = await rpc("load-annotations", { pdfPath: d.path, sidecar });
    const data = JSON.parse(b64ToText(doc.data));
    for (const a of (data.annotations || []).filter(x => x.kind === "cite")) {
      n++;
      const c = document.createElement("div"); c.className = "ccard";
      const q = document.createElement("div"); q.className = "cq"; q.textContent = "「" + a.excerpt + "」";
      const src = document.createElement("div"); src.className = "csrc";
      src.append("《" + d.title + "》· " + (d.kind === "epub" ? t("ui.epub.chapter-n", a.page) : t("ui.notes.page", a.page)));
      const j = document.createElement("span"); j.className = "jump"; j.textContent = t("ui.research.jump-back");
      j.addEventListener("click", () => jumpHit({ path: d.path, page: a.page }));
      src.appendChild(j);
      c.append(q, src);
      list.appendChild(c);
    }
  }
  $("#deckCount").textContent = t("ui.research.deck-count", n);
  return n;
}
async function showResearch() {
  showOnly("research");
  $("#docTitle").textContent = t("ui.research.title");
  $("#docSub").textContent = t("ui.research.subtitle");
  $("#statusText").textContent = t("ui.research.footer");
  await renderDeck();
}

// ---- AI inspector ---------------------------------------------------------
async function contextFor(scope) {
  if (!active) return { text: "", label: "" };
  if (scope === "selection") {
    const s = (pendingSelection && pendingSelection.excerpt) || String(window.getSelection());
    return { text: s, label: t("ui.chat.scope.selection") };
  }
  if (active.kind === "epub") {
    if (scope === "document") return { text: await rpc("epub-doc-text", { path: active.path, maxChapters: 64, capChars: 200000 }), label: t("ui.chat.scope.doc") };
    return { text: await rpc("epub-chapter-text", { path: active.path, index: active.chapter }), label: t("ui.epub.chapter-n", active.chapter) };
  }
  const doc = await pdfDocFor(active.path);
  if (scope === "document") {
    let all = "";
    for (let p = 1; p <= doc.numPages; p++) all += (await doc.getPage(p).then(pg => pg.getTextContent())).items.map(i => i.str).join(" ") + "\n";
    return { text: all, label: t("ui.chat.scope.doc") };
  }
  const tc = await doc.getPage(active.page).then(pg => pg.getTextContent());
  return { text: tc.items.map(i => i.str).join(" "), label: t("ui.notes.page", active.page) };
}
function addBubble(who, text, cls) {
  const wrap = document.createElement("div"); wrap.className = "bub " + cls;
  const w = document.createElement("div"); w.className = "who"; w.textContent = who;
  const body = document.createElement("div"); body.textContent = text;
  wrap.append(w, body);
  $("#aiChat").appendChild(wrap);
  $("#aiChat").scrollTop = $("#aiChat").scrollHeight;
  return body;
}
function ensureSse() {
  if (sse) return;
  sse = new EventSource("/glaze/events");
  sse.addEventListener("stream-chunk", ev => {
    const d = JSON.parse(ev.data);
    if (d.requestId !== aiStreamId || !aiBubble) return;
    aiBubble.textContent += d.delta;
    $("#aiChat").scrollTop = $("#aiChat").scrollHeight;
  });
  sse.addEventListener("stream-done", ev => {
    const d = JSON.parse(ev.data);
    if (d.requestId !== aiStreamId) return;
    finishStream();
  });
  sse.addEventListener("stream-error", ev => {
    const d = JSON.parse(ev.data);
    if (d.requestId !== aiStreamId) return;
    announce(d.message); finishStream();
  });
}
function finishStream() {
  if (aiBubble) aiHistory.push(["ai", aiBubble.textContent]);
  aiStreamId = null; aiBubble = null;
  $("#aiStop").hidden = true; $("#aiSend").hidden = false;
}
async function aiSend() {
  const msg = $("#aiInput").value.trim();
  const ctx = await contextFor(aiScope);
  if (aiMode === "chat" && !msg) { announce(t("ui.chat.placeholder")); return; }
  if (!ctx.text && aiScope !== "selection") { announce(t("ui.need.document")); return; }
  if (aiScope === "selection" && !ctx.text) { announce(t("ui.need.selection")); return; }
  const action = aiMode;
  const preview = await rpc("preview-ai-send", { action, scope: aiScope, contentText: ctx.text, history: aiHistory, userMessage: msg });
  aiPending = { action, ctx, msg };
  $("#pvBody").textContent = t("ui.ai-preview.body",
    t("ui.ai-preview.action." + action), t("ui.ai-preview.scope." + (aiScope === "document" ? "document" : aiScope)),
    preview.contentChars, preview.historyChars, preview.messageChars, preview.totalChars);
  $("#aiPreview").showModal();
}
async function aiContinue() {
  $("#aiPreview").close();
  const { action, ctx, msg } = aiPending; aiPending = null;
  ensureSse();
  $("#aiSend").hidden = true; $("#aiStop").hidden = false;
  if (action === "chat") {
    addBubble(t("ui.chat.you"), msg, "me");
    aiHistory.push(["user", msg]);
    aiBubble = addBubble("BOOKLIGHT · " + (settings ? settings.model : ""), "", "ai");
    const st = await rpc("chat", { contextText: ctx.text, contextLabel: ctx.label, history: aiHistory.slice(0, -1), userMessage: msg });
    aiStreamId = st.requestId;
    $("#aiInput").value = "";
  } else if (action === "summarize") {
    const mode = aiScope === "selection" ? "selection" : aiScope === "document" ? "doc" : "page";
    aiBubble = addBubble(t("ui.tab.summarize"), "", "ai");
    const st = await rpc("summarize-text", { text: ctx.text, mode });
    aiStreamId = st.requestId;
  } else {
    aiBubble = addBubble(t("ui.tab.translate"), "", "ai");
    const st = await rpc("translate-text", { text: ctx.text, target: settings ? settings.targetLanguage : "zh" });
    aiStreamId = st.requestId;
  }
}
async function aiStop() {
  if (aiStreamId != null) await rpc("stop-stream", { requestId: aiStreamId });
  finishStream();
}
function toggleInspector() {
  const ins = $("#inspector");
  ins.hidden = !ins.hidden;
}

function wireS4() {
  $("#settingsBtn").addEventListener("click", showSettings);
  $("#researchBtn").addEventListener("click", showResearch);
  $("#aiBtn").addEventListener("click", toggleInspector);
  $("#saveSettingsBtn").addEventListener("click", () => saveSettings().catch(e => announce(t("ui.settings.save-failed") + " " + e.message)));
  $("#saveKeyBtn").addEventListener("click", () => saveKey().catch(e => announce(e.message)));
  $("#testBtn").addEventListener("click", testConnection);
  $("#setPreset").addEventListener("change", () => {
    const p = presets.find(x => x.id === $("#setPreset").value);
    if (p) { $("#setBaseUrl").value = p.baseUrl; $("#setModel").value = p.defaultModel; }
  });
  $$("#setTheme button").forEach(b => b.addEventListener("click", async () => {
    $$("#setTheme button").forEach(x => x.classList.toggle("on", x === b));
    await setReadTheme(b.dataset.v);
  }));
  $$("#setView button").forEach(b => b.addEventListener("click", () => {
    $$("#setView button").forEach(x => x.classList.toggle("on", x === b));
  }));
  $("#setLocale").addEventListener("change", async e => {
    const v = e.target.value;
    lang = v === "system" ? "zh" : v;
    localStorage.setItem("booklight-lang", lang);
    await rpc("set-locale", { code: lang });
    applyI18n();
  });
  $("#resSearch").addEventListener("click", () => runSearch().catch(e => announce(e.message)));
  $("#resQuery").addEventListener("keydown", e => { if (e.key === "Enter") runSearch().catch(err => announce(err.message)); });
  $$("#inspector .itab").forEach(tb => tb.addEventListener("click", () => {
    aiMode = tb.dataset.itab;
    $$("#inspector .itab").forEach(x => x.classList.toggle("active", x === tb));
  }));
  $$("#aiScope button").forEach(b => b.addEventListener("click", () => {
    aiScope = b.dataset.scope;
    $$("#aiScope button").forEach(x => x.classList.toggle("on", x === b));
  }));
  $("#aiSend").addEventListener("click", () => aiSend().catch(e => announce(t("ui.ai-preview.failed") + " " + e.message)));
  $("#aiStop").addEventListener("click", () => aiStop().catch(e => announce(e.message)));
  $("#pvCancel").addEventListener("click", () => { $("#aiPreview").close(); aiPending = null; });
  $("#pvContinue").addEventListener("click", () => aiContinue().catch(e => { announce(e.message); finishStream(); }));
}

// ---- agent tasks (prototype agent.html; session-scoped demo engine) -------
// All state lives behind the typed agent-* RPCs (racket/booklight/agent.rkt);
// this layer renders snapshots and forwards user intent only. The corpus is
// the two authored sample documents, so nothing here touches real files.

let agentSnap = null;        // last AgentSnapshot (camelCase DTO)
let agentTimer = null;
let agentForm = { objective: "", keywords: "测量 条件", docs: ["lab-a", "lab-b"] };
let agentStartAfterGrant = false;
let agentDoc = null;         // {documentId, page} for the source view

const AGENT_STATUS_KEY = s => "ui.agent.status." + (s || "idle");
function download(name, text, type) {
  const u = URL.createObjectURL(new Blob([text], { type: type || "application/json" }));
  const a = document.createElement("a"); a.href = u; a.download = name; a.click();
  setTimeout(() => URL.revokeObjectURL(u), 1000);
}
// Serialize snapshot reads against mutations. In-flight polls from before an
// action must not overwrite that action's newer snapshot.
let agentRevision = 0;
let agentMutations = 0;
let agentPollBusy = false;
function stopAgentPoll() {
  if (agentTimer) { clearInterval(agentTimer); agentTimer = null; }
  agentRevision++;
}
async function readAgentSnapshot() {
  if (agentMutations) return null;
  const revision = ++agentRevision;
  const snap = await rpc("agent-state");
  if (revision !== agentRevision || agentMutations) return null;
  agentSnap = snap;
  return snap;
}
function startAgentPoll() {
  stopAgentPoll();
  agentTimer = setInterval(async () => {
    if (agentPollBusy || agentMutations) return;
    agentPollBusy = true;
    try {
      const snap = await readAgentSnapshot();
      if (snap) {
        renderAgent();
        if (!snap.task || snap.task.status !== "running") stopAgentPoll();
      }
    } catch (_) {} finally { agentPollBusy = false; }
  }, 300);
}
async function agentAct(name, args) {
  const revision = ++agentRevision;
  agentMutations++;
  try {
    const snap = await rpc(name, args || {});
    if (revision === agentRevision) {
      agentSnap = snap;
      renderAgent();
    }
    return snap;
  } finally { agentMutations--; }
}
function agentGrantSummary() {
  const g = agentSnap && agentSnap.grant;
  if (!agentSnap || !agentSnap.connected)
    return t("ui.agent.grant.summary.disconnected");
  const ops = [g.read ? t("ui.agent.grant.op.read") : "",
               g.annotate ? t("ui.agent.grant.op.annotate") : "",
               g.edit ? t("ui.agent.grant.op.edit") : ""].filter(Boolean).join(" / ");
  return t("ui.agent.grant.summary", g.docs.length, ops);
}
function canAgentRead(docId) {
  const g = agentSnap && agentSnap.grant;
  return !!(agentSnap && agentSnap.connected && g.read && g.docs.indexOf(docId) >= 0);
}

function showAgent() {
  showOnly("agent");
  $("#docTitle").textContent = t("ui.agent.entry");
  $("#docSub").textContent = "";
  $("#statusText").textContent = agentGrantSummary();
  $("#statusSave").textContent = "";
  return refreshAgentState();
}
async function refreshAgentState() {
  const snap = await readAgentSnapshot();
  if (!snap) return;
  renderAgent();
  if (agentSnap.task && agentSnap.task.status === "running") startAgentPoll();
  else stopAgentPoll();
}

function renderAgentChrome() {
  // titlebar entry carries the live task status (prototype taskBanner)
  const task = agentSnap && agentSnap.task;
  $("#agentBtn").textContent = task
    ? t("ui.agent.entry.status", t(AGENT_STATUS_KEY(task.status)))
    : t("ui.agent.entry");
  $("#statusText").textContent = agentGrantSummary();
}

function agentDocById(id) {
  return (agentSnap.docs || []).find(d => d.id === id) || null;
}
function agentLayoutOf(docId, page) {
  const key = docId + ":" + page;
  const l = (agentSnap.layouts || []).find(x => x.key === key);
  return l ? l.value : "portrait";
}

function renderAgent() {
  if (!agentSnap) return;
  renderAgentChrome();
  const task = agentSnap.task;
  const intro = $("#agentIntro"), tv = $("#agentTaskView");
  if (!task) {
    intro.hidden = false; tv.hidden = true;
    renderAgentIntro();
    return;
  }
  intro.hidden = true; tv.hidden = false;
  renderAgentTask();
}

function renderAgentIntro() {
  $("#agentObjective").value = agentForm.objective;
  $("#agentKeywords").value = agentForm.keywords;
  const wrap = $("#agentTaskDocs"); wrap.innerHTML = "";
  agentSnap.docs.forEach(d => {
    const label = document.createElement("label");
    label.className = "agent-scope-row";
    const can = canAgentRead(d.id);
    label.innerHTML = '<input type="checkbox" value="' + esc(d.id) + '"' +
      (agentForm.docs.indexOf(d.id) >= 0 ? " checked" : "") + '>' +
      '<span><span>' + esc(d.name) + '</span><small class="muted">' +
      esc(t("ui.agent.task.doc-meta", d.pages, can ? t("ui.agent.task.can-read") : t("ui.agent.task.not-authorized"))) +
      '</small></span>';
    wrap.appendChild(label);
  });
  $("#agentStartBtn").textContent = agentSnap.connected
    ? t("ui.agent.task.start") : t("ui.agent.task.connect-start");
  $("#agentConnDot").className = "dot" + (agentSnap.connected ? " on" : "");
  $("#agentConnText").textContent = agentGrantSummary();
}

function renderAgentSteps(task) {
  const ol = $("#agentSteps"); ol.innerHTML = "";
  const names = [t("ui.agent.step.0"), t("ui.agent.step.1"), t("ui.agent.step.2"), t("ui.agent.step.3")];
  names.forEach((name, i) => {
    const li = document.createElement("li");
    const phase = task.phase;
    const cls = phase > i ? "done" : phase === i ? "current" : "";
    if (cls) li.className = cls;
    const num = phase > i ? "✓" : String(i + 1);
    const state = phase > i ? t("ui.agent.step.done")
      : (phase === i && task.status === "running") ? t("ui.agent.step.current") : t("ui.agent.step.todo");
    li.innerHTML = '<span class="step-number">' + num + '</span><span class="step-name"></span><small class="step-state"></small>';
    $(".step-name", li).textContent = name;
    $(".step-state", li).textContent = state;
    ol.appendChild(li);
  });
}

function renderAgentTask() {
  const task = agentSnap.task;
  $("#agentTaskObjective").textContent = task.objective;
  $("#agentTaskMeta").textContent = t("ui.agent.taskbar.meta",
    task.docs.length, task.keywords, t(AGENT_STATUS_KEY(task.status)));
  renderAgentSteps(task);
  $("#agentProgress").hidden = task.status !== "running";
  renderAgentActions(task);
  renderAgentNotice(task);
  renderAgentEvidence();
  renderAgentProposals();
}

function renderAgentActions(task) {
  const box = $("#agentTaskActions"); box.innerHTML = "";
  const mk = (label, cls, fn) => {
    const b = document.createElement("button");
    b.className = "btn " + cls; b.textContent = label;
    b.addEventListener("click", fn); box.appendChild(b); return b;
  };
  if (task.status === "running") mk(t("ui.agent.stop"), "", () => agentAct("agent-stop").then(() => announce(t("ui.agent.toast.task-stopped"))).catch(e => announce(e.message)));
  if (task.status === "running" || task.status === "review")
    mk(t("ui.agent.takeover"), "", () => agentAct("agent-takeover").then(() => announce(t("ui.agent.toast.taken-over"))).catch(e => announce(e.message)));
  if (["failed", "cancelled", "paused"].indexOf(task.status) >= 0)
    mk(agentSnap.connected ? t("ui.agent.resume") : t("ui.agent.reauthorize"), "primary", () => agentResumeClicked());
  mk(t("ui.agent.new-task"), "", agentNewTaskClicked);
}

function agentResumeClicked() {
  const task = agentSnap.task;
  if (!agentSnap.connected || !task.docs.every(canAgentRead)) {
    if (!agentSnap.connected) { announce(t("ui.agent.toast.resume-needs-grant")); openAgentGrantDialog(); }
    else announce(t("ui.agent.toast.resume-needs-grant"));
    return;
  }
  agentAct("agent-resume").then(() => { startAgentPoll(); }).catch(e => announce(e.message));
}

function agentNewTaskClicked() {
  const running = agentSnap.task && agentSnap.task.status === "running";
  agentConfirm(running ? t("ui.agent.new.title.running") : t("ui.agent.new.title"),
               running ? t("ui.agent.new.body.running") : t("ui.agent.new.body"),
               [running ? t("ui.agent.new.confirm.running") : t("ui.agent.new.confirm")],
               () => { agentAct("agent-new-task"); });
}

function renderAgentNotice(task) {
  const bar = $("#agentNotice"), txt = $("#agentNoticeText"), go = $("#agentNoticeGo");
  go.innerHTML = "";
  let body = "";
  if (task.status === "failed") {
    body = t("ui.agent.notice.failed", task.error || "");
    const b = document.createElement("button");
    b.className = "btn"; b.textContent = t("ui.agent.settings.adjust");
    b.addEventListener("click", openAgentGrantDialog);
    go.appendChild(b);
  } else if (task.status === "paused") body = t("ui.agent.notice.paused");
  else if (task.status === "cancelled") body = t("ui.agent.notice.cancelled");
  bar.hidden = !body;
  txt.textContent = body;
}

function renderAgentEvidence() {
  const list = $("#agentEvidenceList"); list.innerHTML = "";
  const ev = agentSnap.evidence || [];
  $("#agentEvidenceCount").textContent = String(ev.length);
  const task = agentSnap.task;
  if (!ev.length && task.status === "running") {
    list.innerHTML = '<div class="agent-empty"></div>';
    $(".agent-empty", list).textContent = t("ui.agent.evidence.searching");
    return;
  }
  if (!ev.length) {
    const box = document.createElement("div"); box.className = "agent-empty";
    box.innerHTML = '<div class="et"></div><div class="eb"></div>';
    $(".et", box).textContent = t("ui.agent.evidence.empty-title");
    $(".eb", box).textContent = t("ui.agent.evidence.empty-body");
    const b = document.createElement("button");
    b.className = "btn"; b.textContent = t("ui.agent.new-task");
    b.addEventListener("click", agentNewTaskClicked);
    box.appendChild(b);
    list.appendChild(box);
    return;
  }
  ev.forEach(e => {
    const d = agentDocById(e.documentId);
    const card = document.createElement("article");
    card.className = "agent-evidence";
    card.innerHTML = '<div class="row"><span class="tiny muted loc"></span><span class="sp"></span><span class="agent-label"></span></div>' +
      '<p class="quote"></p>' +
      '<div class="acts"></div>' +
      '<details><summary></summary><p class="anchor-meta"></p><p class="anchor-src" data-i18n="ui.agent.evidence.anchor.source"></p></details>';
    $(".loc", card).textContent = (d ? d.name : e.documentId) + " · " + t("ui.notes.page", e.anchor.pageIndex + 1);
    $(".agent-label", card).textContent = t("ui.agent.evidence.source-label");
    $(".quote", card).textContent = e.anchor.quote;
    $("summary", card).textContent = t("ui.agent.evidence.anchor-title");
    $(".anchor-meta", card).textContent = t("ui.agent.evidence.anchor.meta",
      e.anchor.revision, e.anchor.pageIndex + 1, "[" + e.anchor.rectMilli.join(", ") + "]");
    $(".anchor-src", card).textContent = t("ui.agent.evidence.anchor.source");
    const acts = $(".acts", card);
    const mkAct = (label, fn) => {
      const b = document.createElement("button");
      b.className = "btn"; b.textContent = label; b.addEventListener("click", fn);
      acts.appendChild(b);
    };
    mkAct(t("ui.agent.evidence.check-source"), () => showAgentDoc(e.documentId, e.anchor.pageIndex + 1));
    mkAct(t("ui.agent.evidence.copy-cite"), () => {
      const cite = "「" + e.anchor.quote + "」\n——《" + (d ? d.name : e.documentId) + "》" +
        t("ui.notes.page", e.anchor.pageIndex + 1) + " · " + t("ui.agent.evidence.anchor.source");
      if (navigator.clipboard) navigator.clipboard.writeText(cite).then(() => announce(t("ui.card.copied")));
    });
    mkAct(t("ui.agent.evidence.propose-layout"), () => agentProposeLayout(e));
    list.appendChild(card);
  });
  const audit = document.createElement("details");
  audit.className = "agent-audit";
  const entries = (agentSnap.audit || []).filter(a => !agentSnap.task || a.taskId === agentSnap.task.id);
  audit.innerHTML = '<summary></summary><ol></ol>';
  $("summary", audit).textContent = t("ui.agent.audit.summary", entries.length);
  const ol = $("ol", audit);
  entries.forEach(a => {
    const li = document.createElement("li");
    const time = new Date(a.atMs);
    li.textContent = time.toLocaleTimeString() + " · " + (a.message || a.action);
    ol.appendChild(li);
  });
  list.appendChild(audit);
}

function agentProposeLayout(e) {
  const dup = (agentSnap.proposals || []).some(p =>
    p.type === "layout" && p.status === "pending" &&
    p.documentId === e.documentId && p.anchor.pageIndex === e.anchor.pageIndex);
  if (dup) { announce(t("ui.agent.toast.duplicate-layout")); return; }
  agentAct("agent-propose-layout", { evidenceId: e.id })
    .then(() => announce(t("ui.agent.toast.layout-proposed")))
    .catch(err => announce(err.message));
}

function renderAgentProposals() {
  const list = $("#agentProposalList"); list.innerHTML = "";
  const ps = agentSnap.proposals || [];
  const pending = ps.filter(p => p.status === "pending");
  const chosen = pending.filter(p => p.selected);
  $("#agentPendingCount").textContent = String(pending.length);
  $("#agentApplyNote").textContent = t("ui.agent.apply-note", chosen.length);
  $("#agentApplyBtn").disabled = !chosen.length || agentSnap.task.status === "running";
  $("#agentRejectSelBtn").disabled = !chosen.length || agentSnap.task.status === "running";
  $("#agentUndoBtn").hidden = !(agentSnap.transactions || []).length;
  $("#agentUndoBtn").textContent = t("ui.agent.undo-last");
  if (!ps.length) {
    list.innerHTML = '<div class="agent-empty"></div>';
    $(".agent-empty", list).textContent = t("ui.agent.proposals.empty");
    return;
  }
  ps.forEach(p => {
    const d = agentDocById(p.documentId);
    const card = document.createElement("article");
    card.className = "agent-proposal " + p.status;
    card.innerHTML = '<div class="row"><label class="row grow"></label><span class="status"></span></div>' +
      '<div class="tiny muted meta"></div>';
    const grow = $(".grow", card);
    grow.innerHTML = '<input type="checkbox">' +
      '<span><span class="ptype"></span></span>';
    const cb = $("input", grow);
    cb.checked = !!(p.selected && p.status === "pending");
    cb.disabled = p.status !== "pending";
    cb.addEventListener("change", () =>
      agentAct("agent-update-proposal", { id: p.id, note: p.note, selected: cb.checked }));
    $(".ptype", card).textContent = p.type === "annotation"
      ? t("ui.agent.proposal.type.annotation") : t("ui.agent.proposal.type.layout");
    $(".status", card).textContent = t("ui.agent.proposal.status." + p.status);
    $(".status", card).className = "status " + p.status;
    $(".meta", card).textContent = t("ui.agent.proposal.meta",
      d ? d.name : p.documentId, p.anchor.pageIndex + 1, p.baseRevision);
    if (p.type === "annotation") {
      const quote = document.createElement("p");
      quote.className = "quote"; quote.textContent = p.anchor.quote;
      card.appendChild(quote);
      const lab = document.createElement("label");
      lab.className = "tiny muted"; lab.textContent = t("ui.agent.proposal.note-label");
      const ta = document.createElement("textarea");
      ta.rows = 2; ta.value = p.note; ta.disabled = p.status !== "pending";
      ta.addEventListener("input", () => {
        p.note = ta.value;
        clearTimeout(ta._t);
        ta._t = setTimeout(() =>
          agentAct("agent-update-proposal", { id: p.id, note: ta.value, selected: cb.checked }), 250);
      });
      card.appendChild(lab); card.appendChild(ta);
    } else {
      const dir = document.createElement("p");
      dir.className = "tiny muted";
      dir.textContent = t("ui.agent.proposal.before-after",
        p.before === "landscape" ? t("ui.agent.doc.layout-landscape") : t("ui.agent.doc.layout-portrait"),
        p.after === "landscape" ? t("ui.agent.doc.layout-landscape") : t("ui.agent.doc.layout-portrait"));
      const note = document.createElement("p");
      note.className = "tiny muted";
      note.textContent = t("ui.agent.proposal.layout-note");
      card.appendChild(dir); card.appendChild(note);
    }
    const acts = document.createElement("div");
    acts.className = "acts";
    const view = document.createElement("button");
    view.className = "btn"; view.textContent = t("ui.agent.proposal.check-source");
    view.addEventListener("click", () => showAgentDoc(p.documentId, p.anchor.pageIndex + 1));
    acts.appendChild(view);
    if (p.status === "pending") {
      const rej = document.createElement("button");
      rej.className = "btn danger"; rej.textContent = t("ui.agent.proposal.reject");
      rej.addEventListener("click", () => agentAct("agent-reject-proposal", { id: p.id }));
      acts.appendChild(rej);
    }
    card.appendChild(acts);
    list.appendChild(card);
  });
}

// ---- grant dialog ----------------------------------------------------------
function openAgentGrantDialog() {
  const g = (agentSnap && agentSnap.connected) ? agentSnap.grant : { docs: agentForm.docs.slice(), read: true, annotate: false, edit: false };
  $("#agentGrantTitle").textContent = (agentSnap && agentSnap.connected)
    ? t("ui.agent.grant.title.adjust") : t("ui.agent.grant.title.connect");
  const docs = $("#agentGrantDocs"); docs.innerHTML = "";
  agentSnap.docs.forEach(d => {
    const label = document.createElement("label");
    label.className = "agent-grant-row";
    label.innerHTML = '<input type="checkbox" value="' + esc(d.id) + '"' +
      (g.docs.indexOf(d.id) >= 0 ? " checked" : "") + '>' +
      '<span><span>' + esc(d.name) + '</span><small class="muted" data-i18n="ui.agent.grant.doc-sub"></small></span>';
    docs.appendChild(label);
  });
  $("#grantRead").checked = g.read;
  $("#grantAnnotate").checked = g.annotate;
  $("#grantEdit").checked = g.edit;
  $("#agentGrantError").hidden = true;
  applyI18n();
  $("#agentGrantDialog").showModal();
}

async function submitAgentGrant() {
  const docs = $$("#agentGrantDocs input").filter(x => x.checked).map(x => x.value);
  if (!docs.length) { $("#agentGrantError").hidden = false; return; }
  const grant = { docs, read: $("#grantRead").checked, annotate: $("#grantAnnotate").checked, edit: $("#grantEdit").checked };
  try {
    await agentAct("agent-connect", { grant });
    $("#agentGrantDialog").close();
    announce(t("ui.agent.toast.grant-updated"));
    if (agentStartAfterGrant) { agentStartAfterGrant = false; startAgentTask(); }
  } catch (err) { $("#agentGrantError").hidden = false; $("#agentGrantError").textContent = err.message; }
}

// ---- task form -------------------------------------------------------------
function startAgentTask() {
  agentForm.objective = $("#agentObjective").value.trim();
  agentForm.keywords = $("#agentKeywords").value.trim();
  agentForm.docs = $$("#agentTaskDocs input").filter(x => x.checked).map(x => x.value);
  $("#agentFormError").hidden = true;
  if (!agentForm.objective || !agentForm.keywords || !agentForm.docs.length) {
    $("#agentFormError").textContent = t("ui.agent.task.form-error");
    $("#agentFormError").hidden = false;
    return;
  }
  if (!agentSnap.connected || !agentForm.docs.every(canAgentRead)) {
    agentStartAfterGrant = true;
    openAgentGrantDialog();
    return;
  }
  agentAct("agent-start", { objective: agentForm.objective, keywords: agentForm.keywords, docs: agentForm.docs })
    .then(() => { startAgentPoll(); })
    .catch(err => { $("#agentFormError").textContent = err.message; $("#agentFormError").hidden = false; });
}

// ---- apply / undo ----------------------------------------------------------
async function agentApplyClicked() {
  const ids = (agentSnap.proposals || [])
    .filter(p => p.status === "pending" && p.selected).map(p => p.id);
  if (!ids.length) return;
  let plan;
  try { plan = await rpc("agent-apply-preview", { ids }); }
  catch (err) { announce(err.message); return; }
  if (plan.blocked) {
    $("#agentBlockedBody").textContent = t("ui.agent.blocked.body", plan.blocked);
    $("#agentBlockedDialog").showModal();
    return;
  }
  $("#agentApplyTitle").textContent = t("ui.agent.apply.title");
  $("#agentApplySummary").textContent = t("ui.agent.apply.summary",
    plan.annotationCount, plan.layoutCount, plan.documents.length);
  const ul = $("#agentApplyDocs"); ul.innerHTML = "";
  plan.documents.forEach((name, i) => {
    const li = document.createElement("li");
    li.textContent = t("ui.agent.apply.docs-line", name, plan.revisions[i]);
    ul.appendChild(li);
  });
  $("#agentApplyScopeNote").textContent = plan.oneTime
    ? t("ui.agent.apply.one-time") : t("ui.agent.apply.in-scope");
  const ok = $("#agentApplyOk");
  ok.textContent = plan.oneTime ? t("ui.agent.apply.one-time-apply") : t("ui.agent.apply.apply");
  ok.onclick = () => {
    $("#agentApplyDialog").close();
    agentAct("agent-apply", { ids, oneTime: plan.oneTime, grantVersion: plan.grantVersion })
      .then(() => announce(t("ui.agent.toast.applied")))
      .catch(err => announce(err.message));
  };
  $("#agentApplyDialog").showModal();
}

function agentConfirm(title, body, labels, onOk) {
  $("#agentConfirmTitle").textContent = title;
  $("#agentConfirmBody").textContent = body;
  const box = $("#agentConfirmActions"); box.innerHTML = "";
  const cancel = document.createElement("button");
  cancel.className = "btn"; cancel.textContent = t("ui.password.cancel");
  cancel.addEventListener("click", () => $("#agentConfirmDialog").close());
  box.appendChild(cancel);
  labels.forEach((label, i) => {
    const b = document.createElement("button");
    b.className = "btn" + (i === labels.length - 1 ? " primary" : "");
    b.textContent = label;
    b.addEventListener("click", () => { $("#agentConfirmDialog").close(); onOk(b); });
    box.appendChild(b);
  });
  $("#agentConfirmDialog").showModal();
}

// ---- evidence source view (sample PDF-layout sheet) ------------------------
function showAgentDoc(documentId, page) {
  agentDoc = { documentId, page };
  const d = agentDocById(documentId);
  if (!d) return;
  const block = d.blocks.find(b => b.page === page);
  const notes = (agentSnap.notes || []).filter(n => n.documentId === documentId && n.page === page);
  const landscape = agentLayoutOf(documentId, page) === "landscape";
  showOnly("agent-doc");
  $("#docTitle").textContent = d.name;
  $("#docSub").textContent = t("ui.agent.doc.docsub", d.revision, page, d.pages);
  const prose = $("#agentDocProse");
  prose.innerHTML = "";
  const sheet = document.createElement("article");
  sheet.className = "agent-sheet-inner" + (landscape ? " landscape" : "");
  sheet.innerHTML = '<div class="sheet-head"></div><h2></h2>' +
    '<p data-i18n="ui.agent.doc.sheet-intro"></p>' +
    '<div class="located"><span class="agent-label"></span><p class="quote"></p></div>' +
    '<p class="tiny muted" data-i18n="ui.agent.doc.sheet-note"></p>';
  $(".sheet-head", sheet).textContent = "SAMPLE SHEET / " + d.id.toUpperCase();
  $("h2", sheet).textContent = block ? block.title : d.name;
  $(".located .agent-label", sheet).textContent = t("ui.agent.doc.located-label", page);
  $(".located .quote", sheet).innerHTML = "";
  const q = $(".located .quote", sheet);
  if (notes.length) { const mk = document.createElement("mark"); mk.textContent = block ? block.text : ""; q.appendChild(mk); }
  else q.textContent = block ? block.text : "";
  prose.appendChild(sheet);
  (notes || []).forEach(n => {
    const pn = document.createElement("div");
    pn.className = "page-note";
    pn.innerHTML = '<span class="tiny muted"></span><p></p>';
    $(".tiny", pn).textContent = t("ui.agent.proposal.status.applied") + " · Agent";
    $("p", pn).textContent = n.note;
    sheet.appendChild(pn);
  });
  const intro = document.createElement("p");
  intro.className = "tiny muted"; intro.textContent = t("ui.agent.doc.sheet-note");
  const folio = document.createElement("div");
  folio.className = "folio";
  folio.innerHTML = '<span></span><span class="folio-page"></span>';
  $("span", folio).textContent = d.name + " · " + t("ui.agent.settings.local-label");
  $(".folio-page", folio).textContent = String(page);
  sheet.appendChild(folio);
  $("#agentDocReader").className = "reader paper" + (landscape ? " landscape-sheet" : "");
  $("#agentDocReader").scrollTop = 0;
  $("#agentDocNotesBtn").textContent = t("ui.agent.doc.notes-btn", notes.length);
}

function showAgentDocNotes() {
  if (!agentDoc) return;
  const notes = (agentSnap.notes || []).filter(n =>
    n.documentId === agentDoc.documentId && n.page === agentDoc.page);
  const lines = notes.length
    ? notes.map(n => n.note).join("\n")
    : t("ui.agent.doc.notes-empty");
  agentConfirm(t("ui.agent.doc.notes-title", notes.length), lines, [t("ui.password.cancel")], () => {});
}

// ---- settings integration --------------------------------------------------
function renderAgentSettings() {
  if (!agentSnap) return;
  $("#agentGrantSummary").textContent = agentGrantSummary();
  const rows = $("#agentDocRows"); rows.innerHTML = "";
  agentSnap.docs.forEach(d => {
    const row = document.createElement("div");
    row.className = "grow";
    row.innerHTML = '<span class="meta"><span class="nm"></span><small class="sub"></small></span><span class="sp"></span><span class="state"></span>';
    $(".nm", row).textContent = d.name;
    $(".sub", row).textContent = t("ui.agent.settings.doc-note", d.pages, d.revision);
    const on = canAgentRead(d.id);
    $(".state", row).textContent = on ? t("ui.agent.grant.state.authorized") : t("ui.agent.grant.state.unauthorized");
    if (on) $(".state", row).className = "state on";
    rows.appendChild(row);
  });
  $("#agentConnectBtn").textContent = agentSnap.connected
    ? t("ui.agent.settings.adjust") : t("ui.agent.settings.connect");
  $("#agentConnectBtn").classList.toggle("primary", !agentSnap.connected);
  $("#agentRevokeBtn").hidden = !agentSnap.connected;
}

function wireAgent() {
  $("#agentBtn").addEventListener("click", () => showAgent().catch(e => announce(e.message)));
  $("#agentStartBtn").addEventListener("click", startAgentTask);
  $("#agentViewGrantsBtn").addEventListener("click", openAgentGrantDialog);
  $("#agentConnectBtn").addEventListener("click", openAgentGrantDialog);
  $("#agentRevokeBtn").addEventListener("click", () =>
    agentAct("agent-revoke").then(() => announce(t("ui.agent.toast.revoked"))).catch(e => announce(e.message)));
  $("#agentOpenTaskBtn").addEventListener("click", () => showAgent().catch(e => announce(e.message)));
  $("#agentGrantOk").addEventListener("click", () => submitAgentGrant().catch(e => announce(e.message)));
  $("#agentGrantCancel").addEventListener("click", () => { $("#agentGrantDialog").close(); agentStartAfterGrant = false; });
  $("#agentApplyBtn").addEventListener("click", () => agentApplyClicked());
  $("#agentApplyBack").addEventListener("click", () => $("#agentApplyDialog").close());
  $("#agentRejectSelBtn").addEventListener("click", () => agentAct("agent-reject-selected"));
  $("#agentUndoBtn").addEventListener("click", () =>
    agentConfirm(t("ui.agent.undo.title"), t("ui.agent.undo.body"), [t("ui.agent.undo.confirm")],
      () => agentAct("agent-undo").then(() => announce(t("ui.agent.toast.undone"))).catch(e => announce(e.message))));
  $("#agentExportBtn").addEventListener("click", async () => {
    try {
      const b64 = await rpc("agent-export-record");
      download("booklight-agent-task.json", b64ToText(b64));
      announce(t("ui.agent.toast.exported"));
    } catch (err) { announce(err.message); }
  });
  $("#agentBlockedCancel").addEventListener("click", () => $("#agentBlockedDialog").close());
  $("#agentBlockedRefresh").addEventListener("click", () => {
    $("#agentBlockedDialog").close();
    agentAct("agent-refresh-proposals").then(() => announce(t("backend.agent.refreshed"))).catch(e => announce(e.message));
  });
  $("#agentDocNotesBtn").addEventListener("click", showAgentDocNotes);
  $("#agentDocBackBtn").addEventListener("click", () => { agentDoc = null; showAgent().catch(() => {}); });
}

// ---- S4 e2e journey steps (appended by runJourney) ------------------------
async function runS4Steps(step) {
  await step("s4-settings-open", async () => {
    await showSettings();
    if ($("#view-settings").hidden) throw new Error("settings hidden");
    if (!$$("#setPreset option").length) throw new Error("no presets");
    return $$("#setPreset option").length;
  });
  await step("s4-settings-save", async () => {
    $$("#setView button").forEach(x => x.classList.toggle("on", x.dataset.v === "double"));
    await saveSettings();
    if (settings.viewMode !== "double") throw new Error("viewMode not saved");
    return settings.viewMode;
  });
  await step("s4-settings-theme", async () => {
    const b = $$("#setTheme button").find(x => x.dataset.v === "sepia");
    b.click(); await new Promise(r => setTimeout(r, 200));
    if (readTheme !== "sepia") throw new Error("theme not saved");
    return readTheme;
  });
  await step("s4-research-open", async () => {
    await showResearch();
    if ($("#view-research").hidden) throw new Error("research hidden");
    return docs.length;
  });
  await step("s4-research-search", async () => {
    $("#resQuery").value = "Alpha";
    const n = await runSearch();
    if (!n) throw new Error("no hits");
    if (!$$("#resResults .rcard").length) throw new Error("no cards");
    return n;
  });
  await step("s4-research-pin", async () => {
    const before = await renderDeck();
    await pinHit(resHits[0]);
    const after = await renderDeck();
    if (after !== before + 1) throw new Error("deck not grown");
    return after;
  });
  await step("s4-ai-open", async () => {
    await openPath(docs.find(d => d.kind === "epub").path);
    toggleInspector();
    if ($("#inspector").hidden) throw new Error("inspector hidden");
    return aiMode;
  });
  await step("s4-ai-preview", async () => {
    $("#aiInput").value = "What is this chapter about?";
    await aiSend();
    if (!$("#aiPreview").open) throw new Error("preview not open");
    const txt = $("#pvBody").textContent;
    if (!txt || txt.includes("{0}")) throw new Error("preview body unfilled");
    $("#pvCancel").click();
    return txt.length;
  });
}

// Pixel-evidence stage for S4: research results + citation deck on screen.
async function runS4Stage() {
  const steps = {};
  const step = async (id, fn) => {
    try { const detail = await fn(); steps[id] = { ok: true, detail: String(detail ?? "") }; }
    catch (err) { steps[id] = { ok: false, detail: err.message }; }
  };
  const fx = await post("/api/host/e2e_fixtures", {});
  await step("open-epub", async () => { await openPath(fx.json.epub); return active.view.chapters; });
  await step("open-pdf", async () => { await openPath(fx.json.pdf); return active.pageCount; });
  await step("research", async () => {
    await showResearch();
    $("#resQuery").value = "Alpha";
    const n = await runSearch();
    if (!n) throw new Error("no hits");
    await pinHit(resHits[0]);
    return n;
  });
  const ok = Object.values(steps).every(s => s.ok);
  await post("/api/host/e2e_report", { payload: { phase: "done", ok, stepCount: Object.keys(steps).length, steps,
    state: { researchHidden: $("#view-research").hidden, cards: $$("#resResults .rcard").length, deck: $$("#deckList .ccard").length } } });
}

// ---- drop mask (welcome/drop-mask) -----------------------------------------
let dragDepth = 0;
function showDropMask(on) { $("#dropmask").hidden = !on; }
function wireDrop() {
  window.addEventListener("dragenter", e => { e.preventDefault(); dragDepth++; showDropMask(true); });
  window.addEventListener("dragover", e => { e.preventDefault(); showDropMask(true); });
  window.addEventListener("dragleave", e => { e.preventDefault(); dragDepth = Math.max(0, dragDepth - 1); if (!dragDepth) showDropMask(false); });
  window.addEventListener("drop", async e => {
    e.preventDefault(); dragDepth = 0; showDropMask(false);
    const f = e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files[0];
    if (!f) return;
    try { await openDropped(f); }
    catch (err) { announce(t("ui.open-failed") + " " + err.message); }
  });
}
async function openDropped(f) {
  if (!/\.(pdf|epub)$/i.test(f.name)) throw new Error(t("ui.filter.documents"));
  const buf = new Uint8Array(await f.arrayBuffer());
  const sc = await post("/api/host/scratch", { data: bytesToB64(buf) });
  const dest = dirName(sc.json.path) + f.name;
  await post("/api/host/write", { path: dest, data: bytesToB64(buf) });
  await openPath(dest);
}

// ---- S5 reading-quality pixel evidence ------------------------------------
function cssVar(name) {
  return getComputedStyle(document.documentElement).getPropertyValue(name).trim();
}
function hexToRgb(hex) {
  const h = hex.replace("#", "");
  const n = parseInt(h.length === 3 ? h.split("").map(c => c + c).join("") : h, 16);
  return "rgb(" + ((n >> 16) & 255) + ", " + ((n >> 8) & 255) + ", " + (n & 255) + ")";
}
function tokenColor(name) {
  const d = document.createElement("div");
  d.style.background = cssVar(name);
  document.body.appendChild(d);
  const c = getComputedStyle(d).backgroundColor;
  d.remove();
  return c;
}
function readerBg() { return getComputedStyle($("#reader")).backgroundColor; }
function readerInk() { return getComputedStyle($("#reader")).color; }
async function runS5Stage() {
  const steps = {};
  const step = async (id, fn) => {
    try { const detail = await fn(); steps[id] = { ok: true, detail: String(detail ?? "") }; }
    catch (err) { steps[id] = { ok: false, detail: err.message }; }
  };
  const fx = await post("/api/host/e2e_fixtures", {});
  settings = await rpc("save-reading-prefs", { theme: "paper", fontScalePermille: 1000 });
  readTheme = "paper"; fontPermille = 1000; applyTheme();
  await step("open-pdf", async () => { await openPath(fx.json.pdf); await new Promise(r => setTimeout(r, 400)); return active.pageCount; });
  await step("ink-token", async () => {
    const spans = active.shell.tl.querySelectorAll("span");
    const range = document.createRange();
    range.setStart(spans[0], 0); range.setEnd(spans[1], spans[1].childNodes.length || 1);
    const sel = window.getSelection(); sel.removeAllRanges(); sel.addRange(range);
    onPdfSelect(); await addAnnotation("yellow", "highlight");
    window.getSelection().removeAllRanges();
    const hl = $("#prose .hl-layer .hl.highlight.yellow");
    if (!hl) throw new Error("no ink");
    const got = getComputedStyle(hl).backgroundColor;
    const want = tokenColor("--hl-yellow");
    if (got !== want) throw new Error("ink " + got + " != " + want);
    if (getComputedStyle(hl).opacity !== "0.45") throw new Error("ink opacity");
    return got;
  });
  await step("underline-accent", async () => {
    const spans = active.shell.tl.querySelectorAll("span");
    const range = document.createRange();
    range.setStart(spans[1], 0); range.setEnd(spans[Math.min(2, spans.length - 1)], 1);
    const sel = window.getSelection(); sel.removeAllRanges(); sel.addRange(range);
    onPdfSelect(); await addAnnotation("", "underline");
    window.getSelection().removeAllRanges();
    const ul = $$("#prose .hl-layer .hl.underline").pop();
    if (!ul) throw new Error("no underline ink");
    const got = getComputedStyle(ul).borderBottomColor;
    if (got !== tokenColor("--accent")) throw new Error("underline " + got);
    return got;
  });
  await step("sel-precision", async () => {
    const spans = active.shell.tl.querySelectorAll("span");
    const range = document.createRange();
    range.setStart(spans[0], 0); range.setEnd(spans[1], spans[1].childNodes.length || 1);
    const sel = window.getSelection(); sel.removeAllRanges(); sel.addRange(range);
    onPdfSelect();
    const want = [...range.getClientRects()].filter(r => r.width > 1 && r.height > 1);
    await addAnnotation("blue", "highlight");
    window.getSelection().removeAllRanges();
    const got = $$("#prose .hl-layer .hl.highlight.blue").slice(-want.length).map(el => el.getBoundingClientRect());
    if (got.length !== want.length) throw new Error("ink rects " + got.length + " != " + want.length);
    let worst = 1;
    for (let i = 0; i < want.length; i++) {
      const a = want[i], g = got[i];
      const ix = Math.max(0, Math.min(a.right, g.right) - Math.max(a.left, g.left));
      const iy = Math.max(0, Math.min(a.bottom, g.bottom) - Math.max(a.top, g.top));
      const inter = ix * iy;
      const ua = a.width * a.height + g.width * g.height - inter;
      worst = Math.min(worst, inter / ua);
    }
    if (worst < 0.8) throw new Error("ink IoU " + worst.toFixed(2));
    return worst.toFixed(2);
  });
  await step("open-epub", async () => { await openPath(fx.json.epub); return active.view.chapters; });
  await step("measure", () => {
    const cs = getComputedStyle($("#prose"));
    if (cs.maxWidth !== "608px") throw new Error("measure " + cs.maxWidth);
    if (cs.paddingTop !== "40px") throw new Error("padding " + cs.paddingTop);
    return cs.maxWidth;
  });
  await step("serif", () => {
    const p = $("#prose p");
    if (!p) throw new Error("no prose");
    const cs = getComputedStyle(p);
    if (!/Georgia/.test(cs.fontFamily) || !/serif\s*$/.test(cs.fontFamily)) throw new Error("family " + cs.fontFamily);
    const ratio = parseFloat(cs.lineHeight) / parseFloat(cs.fontSize);
    if (Math.abs(ratio - 1.9) > 0.01) throw new Error("line-height " + ratio);
    if (cs.textAlign !== "justify") throw new Error("align " + cs.textAlign);
    return cs.fontFamily;
  });
  await step("citeblock", () => {
    const bq = document.createElement("blockquote");
    bq.textContent = "A cited passage.";
    $("#prose").appendChild(bq);
    const cs = getComputedStyle(bq);
    const fontSize = cs.fontSize, lh = cs.lineHeight, blw = cs.borderLeftWidth, op = cs.opacity, ff = cs.fontFamily;
    bq.remove();
    const ratio = parseFloat(lh) / parseFloat(fontSize);
    const ok = fontSize === "15px" && Math.abs(ratio - 1.8) < 0.01 &&
      Math.abs(parseFloat(blw) - 3) < 0.5 && op === "0.88" && /Georgia/.test(ff);
    if (!ok) throw new Error("citeblock " + fontSize + "/" + ratio + "/" + blw + "/" + op);
    return fontSize;
  });
  await step("pagination", async () => {
    const widths = [];
    for (const ch of [1, 2]) {
      await gotoChapter(ch);
      const m = getComputedStyle($("#prose"));
      widths.push(m.maxWidth);
      if ($("#prose").scrollWidth > $("#prose").clientWidth + 1) throw new Error("h-overflow ch" + ch);
    }
    if (widths[0] !== widths[1] || widths[0] !== "608px") throw new Error("measure drift " + widths);
    await gotoChapter(1);
    return widths.join(",");
  });
  await step("scroll-feel", async () => {
    const r = $("#reader");
    // reduced motion disables the smooth-scroll feel by contract; the
    // assertion branches on it instead of failing the journey
    const wantSmooth = !matchMedia("(prefers-reduced-motion: reduce)").matches;
    if (wantSmooth && getComputedStyle(r).scrollBehavior !== "smooth")
      throw new Error("scroll-behavior");
    if (!wantSmooth && getComputedStyle(r).scrollBehavior === "smooth")
      throw new Error("reduced-motion not honored");
    const saved = $("#prose").innerHTML;
    for (let i = 0; i < 40; i++) {
      const p = document.createElement("p");
      p.textContent = "Scroll feel probe paragraph " + i + ". The quick brown fox jumps over the lazy dog.";
      $("#prose").appendChild(p);
    }
    r.scrollTop = 240;
    await new Promise(res => setTimeout(res, 500));
    if (r.scrollTop <= 0) throw new Error("not scrollable");
    const top = r.scrollTop;
    $("#prose").innerHTML = saved;
    r.scrollTop = 0;
    return top;
  });
  await step("theme-paper", async () => {
    await setReadTheme("paper");
    if (readerBg() !== tokenColor("--reading-light-bg")) throw new Error("paper bg " + readerBg());
    if (readerInk() !== tokenColor("--reading-light-ink")) throw new Error("paper ink");
    return readerBg();
  });
  await step("theme-night", async () => {
    await setReadTheme("night");
    if (readerBg() !== tokenColor("--reading-dark-bg")) throw new Error("night bg " + readerBg());
    if (readerInk() !== tokenColor("--reading-dark-ink")) throw new Error("night ink");
    return readerBg();
  });
  await step("font-scale", async () => {
    settings = await rpc("save-reading-prefs", { theme: readTheme, fontScalePermille: 1200 });
    fontPermille = 1200; applyTheme();
    const px = parseFloat(getComputedStyle($("#prose p")).fontSize);
    if (Math.abs(px - 17 * 1.2) > 0.01) throw new Error("font px " + px);
    settings = await rpc("save-reading-prefs", { theme: readTheme, fontScalePermille: 1000 });
    fontPermille = 1000; applyTheme();
    return px;
  });
  await step("theme-sepia", async () => {
    await setReadTheme("sepia");
    if (readerBg() !== tokenColor("--reading-sepia-bg")) throw new Error("sepia bg " + readerBg());
    return readerBg();
  });
  const ok = Object.values(steps).every(s => s.ok);
  await post("/api/host/e2e_report", { payload: { phase: "done", ok, stepCount: Object.keys(steps).length, steps,
    state: { theme: readTheme, bg: readerBg(), ink: readerInk(),
      fontSize: getComputedStyle($("#prose p")).fontSize,
      lineHeight: getComputedStyle($("#prose p")).lineHeight,
      measure: getComputedStyle($("#prose")).maxWidth } } });
}

// Pixel-evidence stage for the agent task view: run the full journey —
// grant, staged task, reviewed apply with undo, layout proposal, export —
// and leave evidence + proposals on screen for the capture.
async function runAgentStage() {
  const steps = {};
  // progressive reporting: each finished step lands in the report route, so
  // a hang names the step it died on instead of leaving the stage "waiting"
  const step = async (id, fn) => {
    try { const detail = await fn(); steps[id] = { ok: true, detail: String(detail ?? "") }; }
    catch (err) { steps[id] = { ok: false, detail: err.message }; }
    await post("/api/host/e2e_report", { payload: { phase: "running", ok: false,
      stepCount: Object.keys(steps).length, steps,
      rpcLog: (window.__rpcLog || []).slice(-14) } });
  };
  await step("grant", async () => {
    const snap = await agentAct("agent-connect", {
      grant: { docs: ["lab-a", "lab-b"], read: true, annotate: true, edit: true } });
    if (!snap.connected) throw new Error("not connected");
    return snap.grantVersion;
  });
  await step("start", async () => {
    const snap = await agentAct("agent-start", {
      objective: "找出影响测量可比性的条件",
      keywords: "测量 条件",
      docs: ["lab-a", "lab-b"] });
    if (!snap.task || snap.task.status !== "running") throw new Error("task not running");
    stopAgentPoll(); // this journey owns polling; avoid competing snapshots
    return snap.task.phase;
  });
  await step("review", async () => {
    const deadline = performance.now() + 30000;
    while (performance.now() < deadline) {
      const snap = await readAgentSnapshot();
      if (snap) {
        renderAgent();
        if (["review", "completed", "no-results", "failed"].includes(snap.task.status)) break;
      }
      await new Promise(r => setTimeout(r, 150));
    }
    if (["review", "completed", "no-results"].indexOf(agentSnap.task.status) < 0)
      throw new Error("task stuck at " + agentSnap.task.status);
    const pending = (agentSnap.proposals || []).filter(p => p.status === "pending");
    if (!pending.length) throw new Error("no proposals: " + JSON.stringify({ status: agentSnap.task.status, phase: agentSnap.task.phase, keywords: agentSnap.task.keywords, docs: agentSnap.task.docs, evidence: agentSnap.evidence.length, audit: agentSnap.audit.slice(-5).map(a => ({ action: a.action, message: a.message })) }));
    return pending.length;
  });
  await step("proposal-note", async () => {
    const p = (agentSnap.proposals || []).find(x => x.status === "pending");
    await agentAct("agent-update-proposal", { id: p.id, note: "核对过的笔记：两次测量需共同核对环境与采样设置。", selected: true });
    return p.id;
  });
  await step("apply", async () => {
    const ids = (agentSnap.proposals || []).filter(p => p.status === "pending").map(p => p.id);
    const plan = await rpc("agent-apply-preview", { ids });
    if (plan.blocked) throw new Error(plan.blocked);
    const snap = await agentAct("agent-apply", { ids, oneTime: plan.oneTime, grantVersion: plan.grantVersion });
    if (!(snap.notes || []).length) throw new Error("notes empty after apply");
    return snap.notes.length;
  });
  await step("undo", async () => {
    const snap = await agentAct("agent-undo");
    if ((snap.notes || []).length) throw new Error("undo left notes");
    return snap.transactions.length;
  });
  await step("layout", async () => {
    const e = (agentSnap.evidence || [])[0];
    const snap = await agentAct("agent-propose-layout", { evidenceId: e.id });
    const lp = (snap.proposals || []).find(p => p.type === "layout" && p.status === "pending");
    if (!lp) throw new Error("layout proposal missing");
    const ids = [lp.id];
    const plan = await rpc("agent-apply-preview", { ids });
    if (plan.blocked) throw new Error(plan.blocked);
    await agentAct("agent-apply", { ids, oneTime: plan.oneTime, grantVersion: plan.grantVersion });
    return (agentSnap.layouts || []).length;
  });
  await step("export", async () => {
    const b64 = await rpc("agent-export-record");
    const record = JSON.parse(b64ToText(b64));
    if (record.kind !== "booklight-local-agent-record-v1") throw new Error("record kind");
    if (!record.limitations.length) throw new Error("limitations");
    return b64.length;
  });
  // leave the reviewed task view on screen (evidence + applied layout state)
  let renderError = "";
  try { await showAgent(); }
  catch (err) { renderError = "showAgent: " + err.message; }
  const ok = !renderError && Object.values(steps).every(s => s.ok);
  if (renderError) steps["final-render"] = { ok: false, detail: renderError };
  await post("/api/host/e2e_report", { payload: { phase: "done", ok, stepCount: Object.keys(steps).length, steps,
    state: { connected: agentSnap && agentSnap.connected,
             taskStatus: agentSnap && agentSnap.task && agentSnap.task.status,
             evidence: agentSnap ? agentSnap.evidence.length : 0,
             proposals: agentSnap ? agentSnap.proposals.length : 0,
             layouts: agentSnap ? agentSnap.layouts.length : 0,
             notes: agentSnap ? agentSnap.notes.length : 0 } } });
}

// Pixel-evidence stage for the drop mask: leave the mask over the library.
async function runDropStage() {
  const steps = {};
  const step = async (id, fn) => {
    try { const detail = await fn(); steps[id] = { ok: true, detail: String(detail ?? "") }; }
    catch (err) { steps[id] = { ok: false, detail: err.message }; }
  };
  const fx = await post("/api/host/e2e_fixtures", {});
  const f = await post("/api/host/file", { path: fx.json.epub });
  const bytes = b64ToBytes(f.json.data);
  const mkEvent = (type, withFile) => {
    const dt = new DataTransfer();
    if (withFile) dt.items.add(new File([bytes], "sample.epub", { type: "application/epub+zip" }));
    return new DragEvent(type, { bubbles: true, cancelable: true, dataTransfer: dt });
  };
  await step("mask-show", () => {
    renderLibrary();
    window.dispatchEvent(mkEvent("dragover", true));
    if ($("#dropmask").hidden) throw new Error("mask hidden");
    return $(".dm-t").textContent;
  });
  await step("drop-open", async () => {
    window.dispatchEvent(mkEvent("drop", true));
    // The drop handler opens the file asynchronously (scratch, write, parse)
    // and a DOM event cannot be awaited: poll for the result instead of
    // sleeping a fixed interval, which failed on a loaded macOS runner.
    const deadline = performance.now() + 8000;
    while ((!active || active.kind !== "epub") && performance.now() < deadline) {
      await new Promise(r => setTimeout(r, 100));
    }
    if (!active || active.kind !== "epub") throw new Error("drop did not open");
    return active.title;
  });
  await step("mask-again", () => {
    renderLibrary();
    window.dispatchEvent(mkEvent("dragover", true));
    if ($("#dropmask").hidden) throw new Error("mask hidden again");
    return true;
  });
  const ok = Object.values(steps).every(s => s.ok);
  await post("/api/host/e2e_report", { payload: { phase: "done", ok, stepCount: Object.keys(steps).length, steps,
    state: { maskHidden: $("#dropmask").hidden, libHidden: $("#view-library").hidden } } });
}

boot();