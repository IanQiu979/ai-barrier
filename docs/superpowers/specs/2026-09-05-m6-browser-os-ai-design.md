# AI Barrier M6: Browser and OS AI Design

## Scope

M6 extends the existing macOS barrier over four surfaces without claiming stronger enforcement
than the platform provides:

1. Every protected folder opts out of Spotlight with `.metadata_never_index`; users may instead
   choose the filesystem-recognized `.noindex` suffix.
2. A Manifest V3 Chrome extension blocks uploads to configured AI domains by SHA-256 content hash.
3. The watcher reports catalogued tools that establish outbound connections to known AI endpoints.
4. Vault files remain browser-blocked by default. A specific content hash must be explicitly
   granted before it can be uploaded.

Safari and network egress enforcement remain M8 work. M6 is local/unpacked only: no store account,
submission, publishing, payment, or repository-visibility change.

## Spotlight and Apple Intelligence

`ProtectedFolder` records an `indexing` policy. The backward-compatible default is
`metadata-never-index`; `noindex` requires the configured path itself to end in `.noindex`.
Creating or adding a protected folder applies the policy before saving config. A dedicated
`spotlight apply` command repairs a missing marker or transactionally renames an existing folder
to `.noindex` and updates the config. Vault creation already writes a marker inside the encrypted
volume; the closed mount point also gets one when it is safe and accessible.

Doctor reports the effective indexing state of every folder. Its Apple Intelligence result is an
informational finding, not a pass/fail security claim: Apple's Screen Time controls gate Writing
Tools, image creation, and third-party intelligence extensions, but Apple does not document them
as a file/index boundary and exposes no supported CLI state that proves every consumer obeyed
them. The primary doctor story is that a closed vault is unmounted plaintext, while an open vault
and ordinary folder use Spotlight exclusion.

## Hash manifest and explicit grants

`BrowserHashManifest` stores only lower-case SHA-256 hashes, sizes, update time, and the explicitly
granted hash set in `~/.ai-barrier/browser-manifest.json`; it never exposes source paths to Chrome.
`BrowserProtection.refresh` walks regular files under available protected folders, ignores the
marker, symlinks, and package-internal state, and hashes file contents. Closed vault hashes from the
previous manifest are retained because their plaintext is intentionally unavailable. Grants are
content-based: `browser grant <file>` adds that hash to `allowedHashes`, and `browser revoke`
removes it. Renaming or moving a copy does not affect either match or grant semantics.

The watcher refreshes the manifest on a throttled cadence so the barrier keeps it current without
rehashing unchanged trees every poll. The CLI also provides `browser refresh`, `status`,
`grant`, `revoke`, `install`, and the hidden `native-host` entry point.

## Chrome extension boundary

The unpacked extension has a fixed public key, therefore a stable extension ID. A native-messaging
host manifest permits only that ID and launches `ai-barrier browser native-host`; requests return
the current blocked hashes (all manifest hashes minus explicit grants). The extension stores the
default domain list—`chatgpt.com`, `claude.ai`, `gemini.google.com`, `copilot.microsoft.com`, and
`perplexity.ai`—in `chrome.storage.local`, with an options page for edits.

A document-start content script captures file-input changes and drops on matching hostnames before
page handlers see them. It holds the event, hashes each `File` with Web Crypto, and asks the service
worker for the blocked set. A match clears the input or consumes the drop and shows an in-page
banner. When every hash is unrelated, it reconstructs the input/drop and redispatches it once, so
normal uploads continue. If the native host is unavailable, the extension shows an honest warning
and does not pretend that all uploads are protected.

## Network notices

`NetworkNoticeMonitor` parses `lsof -nP -iTCP -sTCP:ESTABLISHED -Fpcn`. It joins socket pids to the
existing process/tool matcher and remote addresses to resolved IPs for a small default endpoint
catalog. Matches emit deduplicated `network-notice` events and optional banners. This is
observability only: no socket is closed, no process is killed, and no packet filter is installed.

## Verification

Swift tests cover configuration migration, marker and `.noindex` behavior, real file hashing,
grant subtraction, native-message framing, `lsof` parsing, endpoint matching, and doctor copy.
JavaScript tests cover domain filtering and event decisions. The acceptance script loads the
unpacked extension in Chrome's headless mode through `chrome-devtools-axi`, exercises an actual
page on `chatgpt.com`, and proves three outcomes: a protected file is not delivered, a renamed copy
with identical bytes is not delivered, and an unrelated file is delivered. It checks the visible
banner as well as the page's upload/drop handler count, so a blocker that consumes everything
cannot pass.

