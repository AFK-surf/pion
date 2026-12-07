#!/usr/bin/env python3
"""Deterministic post generator matching zupat/related_post_gen's tag distribution
(28 fixed tags, 4-5 sorted tags per post, 8-char alphanumeric _id, sentence title).
Requires only Python 3 stdlib (no pip dependencies)."""
import json
import random
import string
import sys

TAGS = [
    "docker", "python", "javascript", "golang", "rust", "java", "kafka",
    "redis", "postgres", "mongodb", "mysql", "cassandra", "react", "vue",
    "angular", "svelte", "flask", "django", "asp.net", "spring", "express",
    "flutter", "unreal", "godot", "wasm", "tutorial", "course", "game",
]
WORDS = [
    "Build", "modern", "scalable", "distributed", "fast", "cloud", "native",
    "service", "with", "clean", "design", "patterns", "and", "reliable",
    "storage", "engine", "for", "production", "workloads", "today",
]
ALPHABET = string.ascii_lowercase + string.digits


def gen_posts(count: int, out_path: str = "posts.json", seed: int | None = None) -> None:
    rng = random.Random(count if seed is None else seed)
    seen: set[str] = set()
    posts = []
    for _ in range(count):
        while True:
            pid = "".join(rng.choices(ALPHABET, k=8))
            if pid not in seen:
                seen.add(pid)
                break
        title = " ".join(rng.choices(WORDS, k=rng.randint(5, 9))) + "."
        ptags = sorted(rng.sample(TAGS, rng.randint(4, 5)))
        posts.append({"_id": pid, "title": title, "tags": ptags})
    with open(out_path, "w") as f:
        json.dump(posts, f)


if __name__ == "__main__":
    if len(sys.argv) < 2 or not sys.argv[1].isdigit():
        sys.exit("Usage: python3 gen_posts.py <count> [output.json]")
    count = int(sys.argv[1])
    out = sys.argv[2] if len(sys.argv) >= 3 else "posts.json"
    gen_posts(count, out)
