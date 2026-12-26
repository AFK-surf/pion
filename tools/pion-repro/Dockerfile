FROM ubuntu:26.04@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd

RUN apt-get update \
    && apt-get install -y --no-install-recommends gcc libc6-dev binutils \
    && rm -rf /var/lib/apt/lists/*

COPY pionc qbe /usr/local/bin/
COPY libpionrt*.a /usr/local/lib/
COPY std/ /usr/local/share/pion/std/
COPY pion_wasm_rt.mjs /usr/local/share/pion/
