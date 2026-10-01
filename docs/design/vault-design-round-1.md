# Vault design, round 1 — as implemented

The app (`Sources/AIBarrierApp/`) implements the round-1 vault design: **a black instrument
with status lights**. The source of truth for every value is the design system the captain
approved on 2026-09-19 (`~/firstmate/data/ai-barrier-vault-design-r1/design-system.md`, with
`report.md`, `review-guide.md` and the eight mockups beside it). This page records how that
system maps onto the code so nobody re-derives it, and what the renders in `round-1/` show.

## Where things live

| Concern | File |
| --- | --- |
| Tokens (surfaces, hairlines, ink, lights, type, spacing, radii, motion), `Brand.name` | `Theme.swift` — the only file allowed to spell a colour |
| Reusable pieces (lights, pills, cards, buttons, switch, key entry, ring, sheet chrome, dropdown, the mark) | `Components.swift` |
| The view-model contract (`VaultPresentable`), plus `PreviewVaultStore` (the mockups' data) | `VaultPresentable.swift` — read its header before the views |
| The running app's conformer over the Kit's `VaultStore`, and the headless proof / real-data renderer | `LiveVaultStore.swift`, `VaultProof.swift` (`AIBarrierApp --prove-vault …`, debug builds only) |
| Shell: sidebar, content column, inspector, sheet layer, `AppSection`, `VaultSheet`, `referenceDate` / `staticRender` environment | `AppShell.swift` |
| Screens | `VaultScreen.swift` (01), `Sheets.swift` (02, 03, 05, 06), `TimeLocksScreen.swift` (07), `OwnerKeyViews.swift` (04 + the Owner key section), `AIBarrierApp.swift` (08, the menu bar), `BarrierScreens.swift` (Activity, AI tools, Watched folders), `SettingsView.swift`, `OnboardingView.swift` |
| Previews and the headless renderer | `DesignPreviews.swift`; `AIBarrierApp --render-design <dir> [--render-scale 1\|2]` |
| Mark assets, menu-bar templates, app-icon set | `Assets/` (see `Assets/Logo/README.md`) |

`scripts/lint-design.sh` enforces the textual rules on the source (run by
`scripts/test-packaging.sh`): no colour outside `Theme.swift`, no green, no biometrics except the
sentence that rejects them, three type weights, one product-name constant.
`Tests/AIBarrierAppTests/DesignSystemTests.swift` checks the behavioural half: token values, the
mark's geometry and the menu-bar template images.

## Token names

| Design system | Swift |
| --- | --- |
| `canvas`, `surface-1…4`, `sheet`, scrim | `Theme.Surface.canvas`, `.s1`…`.s4`, `.sheet`, `.scrim` (`.onIce` is the black on Ice) |
| `line-1…3` | `Theme.Line.l1`, `.l2`, `.l3` |
| `ink-1…4` | `Theme.Ink.ink1`…`.ink4` |
| `ice` / `sealed`, `open`, `timed`, `alert` | `Theme.Light.ice`, `.open`, `.timed`, `.alert`; `Theme.Light.color(_:)` / `.dim` / `.edge` / `.glow` take a `StateLight` |
| `ice-dim`, `ice-glow`, focus ring | `Theme.Light.iceSelection`, `.dim(.sealed)`, `.glow(.sealed)`, `.focusEdge`, `.focusRing` |
| Display / Title / Heading / Subhead / Body / Label / Meta / Micro / Mono / Mono key | `Theme.Typography.display`, `.title`, `.heading`, `.subhead`, `.body`, `.label`, `.meta`, `.micro`, `.mono`, `.monoKey` (+ `…Tracking` constants for the em tracking) |
| 4 / 8 / 12 / 16 / 24 / 32 / 48 / 64 | `Theme.Space.x4` … `.x64`; layout constants `.sidebarWidth` 208, `.inspectorWidth` 300, `.inspectorThreshold` 1100, `.titleBarInset` 52 |
| `r-control` 6, `r-card` 10, `r-sheet` 14, `r-pill` | `Theme.Radius.control`, `.card`, `.sheet`, `.pill` |
| `micro` 120 ms, `state` 200 ms, `sheet` 320 ms spring, `seal` 420 ms | `Theme.Motion.micro`, `.state`, `.sheet`, `.seal`; `Theme.Motion.resolve(_:reduceMotion:)` collapses them under Reduce Motion |

`StateLight` (`.sealed`, `.open`, `.timed`, `.alert`, `.off`) is the only way a view asks for a
colour that is not ink or surface. `Theme.nsColor(_:)` gives AppKit the same values.

## Screens

`round-1/` holds a 1200 × 800 render of each screen at 1×, produced by
`.build/debug/AIBarrierApp --render-design docs/design/round-1 --render-scale 1` from the sample
store with time pinned to the mockups' timestamp (Thu 18 Sep 2026, 22:53). Files 01–08 pair with
the mockups of the same number; 09–14 are the Barrier section, the Owner key section, Settings and
Onboarding restyled into the same system; 15 is the Vault at 900 px wide (inspector hidden).

Deviations from the mockups that were kept on purpose:

- **Numbers are computed, not drawn.** The vault subtitle counts the sample's real items and
  bytes (10 items, 1.4 GB: the ended time-lock `Q3 goals review.md` is a vault item too);
  countdowns are exact, rounded down (`104 d` where the mockup wrote `105 d`); the ring drains by
  `remaining / total`, so a lock sealed yesterday is nearly full where the mockup's arc was
  illustrative.
- **Read-only is the default "Open as"** (captain's call); the mockup shows Editing.
- **The inspector follows the selection.** Mockups 03 and 05 keep the open item's inspector
  behind a sheet for another item; the app shows the item the sheet is about.
- **06 keeps the inspector** (the mockup dropped it for that one screen) and the "opened this
  week" banner, since the time-lock list is the same screen as 07.
- **Time-locks are listed soonest first**, then the ones that already fired.
- **Date and time are macOS date pickers** in the running app; the headless render shows their
  values as text because `ImageRenderer` cannot draw AppKit controls. Likewise the "For" menu is a
  SwiftUI dropdown and "Protect a folder" is two buttons rather than an AppKit menu.
- **The list card fills the column in the running app** (it scrolls); in the static render it is
  content-sized like the mockup.
- **The mark is the captain's own** (2026-09-19): one block cut by a stepped seam. The seam
  straightens while something is open, in the sidebar, the popover and the menu bar together.
  The `BarrierMark` shape draws it from geometry; the menu bar uses the shipped template PNGs.
- **An armed time-lock offers no "Move out when it opens"** (mockups 01 and 07 draw the button).
  The model has no scheduled move-out intent, and the ordinary move-out sheet would contradict
  "Nothing opens it sooner"; the button returns once the model carries such an intent.

Deviations found in the real-data pass (the same screens rendered from a live store by
`scripts/acceptance-m8-app.sh --render <dir>`, compared against the mockups on 2026-09-19):

- **The time-lock sheet carries the key audit line** beside its policy toggle — "Sealed by the
  clock, not by your key — add Owner-only if this must be unreadable until then." — because a
  time-lock-only item is sealed under the keychain's store secret, not under the owner key. The
  toggle is that choice; turning it *off* on an owner-only item asks for the key in the same sheet,
  since the model reseals the password for the unattended opening only when the key is typed.
- **A time-lock that has ended reads as what it is.** The mockups only draw the owner-only-after
  case; a lock created with the key requirement off comes back "Sealed again · no key needed", its
  policy line says "Ended · opens without a key", and its open sheet has no key field ("No key
  required · time-lock ended"). Such an item can be time-locked again (the mockup's "New
  time-lock…" only offered never-locked items).
- **Move out goes back where the item came from** (the model records the original path); the
  mockup's fixed `~/Documents` is replaced by that path plus a "Choose a folder…" button. An open
  item cannot be moved out (the model refuses); the sheet says "seal it first" and disables the
  button. The manifest toggle is worded for what it does: the browser manifest is derived from the
  watched folders, so "on" recomputes it now and "off" leaves the known hashes refused until the
  watcher's next refresh.
- **"Until this app quits" is the app's own rule.** The model has no such window; the app opens
  the item with no idle window and seals it when this process terminates (a crash leaves it open
  until sealed by hand, as the CLI's `--idle 0` would).
- **The wrong-key pause is app-side**: three misses, then 30 s in which nothing is checked. The
  model records every refusal in the trail; the pause exists so nothing driving the UI can grind.
- **The owner-key copy says where the key is: nowhere.** The mockups' "Wrapped by the Secure
  Enclave" predates M8; only the public half of a derived pair is on disk, so the setup and Owner
  key screens say so, and the inspector's row reads "On disk · Public half only".
- **The Activity screen gains a Vault pane** above the M1–M7 live feed: the registry's own
  trail, newest first, with the item name in each title ("Tax 2025 · Opened automatically —
  nobody was asked").
- **Legacy folder vaults are a red-lit statement, not a silent rewrap.** The old Touch-ID-era
  `.vaultkey` opens only after a fingerprint, which the app no longer has, so the first launch
  cannot rewrap it unattended; the Owner key and Watched folders screens name each such folder
  with the one command that fixes it (`ai-barrier vault rewrap --folder <name>`).
- **Mount paths are real** (`~/.ai-barrier/vault/open/<name>`), not the mockups' `~/Vault/…`.

## Motion

Only what the design system allows: the state light's colour (`state`), the sheet and popover
(`sheet` spring, scale + fade), the mark's seam and the sealing moment (`seal`), hover fills
(`micro`). Countdowns tick once a second with tabular digits and no transition; the ring redraws
per minute; the owner key never animates. Every animation goes through
`Theme.Motion.resolve(_:reduceMotion:)`, so Reduce Motion collapses them to zero.

## The real vault

`VaultPresentable.swift` documents the protocol; `LiveVaultStore` conforms to it over the Kit's
`VaultStore` and is what `AppModel.vault` holds in the running app. The value types the views read
carry the `VaultEntry…` prefix so the Kit's `VaultItem`/`VaultPolicy`/`VaultTimeLock` names stay
authoritative. `PreviewVaultStore` remains behind every `#Preview`, `--render-design` and the
app-target tests. The first launch goes straight into the owner-key setup when no key exists (a
quit before Continue persists nothing); the Settings "Show owner key" row routes to the Owner
key section, which reveals the key only through `revealOwnerKey`, i.e. only once it has been
typed. `scripts/acceptance-m8-app.sh` is the headless proof of the whole path and, with
`--render <dir>`, the source of the real-data renders compared above.
