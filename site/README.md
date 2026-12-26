# Pion Official Website

[pion.run](https://pion.run): one static page, written by a generator in pure Pion (`site/src/`). Building it needs no Node.js and no bundler, and the page reads in full without its script.

## Build

From the repository root:

```sh
pionc run site -- site_dist
python3 -m http.server 8080 --directory site_dist
```

Options: `[out_dir]` (default `site_dist`), `--src <dir>` (the directory that holds `web/`, default `site`) and `--invar-url <url>` (Invar's own site: where its links lead, what the frame of its components is loaded from, and where the old `/invar/` is redirected; default `https://invar.style/`).

## Test

```sh
sh site/run_e2e.sh out/pionc2
```

It runs the generator's own tests, builds the site from outside the repository, and then:

- `check_page.mjs` works every figure out again from the benchmark's result files, and checks the package count and the packages named, the README's "For agents" section, the install command, that nothing is said in English alone, and that every asset and mock is there and used.
- `check_layout.mjs` lays the page out in headless Chrome/Chromium in English and Chinese from 320 to 1920 px, and presses everything there is to press, with a page of its own standing in for invar.style. It uses `$PION_SITE_CHROME` or the first Chrome/Chromium it finds; `SITE_SKIP_LAYOUT=1` skips it.

`node site/check_catalog.mjs` compares the package snapshot with the live registry; `--write` refreshes it.

## Design

The home page shows before it explains: what is made with Pion, then Invar and the packages, then the figures, how to start and the questions. The language itself (code, compile errors, proofs) comes last.

One near-white ground, one weight of one typeface, four columns. The first column is the index: the mark, the links and each section's name. Sections stand apart by white space alone; the only lines are those of rows: a table's, the race's, the questions' and the one under a file's name. A title and a paragraph open with their claim in black and go on in gray. Less is more: no decoration, no label above a heading, no capitals, no middle dot, no slogan.

One colour, the brand's blue (`--blue`): Pion's own row in the race and column in the table, keywords in code, focus, selected text, and a detail in a product's drawing. Everything else is gray.

What moves, for the most part on `cubic-bezier(.65, 0, .35, 1)`, and none of it under `prefers-reduced-motion`:

- the title settles and its second half fades to gray, and lines are drawn as they scroll in (CSS scroll-driven animation);
- the race plays five copies of a 50,000-line project being built, at the speed it was measured;
- a product or a piece of code is uncovered over the last one;
- the components of Invar UI come over their picture, and a change of language crossfades.

## Where things are

- `web/index.html`: the page's template. An element holds its English; `data-zh` holds its Chinese.
- `web/styles.css`, `web/site.mjs`: the style, and the script for language, the race, the lists, the components and copying.
- `src/main.pion`: fills `__NAME__` in the template (one left over fails the build), and writes `_headers` and `_redirects`. The style and the script are asked for with `?v=<hash>`, so they may be cached for good.
- `src/figures.pion`: the race and the table, from `../benchmarks/results/{ci-loop.linux-x86_64,v2-sizes.darwin-arm64,classic.linux-x86_64}.json` and `data/builds.json` (the 50,000-line builds, as the root README tells them). A source that lacks a figure fails the build.
- `src/showcase.pion`: the products in `data/showcase.json`.
- `src/code.pion`, `data/code/`: the code on the page, and what the compiler answers to `race.pion` (`pionc check --json`) and `clamp.pion` (`pionc extract-lean`). `run_e2e.sh` asks this compiler again and compares.
- `web/mocks/*.html`: one per product, named by its `mock` in `data/showcase.json`: the product's real interface, in one or more windows (`.win`) on a gray scene of 1000 by 625, drawn close to the piece that matters. Pictures hold up to 2 px a unit and only what the scene shows. A product with a dark look or a Chinese interface has a picture of each (`<picture>`, `data-zh`). A phone shows the 470 units around `--fx`.
- The Invar section is [Invar UI](https://afk-surf.github.io/invar-ui/) itself, running: a frame of `https://invar.style/?wall=warm-paper`, which is that site with nothing but its wall of components. It is loaded as the reader comes near and shown once it posts `{invar: "drawn"}`; it is told the language with `{invarLang: "en" | "zh"}`, and leaves the wheel, a finger's way up and down, Tab and the page keys to the page. The keyboard goes past it: all of it is on invar.style.
- `web/assets/invar-ui-{wide,mid,tablet,narrow}{,-zh}.webp`: the same wall as Invar's offscreen renderer draws it, at 1240 by 775, 1000 by 625 and 700 by 438 (2 px a unit) and 350 by 438 (3 px), in as many columns as it runs in at that width, for the time before it runs and for where it cannot. Draw them again when the wall changes.
- `web/assets/og-pion.png`: the picture a link to the page is shown with: its mark and its title, nothing else. Drawn from `og.html` at 1200 by 630, 2 px a unit, with Suisse Int'l beside it as `suisse-regular.woff2`; its foot is empty, as X lays the page's title there. Draw them again when a title changes, and raise the `?v=` in the page, as X keeps a picture by its address.
- `web/assets/pion-icon.png`, `web/favicon.ico`: the mark on the page's ground, for what reads no SVG icon (link cards, home screens).

## Fonts

The style asks for Suisse Int'l first. It is a licensed typeface, so its files are not in this repository: they are laid beside the built site, with their `@font-face`, when pion.run is deployed, and a site built from here is set in Inter.

`web/assets/inter.woff2` is a subset of Inter 4.1 (`InterVariable.ttf`, `4.001;git-9221beed3`): Latin and the arrows, the optical size axis whole, the weight axis limited to 400–600. To regenerate it with [fontTools](https://github.com/fonttools/fonttools):

```sh
pyftsubset InterVariable.ttf --output-file=inter-site.ttf --notdef-outline --name-IDs='*' \
  --unicodes='U+0020-007E,U+00A0-00AC,U+00AE-00FF,U+2013-2014,U+2018-201D,U+2022,U+2026,U+2039-203A,U+2192,U+2197' \
  --layout-features='calt,ccmp,kern,locl,mark,mkmk,tnum,case,cv02,cv03,cv04,cv11,ss03'
fonttools varLib.instancer inter-site.ttf wght=400:600 -o inter-site-400-600.ttf
fonttools ttLib.woff2 compress -o site/web/assets/inter.woff2 inter-site-400-600.ttf
```

A character outside that list falls back to the system font, so extend `--unicodes` when the copy needs a new symbol.
