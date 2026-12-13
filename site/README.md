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

1. **Hero Stage**: Dual-state gallery-to-void cinema transition with a 1.25 s Morris-Thorne 3D geodesic wormhole entry (`?no-warp` or `prefers-reduced-motion: reduce` skips directly to the settled gallery). Uses a 2.5D depth-integrated matte obsidian Mobius sculpture grounded into the mid-ground basalt valley floor (`ringDepth = 0.26`, `coverUV`-locked contact AO shadow pool & base occlusion) with hemispherical overcast sky lighting, 3D local basalt micro-relief, valley mist, gravitational lensing, and foreground cliff occlusion (`assets/bg-hero-basalt-light.webp` + `assets/bg-hero-basalt-depth.webp`), transitioning smoothly into a deep void singularity loop (`Check. Fix. Ship.`).
2. **01 / Workflow**: Deep space horizon (`assets/bg-workflow-horizon-dark.webp`) with a symmetric pixel-aligned split comparison slider (`samples/fix`) and 5-worktree parallel CAS view.
3. **02 / Agents at Work**: Front-facing CNC anodized aluminum studio laptop with native axis-aligned (`transform: none`) 3-column Agent Runtime across 5 simultaneous checkouts and 12 measured compiler-error classes (`Pion` / `Rust` / `Go`), powered by `#aw-data`.
4. **03 / Speed & Footprint**: Architectural obsidian metrics panel with Pion concentric dual-arc scale, driven by `ci-loop.linux-x86_64.json` and `v2-sizes.darwin-arm64.json`.
5. **04 / Real Software & Hand-off**: Equal-size horizontal scrolling product gallery (`still.fail`, `PinShot`, `Kozo`, `ScreenReplay`, `Live2D Forge`) and misty ridges finale (`assets/bg-footer-ridges-light.webp`) with copyable agent prompt and manual install command.

## What the generator fills in

`web/index.html` is a template; `site/src/` fills these parts at build time, so nothing on the page is a hand-kept copy:

- `__AW_DATA_JSON__`, `__AR_CHECKS_STATIC__`, `__AR_BARS_STATIC__`, `__CAS_PION_MS__`, `__CAS_RUST_MB__`, `__CAS_RUST_RATIO__`, `__CHECK_MS__`, `__FIX_BAD__`, `__FIX_GOOD__`, `__FIX_CODE__` (`src/agents.pion`, `src/main.pion`): driven by `../benchmarks/agent_eval/results.json`, `#cas-source`, and `samples/fix` (`check.json` is real `pionc check --json` output; after a deliberate change run `sh site/samples/fix/bless.sh <pionc>`). The live 3D laptop runtime imports `web/at-work-scene.mjs` (`TASKS`, `EXT`, `CHECK`, `plan`).
- `__CS_DATA_JSON__`, `__V2_SIZE_RATIO__`, `__V2_SIZE_PION_KB__`, `__V2_SIZE_RUST_KB__`, `__V2_SIZE_PION_PCT__`, `__HELLO_KB__` (`src/sections.pion`, `src/main.pion`): equal-basis 3-program stripped binary sizes from `../benchmarks/results/v2-sizes.darwin-arm64.json` and `hello_bytes` from `build-data` (stripped from the output).
- `__CI_COLD_RATIO__`, `__CI_COLD_PION__`, `__CI_COLD_RUST__`, `__CI_COLD_PION_PCT__`, `__CI_CACHE_RATIO__`, `__CI_CACHE_PION__`, `__CI_CACHE_RUST__`, `__CI_CACHE_PION_PCT__` (`src/ci.pion`, `src/main.pion`): 7-library cold build and disk footprint from `../benchmarks/results/ci-loop.linux-x86_64.json` (`totals.rust_7`).
- `__SHOWCASE__` (`src/render.pion`): frameless software gallery generated from `#showcase-data` (stripped from the output; its `.webp` images are copied from `web/assets/`).
- `__STARTUP_MS__` (`src/main.pion`): `hello_startup` minimum latency from `../benchmarks/results/classic.linux-x86_64.json`.
- `__PACKAGE_COUNT__` (`src/packages.pion`): count from `data/packages.json` (registry snapshot; `node site/check_catalog.mjs` compares with live catalog).
- `__TAGLINE_EN__` / `__TAGLINE_ZH__`: the hero tagline (`hero_tagline()` in `src/main.pion`).
- `site.mjs` requests `brand_rt.wasm?v=<version>`, an FNV-1a hash of the Wasm and its JS runtime, so a deploy never pairs a cached old half with a new one.

`site/run_e2e.sh` checks all of it:

- `site/check_page.mjs`: verifies every number, fix sample, package count, README agent section, install command, and bundled asset against its source.
- `site/check_scene.mjs`: verifies the "At work" timeline invariants for Pion, Rust, and Go.
- `site/check_layout.mjs`: lays out the generated page in headless Chrome/Chromium across 5 widths (`1440`, `1024`, `390`, `375`, `320` px) in EN and ZH, checking zero horizontal overflow, static no-JS completeness, image loading, and interactive controls. It uses `$PION_SITE_CHROME` or the first Chrome/Chromium it finds; `SITE_SKIP_LAYOUT=1` skips it.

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
