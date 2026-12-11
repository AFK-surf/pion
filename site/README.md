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

## What the generator fills in

`web/index.html` is a template; `site/src/` fills these parts at build time, so nothing on the page is a hand-kept copy:

- `__AGENT_RUNTIME__` (`src/agents.pion`): the "At work" section. Its facts come from `../benchmarks/agent_eval/results.json` (what each compiler did with each of the 12 mistake classes, and each check's median time) and the page's five-checkout build table; the one edit shown with real text is `samples/fix` (`check.json` is the real `pionc check --json` output; after a deliberate change run `sh site/samples/fix/bless.sh <pionc>`). The generator writes Pion's end state as HTML and the facts as `#aw-data` for `web/at-work.mjs`, which replays the scene (`web/at-work-scene.mjs` is its timeline).
- `__COMPILE__`, `__SIZE__` (`src/sections.pion`): compile speed and binary size. The race numbers are the template's `build-data` block; sizes are every program's stripped bytes from `../benchmarks/results/v2-sizes.darwin-arm64.json`, added up per language (1 KB = 1024 bytes; factors are byte ratios). The end states are written as HTML, the numbers as `#cs-data` for `web/sections.mjs`.
- `__CI__` (`src/ci.pion`): Section 03 (Build & disk). All numbers come from `../benchmarks/results/ci-loop.linux-x86_64.json`: `totals.rust_7` and the 7 matching entries of `per_library.pairs` for cold build time and disk footprint, and only the like-for-like `semver` pair of `run_like_for_like` for run time. The generator writes the static end state as HTML and `web/sections.mjs` animates a restrained 1.2 s ease-out bar expansion.
- `__PACKAGE_COUNT__` (`src/packages.pion`): how many packages `data/packages.json` lists, a snapshot of the registry's `catalog.json` with the commit it was taken at; the install section says it. `node site/check_catalog.mjs` compares the snapshot with the live catalog (it needs the network; `--write` refreshes it).
- `__SHOWCASE__`: the cards described by the `showcase-data` block (removed from the output; its images are copied from `web/assets/`).
- `__TAGLINE_EN__` / `__TAGLINE_ZH__`: the hero's line (`hero_tagline()` in `src/main.pion`).
- `site.mjs` asks for `brand_rt.wasm?v=<version>`, an FNV-1a hash of the Wasm and its JS runtime, so a deploy never pairs a cached old half with a new one.

`site/run_e2e.sh` checks all of it:

- `site/check_page.mjs`: every number, rank, factor and sentence on the page against its source; the fix sample still produces the shown edit; every copyable command shows exactly what it copies; every command, script and file the root README's "For agents" section names exists (the install section hands agents that README).
- `site/check_scene.mjs`: the "At work" timeline's invariants for Pion, Rust and Go.
- `site/check_layout.mjs` lays the page out in headless Chrome. At 1440, 1024, 390, 375 and 320 px (EN and ZH), no command or code line wraps or is cut (the install by hand breaks only between its commands), and the page never scrolls sideways. Each replayed section's written end state is word for word the one its script draws. Every end state is free of clipped, overlapping or stray text, and nothing jumps sideways while it plays. Text contrast holds in both themes: 4.5:1 for information, 3:1 for decoration. It uses `$PION_SITE_CHROME` or the first Chrome/Chromium it finds; `SITE_SKIP_LAYOUT=1` skips it.

`site/at_work_frames.mjs` records a section frame by frame and checks every frame (too slow for every run).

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
