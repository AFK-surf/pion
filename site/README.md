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

## Options

- `[out_dir]` — Output directory (default `site_dist`)
- `--wasm <path>` — Path to compiled `brand_rt.wasm` (default `out/brand_rt.wasm`)
- `--web-rt <path>` — Path to compiler-emitted `pion_wasm_rt_web.mjs` (default: sibling of `--wasm`)
- `--invar-url <url>` — Link target for the sibling Invar site (default `https://github.com/AFK-surf/invar`)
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
