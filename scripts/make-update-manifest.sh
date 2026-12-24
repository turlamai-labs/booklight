#!/usr/bin/env bash
# Build update-manifest.json for a release and sign it (#75 S6; canonical
# component-bearing contract, glaze#259 / rivet#271).
#
#   scripts/make-update-manifest.sh <tag> <dist-dir> [key-path]
#
#   <tag>       release tag, e.g. v0.3.0 (must match the VERSION file)
#   <dist-dir>  directory containing the release artifacts, i.e. the names
#               the release pipeline produces:
#                 booklight-<ver>-macos-arm64.zip   booklight-<ver>-macos-x64.zip
#                 booklight-<ver>-windows-x64.zip
#                 booklight-<ver>-linux-x64.tar.gz
#                 booklight-<ver>-linux-arm64.tar.gz
#               (the Flatpak bundle is a human installer, not a feed entry;
#               Linux hosts update through the tar.gz)
#   <key-path>  Ed25519 private key PEM or DER (default: $UPDATE_KEY_PATH,
#               then ~/.booklight/update-signing-key.pem)
#
# The payload is assembled and signed through rivet/distribution itself —
# the same structs, wire validator, and Ed25519 code installed clients run
# (update-manifest -> manifest->payload-bytes -> write-signed-manifest) —
# so a producer bug fails the release instead of shipping a feed every
# client rejects. The previous pipeline hand-assembled the payload (leaking
# a stray "signature": null into every artifact, which the fielded clients
# reject as an unknown field) and signed it with the glaze CLI, which can
# no longer sign this feed either way: post-#259 it mandates a component on
# every artifact, pre-#259 it rejects the component field.
#
# Bridge layout: every target ships twice — once with "component":"app"
# for the canonical client, once component-less (the key omitted, not
# nulled) so the already-released 0.1.0/0.2.0 clients (#:component #f)
# keep selecting updates. Rivet counts the component as part of the
# artifact identity, so the pair is legal; drop the legacy twins only
# when the last #f client is out of support.
set -euo pipefail

TAG="${1:?usage: make-update-manifest.sh <tag> <dist-dir> [key-path]}"
DIST="${2:?usage: make-update-manifest.sh <tag> <dist-dir> [key-path]}"
KEY="${3:-${UPDATE_KEY_PATH:-$HOME/.booklight/update-signing-key.pem}}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Git Bash hands out msys-style paths (/d/...), which Racket's path
# primitives misread as drive-relative; convert to Windows mixed form.
if command -v cygpath >/dev/null 2>&1; then
  ROOT="$(cygpath -m "$ROOT")"
  DIST="$(cygpath -m "$DIST")"
  KEY="$(cygpath -m "$KEY")"
fi

VERSION="${TAG#v}"
cd "$ROOT"
bash scripts/check-release-version.sh "$TAG"

