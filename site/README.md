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
