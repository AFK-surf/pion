# Pion Official Website

Pure-Pion static site generator (`site/src/main.pion`) + Pure-Pion Wasm32 physics runtime (`site/brand_rt/src/main.pion`) for the official Pion website. Zero Node.js, React, or bundler dependencies are required to build the site.

## Build

From the repository root:

```sh
pionc build --target wasm32 --release --emit-web-rt site/brand_rt -o out/brand_rt.wasm
pionc run site -- site_dist --wasm out/brand_rt.wasm
```

Serve `site_dist/` with any static HTTP server, e.g.:

```sh
python3 -m http.server 8080 --directory site_dist
```

## Test

```sh
sh site/run_e2e.sh out/pionc2
```

## Page Architecture & Assets

The site is structured as a five-screen editorial showcase backed by a real-time WebGL2 hero (`web/sculpture-hero.mjs`):

1. **Hero Stage**: Dual-state gallery-to-void cinema transition with a 1.25 s Morris-Thorne 3D geodesic wormhole entry (`?no-warp` or `prefers-reduced-motion: reduce` skips directly to the settled gallery; a page opened below the hero's top, by a reload or back/forward of a scrolled page or a `#section` link, skips it too and starts in the void state of that position). Uses a 2.5D depth-integrated matte obsidian Mobius sculpture grounded into the mid-ground basalt valley floor (`ringDepth = 0.26`, `coverUV`-locked contact AO shadow pool & base occlusion) with hemispherical overcast sky lighting, 3D local basalt micro-relief, valley mist, gravitational lensing, and foreground cliff occlusion (`assets/bg-hero-basalt-light.webp` + `assets/bg-hero-basalt-depth.webp`), transitioning smoothly into a deep void singularity loop (`Build. Share. Ship.`) whose dot lattice keeps a fixed lensing twist and a drift wrapped to one cell, so it looks the same after seconds or hours.
2. **01 / Parallel Agents**: Deep space horizon (`assets/bg-workflow-horizon-dark.webp`) with a three-tab worktree window (5 worktrees, 10 worktrees, no directory lock): live lanes plus time and disk bars for Pion's global CAS, one shared `CARGO_TARGET_DIR` and Cargo's default `target/` per checkout, driven by `#wt-data`.
3. **02 / Agents at Work**: Full-width (1240 px at desktop widths) native dark run window, drawn in CSS with no device frame and no language switch: Pion, Go and Rust build the same 5 agent worktrees side by side on one real-time clock and one time axis. Pion and Rust get five lanes each (parts built once, CAS hits, parts rebuilt per worktree, each worktree's own change), Go one compact row of five lines; each band shows its measured build time and what it left in the checkouts, and the footer the 50k-LOC one-line edit of all three. Powered by `#aw-data`.
4. **03 / CI & Build Speed**: Architectural obsidian metrics panel: three static rows of Pion / Go / Rust bars (cold CI build and cold build cache of the same toml library, incremental release build), with Pion concentric dual-arc scale and the full pion-packages CI gate readout, driven by `ci-loop.linux-x86_64.json`, the 50k build race and `v2-sizes.darwin-arm64.json`.
5. **04 / Real Software & Hand-off**: Equal-size horizontal scrolling gallery of 12 shipped Pion apps (`still.fail`, `PinShot`, `ScreenReplay`, `Live2D Forge`, `Kitebar`, `Mujica Studio`, `Kozo`, `PrismVR`, `Shelf`, `Droppass`, `Glance`, `Invar Arc`), each a real screenshot or a looping clip (960×600 H.264 with a WebP poster, mounted only when its card nears the viewport and paused under `prefers-reduced-motion`), with a `01 / 12` counter, and misty ridges finale (`assets/bg-footer-ridges-light.webp`) with copyable agent prompt and manual install command.

## What the generator fills in

`web/index.html` is a template; `site/src/` fills these parts at build time, so nothing on the page is a hand-kept copy:

- `__WT_DATA_JSON__`, `__WT_LANES_STATIC__`, `__WT_BARS_STATIC__`, `__WT5_*__`, `__WT10_*__`, `__WT_LIBS__`, `__WT_CORES__` (`src/ci.pion`): Section 01 from `../benchmarks/results/ci-loop.linux-x86_64.json` `worktrees_build_only` (concurrent rows for 1, 5 and 10 working directories, three set-ups each, no failed builds). The page ships the 5-worktree state as static HTML; `site.mjs` redraws the window per tab from `#wt-data`.
- `__AW_DATA_JSON__`, `__AR_TL_STATIC__`, `__CAS_PION_MS__`, `__CAS_RUST_MB__`, `__CAS_RUST_RATIO__`, `__CAS_GO_RATIO__`, `__INCR_PION_MS__`, `__INCR_RUST_RATIO__`, `__INCR_GO_RATIO__` (`src/agents.pion`, `src/main.pion`): driven by `#cas-source` (5 checkouts built at once) and `#build-data` (`50k-incr`, `50k`). The page ships the final timeline (`render_ar_timeline_static`, the build part of `plan()` in `web/at-work-scene.mjs`); `site.mjs` plays it with `plan()`'s timing, and `check_scene.mjs` fails when a part on the page differs from `plan()`.
- `__CI_GATE_*__` (`src/ci.pion`): the full pion-packages gate (`package_gate`, 12 jobs, empty and warm CAS; every test passed, no file changed in the checkout).
- `__CS_DATA_JSON__`, `__V2_SIZE_RATIO__`, `__V2_SIZE_GO_RATIO__`, `__V2_SIZE_PION_KB__`, `__HELLO_KB__` (`src/sections.pion`, `src/main.pion`): equal-basis 3-program stripped binary sizes from `../benchmarks/results/v2-sizes.darwin-arm64.json` and `hello_bytes` from `build-data` (stripped from the output).
- `__CI_ROWS_STATIC__` (`src/ci.pion`): Section 03's three rows from `per_library` `toml_go` + `toml_rs` (one toml library, the same Pion run against Go and Rust) and the 50k build race.
- `__CI_COLD_RATIO__`, `__CI_COLD_PION__`, `__CI_COLD_RUST__` (`src/ci.pion`, `src/main.pion`): the 7-library cold build in the CI gate readout, from `totals.rust_7`.
- `__SHOWCASE__`, `__SHOWCASE_COUNT__` (`src/render.pion`): frameless software gallery generated from `#showcase-data` (stripped from the output). Every item has exactly one of `shot` (WebP images) or `video` (`src` .mp4 plus `poster` or `poster_en`/`poster_zh`); an item with neither fails the build, and every image, clip and poster it names is copied from `web/assets/`.
- `__STARTUP_MS__` (`src/main.pion`): `hello_startup` minimum latency from `../benchmarks/results/classic.linux-x86_64.json`.
- `__PACKAGE_COUNT__` (`src/packages.pion`): count from `data/packages.json` (registry snapshot; `node site/check_catalog.mjs` compares with live catalog).
- `__TAGLINE_EN__` / `__TAGLINE_ZH__`: the hero tagline (`hero_tagline()` in `src/main.pion`).
- `site.mjs` requests `brand_rt.wasm?v=<version>`, an FNV-1a hash of the Wasm and its JS runtime, so a deploy never pairs a cached old half with a new one.

`site/run_e2e.sh` checks all of it:

- `site/check_page.mjs`: verifies every number, package count, README agent section, install command, and bundled asset against its source, and that no words of the removed error-fixing story remain.
- `site/check_scene.mjs`: verifies the "At work" timeline invariants for Pion, Rust, and Go (measured build and incremental lengths, CAS reuse), and that every part of the page's static timeline sits where `plan()` puts it.
- `site/check_layout.mjs`: lays out the generated page in headless Chrome/Chromium across 5 widths (`1440`, `1024`, `390`, `375`, `320` px) in EN and ZH, checking zero horizontal overflow, zero truncation in the dense rows (every language and tab), static no-JS completeness, image loading, and interactive controls. It uses `$PION_SITE_CHROME` or the first Chrome/Chromium it finds; `SITE_SKIP_LAYOUT=1` skips it.

## Options

- `[out_dir]` — Output directory (default `site_dist`)
- `--wasm <path>` — Path to compiled `brand_rt.wasm` (default `out/brand_rt.wasm`)
- `--web-rt <path>` — Path to compiler-emitted `pion_wasm_rt_web.mjs` (default: sibling of `--wasm`)
- `--invar-url <url>` — Link target for the sibling Invar site (default `https://invar.style`)
- `--src <dir>` — Source directory containing `web/` (default `site`)
- `--shell-only` — Generate HTML/CSS/JS and static assets without requiring a prebuilt `brand_rt.wasm`

## Fonts

`site/web/assets/inter.woff2` is a subset of Inter 4.1 (`InterVariable.ttf`, `4.001;git-9221beed3`): Latin plus the `→` `↗` arrows the copy uses, only the OpenType features the stylesheet turns on, weight axis limited to 400–700 (41 KB). To regenerate it with [fontTools](https://github.com/fonttools/fonttools):

```sh
pyftsubset InterVariable.ttf --output-file=inter-site.ttf --notdef-outline --name-IDs='*' \
  --unicodes='U+0020-007E,U+00A0-00AC,U+00AE-00FF,U+2013-2014,U+2018-201D,U+2022,U+2026,U+2039-203A,U+2192,U+2197' \
  --layout-features='calt,ccmp,kern,locl,mark,mkmk,tnum,case,cv02,cv03,cv04,cv11,ss03'
fonttools varLib.instancer inter-site.ttf wght=400:700 -o inter-site-400-700.ttf
fonttools ttLib.woff2 compress -o site/web/assets/inter.woff2 inter-site-400-700.ttf
```

A character outside that list falls back to the system font, so extend `--unicodes` when the copy needs a new symbol.
