# AI Barrier Chrome extension (unpacked)

This Manifest V3 extension blocks file selection and file drops on configured AI domains when a
file's SHA-256 content hash appears in AI Barrier's protected manifest. It never receives source
paths; a renamed or moved copy still matches because its bytes are unchanged.

Build the CLI from a stable location, refresh the manifest, and install only the native messaging
bridge:

```sh
swift build -c release
cp .build/release/ai-barrier ~/.local/bin/
~/.local/bin/ai-barrier browser refresh
~/.local/bin/ai-barrier browser install --extension "$PWD/BrowserExtension"
```

Then visit `chrome://extensions`, enable Developer mode, choose **Load unpacked**, and select this
`BrowserExtension` directory. The extension ID must be `cpimhhlnleepplpojgbdedlmccbbmbmk`.
Nothing is submitted to or purchased from the Chrome Web Store.

The defaults are ChatGPT, Claude, Gemini, Microsoft Copilot, and Perplexity. Edit them on the
extension options page. A protected hash is blocked for every configured domain. To deliberately
share one protected file, run `ai-barrier browser grant <file>`; `browser revoke <file>` blocks the
same content again. Grants are also content-based, so grant only material you mean to share.

The native host is the normal source of truth. The options page can import the path-free
`~/.ai-barrier/browser-manifest.json` as a fallback for isolated profiles; clear it to return to
the live native host.
