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
| The view-model contract Lane B conforms to, plus `PreviewVaultStore` (the mockups' data) | `VaultPresentable.swift` — read its header before the views |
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
  The `VaultStore` contract has no scheduled move-out intent yet, and the ordinary move-out sheet
  would contradict "Nothing opens it sooner"; the button returns once Lane B ships the intent.

## Motion

Only what the design system allows: the state light's colour (`state`), the sheet and popover
(`sheet` spring, scale + fade), the mark's seam and the sealing moment (`seal`), hover fills
(`micro`). Countdowns tick once a second with tabular digits and no transition; the ring redraws
per minute; the owner key never animates. Every animation goes through
`Theme.Motion.resolve(_:reduceMotion:)`, so Reduce Motion collapses them to zero.

## Wiring the real vault

`VaultPresentable.swift` documents the protocol Lane B's store conforms to. Until then
`AppModel.vault` is a `PreviewVaultStore`, the Vault subtitle says "sample data", and the
Settings "Show owner key" row routes to the Owner key section, which verifies through the same
`verifyOwnerKey` intent.
