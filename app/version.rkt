#lang racket/base

;; Release identity. The packaged app cannot read the project file at
;; runtime, so the updater embeds these constants. Keep them in sync with
;; VERSION and CHANGELOG.md (scripts/check-release-version.sh gates the
;; release; AGENTS.md lists this as a release checklist item). The version
;; line restarted at 0.1.0 with the glaze carrier (#75 S6); 0.2.0 adds the
;; prototype's Agent task feature (#101).

(provide app-version
         app-build
         app-identifier
         app-channel
         app-display-name
         update-key-id
         update-public-key-b64
         default-update-base-url
         github-update-base-url)

(define app-version "0.2.0")
(define app-build 1)
(define app-identifier "site.jrtx.booklight")
(define app-channel 'stable)
(define app-display-name "Booklight")

(define update-key-id "booklight-2026-11")

;; SubjectPublicKeyInfo DER, base64. Rotate by shipping a build that trusts
;; the next key before signing releases exclusively with it (rivet
;; docs/release-and-updates.md). The private half lives only in ~/Sync/Keys
;; plus the repo's UPDATE_ED25519_PRIVATE_KEY_B64 secret; it never ships.
;; Rotated 2026-11-12 to booklight-2026-11: the previous booklight-2026-10
;; private half never reached the shared vault, and with no installed base
;; the hard cut replaces the two-release trust-both transition. Manifests
;; signed with the old key verify against nothing — that is the point.
(define update-public-key-b64
  "MCowBQYDK2VwAyEAep+GEgZ5U02onaKBT4kRdzDudOnTgeGkT5QRGmDZdjU=")

;; dl.jrtx.site is a Cloudflare worker in front of the GitHub release: the
;; same signed manifest, served from a node that is reachable from mainland
;; China. The edge is tried first and GitHub remains the fallback; nothing
;; about trust changes, because the manifest signature and the artifact
;; SHA-256 are verified whichever host delivered the bytes.
(define default-update-base-url
  "https://dl.jrtx.site/turlamai-labs/booklight/releases/latest/download")

(define github-update-base-url
  "https://github.com/turlamai-labs/booklight/releases/latest/download")
