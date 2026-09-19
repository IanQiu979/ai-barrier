# Mark assets

The captain's mark (2026-09-19): one machined block cut by a single seam that steps. The step
is a bolt thrown; the seam carries lock state, so no badge or second glyph is needed.

- `svg/` — masters (C2PA manifests stripped; the originals live on the design volume).
  `mark-sealed` stepped seam, `mark-sealing` half throw, `mark-open` straight seam.
- `png/appicon-*.png` — flat app-icon renders.
- `menubar/Status{Sealed,Open}Template{,@2x}.png` — 18 pt black + alpha for the status item
  (`isTemplate = true`); the `*White@2x` files are the non-template fallback.
- `../AppIcon.iconset/` — `scripts/build-app.sh` runs `iconutil -c icns` on it.

`Components.swift` also draws the same geometry as a `BarrierMark` shape (120-unit block,
radius 28, seam 14 wide, step 24 across by 14 deep) so the mark can be any size, tinted by state
and animated between sealed and open; the PNGs are what the menu bar shows.