APP_ID="$(sed -nE 's/^\(define app-identifier "([^"]+)"\).*/\1/p' "$ROOT/app/version.rkt" | head -n1)"
BUILD="$(sed -nE 's/^\(define app-build ([0-9]+)\).*/\1/p' "$ROOT/app/version.rkt" | head -n1)"
KEY_ID="$(sed -nE 's/^\(define update-key-id "([^"]+)"\).*/\1/p' "$ROOT/app/version.rkt" | head -n1)"
[[ -n "$APP_ID" && -n "$BUILD" && -n "$KEY_ID" ]] || {
  echo "error: could not read application id/build/key-id from app/version.rkt" >&2
  exit 1
}
[[ -f "$KEY" ]] || {
  echo "error: missing signing key $KEY (see scripts/update-keys.sh)" >&2
  exit 1
}

BASE_URL="${RELEASE_ASSET_BASE_URL:-https://dl.jrtx.site/turlamai-labs/booklight/releases/download/$TAG}"

for artifact in "booklight-$VERSION-macos-arm64.zip" \
                "booklight-$VERSION-macos-x64.zip" \
                "booklight-$VERSION-windows-x64.zip" \
                "booklight-$VERSION-linux-x64.tar.gz" \
                "booklight-$VERSION-linux-arm64.tar.gz"; do
  [[ -f "$DIST/$artifact" ]] || {
    echo "error: missing $DIST/$artifact" >&2
    exit 1
  }
done

SCRIPT="$(mktemp "${TMPDIR:-/tmp}/booklight-manifest-XXXXXX.rkt")"
command -v cygpath >/dev/null 2>&1 && SCRIPT="$(cygpath -m "$SCRIPT")"
trap 'rm -f "$SCRIPT"' EXIT

cat > "$SCRIPT" <<'RKT'
#lang racket/base
;; args: <version> <base-url> <dist-dir> <repo-root> <key-path>
;;       <key-id> <app-id> <build>
(require crypto
         (only-in crypto/libcrypto libcrypto-factory)
         json
         net/base64
         racket/file
         racket/format
         racket/list
         racket/match
         racket/string
         rivet/distribution)
(crypto-factories (list libcrypto-factory))

(define version (vector-ref (current-command-line-arguments) 0))
(define base-url (vector-ref (current-command-line-arguments) 1))
(define dist (path->complete-path (vector-ref (current-command-line-arguments) 2)))
(define root (path->complete-path (vector-ref (current-command-line-arguments) 3)))
(define key-path (path->complete-path (vector-ref (current-command-line-arguments) 4)))
(define key-id (vector-ref (current-command-line-arguments) 5))
(define app-id (vector-ref (current-command-line-arguments) 6))
(define build (string->number (vector-ref (current-command-line-arguments) 7)))
(unless (exact-positive-integer? build)
  (error 'make-update-manifest "build must be a positive integer"))

;; Accept the PEM (or raw DER) form scripts/update-keys.sh generates.
(define (load-private-key path)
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
  (datum->pk-key der 'OneAsymmetricKey))

(define private-key (load-private-key key-path))

;; Release guard: the key signing this manifest must be the one the app
;; embeds (app/version.rkt), or the release would ship a feed every client
;; rejects. The embedded SPKI resolves through rivet's own decoder and the
;; probe roundtrip proves the private half matches — whichever backend
;; (native libcrypto or rivet's pure-Racket fallback) decoded each side.
(define embedded-b64
  (let* ([src (file->bytes (build-path root "app" "version.rkt"))]
         [m (regexp-match #px"define update-public-key-b64\\s+\"([^\"]+)\""
                          (bytes->string/utf-8 src))])
    (or (and m (second m))
        (error 'make-update-manifest
               "embedded public key not found in app/version.rkt"))))
(define embedded-key
  (bytes->ed25519-public-key (base64-string->bytes embedded-b64)))
(define probe #"booklight-release-key-guard")
(unless (ed25519-verify embedded-key probe (ed25519-sign private-key probe))
  (error 'make-update-manifest
         "signing key does not match the public key embedded in app/version.rkt"))

(define targets
  '((macos arm64 zip "macos-arm64.zip")
    (macos x64 zip "macos-x64.zip")
    (windows x64 zip "windows-x64.zip")
    (linux x64 tar.gz "linux-x64.tar.gz")
    (linux arm64 tar.gz "linux-arm64.tar.gz")))

(define (artifact platform architecture file installer component)
  (define path (build-path dist file))
  (unless (file-exists? path)
    (error 'make-update-manifest "missing installer: ~a" path))
  (update-artifact platform architecture
                   (string-append base-url "/" file)
                   (string-downcase (sha256-file/hex path))
                   (file-size path)
                   installer
                   '()
                   component))

;; Canonical entry plus component-less legacy twin per target; rivet's
;; artifact identity includes the component, so the pair is not a
;; duplicate and the wire serializer omits the key entirely for #f.
(define artifacts
  (append*
   (for/list ([target (in-list targets)])
     (match-define (list platform architecture installer suffix) target)
     (define file (format "booklight-~a-~a" version suffix))
     (list (artifact platform architecture file installer 'app)
           (artifact platform architecture file installer #f)))))

;; published-at: RFC 3339, second precision, UTC
(define (published-at)
  (define d (seconds->date (current-seconds) #f))
  (define (p2 n) (~r n #:min-width 2 #:pad-string "0"))
  (format "~a-~a-~aT~a:~a:~aZ"
          (date-year d) (p2 (date-month d)) (p2 (date-day d))
          (p2 (date-hour d)) (p2 (date-minute d)) (p2 (date-second d))))

(define manifest
  (update-manifest app-id version build 'stable
                   (published-at) "0.0.0" #f #t 100 artifacts))

;; write-signed-manifest validates the structs against the wire schema
;; before signing, and the self-check below reads the written file back
;; through the exact client path (wrapper schema, key id, signature,
;; unknown-field rejection) before the release may publish it.
(define out-path (build-path dist "update-manifest.json"))
(call-with-output-file out-path
  #:exists 'truncate/replace
  (lambda (out) (write-signed-manifest manifest private-key key-id out)))

(define verified
  (call-with-input-file out-path
    (lambda (in) (verify-signed-manifest in embedded-key #:key-id key-id))))
(define parsed (update-manifest-artifacts verified))
(unless (= (length parsed) (* 2 (length targets)))
  (error 'make-update-manifest
         "self-check failed: expected ~a bridge artifacts, found ~a"
         (* 2 (length targets)) (length parsed)))
(for ([target (in-list targets)])
  (match-define (list platform architecture installer _suffix) target)
  (define entries
    (filter (lambda (a)
              (and (eq? (update-artifact-platform a) platform)
                   (eq? (update-artifact-architecture a) architecture)
                   (eq? (update-artifact-installer a) installer)))
            parsed))
  (unless (and (member 'app (map update-artifact-component entries))
               (member #f (map update-artifact-component entries)))
    (error 'make-update-manifest
           "self-check failed: ~a/~a/~a lacks the app+legacy bridge pair"
           platform architecture installer)))
;; Wire-level: legacy twins must omit the component key entirely (a JSON
;; null would be an unknown-shape hazard for the clients already fielded).
(define wire (read-json (open-input-bytes (manifest->payload-bytes manifest))))
(for ([entry (in-list (hash-ref wire 'artifacts))]
      [component (in-list (map update-artifact-component parsed))])
  (unless (equal? (hash-has-key? entry 'component)
                  (if component #t #f))
    (error 'make-update-manifest
           "self-check failed: wire component key presence does not match the struct")))

(printf "manifest: ~a (~a artifacts: ~a app + ~a legacy twins, key-id ~a)\n"
        out-path (length parsed) (length targets) (length targets) key-id)
RKT

racket "$SCRIPT" "$VERSION" "$BASE_URL" "$DIST" "$ROOT" "$KEY" "$KEY_ID" "$APP_ID" "$BUILD"
