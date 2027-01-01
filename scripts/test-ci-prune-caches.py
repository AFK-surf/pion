#!/usr/bin/env python3
"""Offline tests. Optionally pass --replay cache.csv for a captured inventory."""
import argparse
import contextlib
import csv
import importlib.util
import io
import json
from pathlib import Path
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("prune", Path(__file__).with_name("ci-prune-caches.py"))
p = importlib.util.module_from_spec(spec)
spec.loader.exec_module(p)
NOW = p.timestamp("2026-12-21T04:08:00Z")
CUTOFF = NOW - p.dt.timedelta(hours=72)
OLD = "2026-12-01T00:00:00Z"
NEW = "2026-12-20T00:00:00Z"
LEGACY = "pion-site-tc-linux-x64-"
HEAD = "1" * 40


def entry(i, key, **updates):
    return dict(dict(id=i, key=key, version="a" * 64, ref=p.MAIN, size_in_bytes=100,
                     created_at=OLD, last_accessed_at=OLD), **updates)


def listing(rows, field="actions_caches"):
    return [{"total_count": len(rows), field: rows[i:i + 100]}
            for i in range(0, max(len(rows), 1), 100)]


class Fake:
    def __init__(self, rows):
        self.rows = rows
        self.deleted = []
        self.runs = []
        self.queued_pages = []
        self.head = HEAD
        self.reads = 0
        self.update = lambda: None

    def __call__(self, path, delete=False):
        if delete:
            ident = int(path.split("/")[-1])
            assert path == f"actions/caches/{ident}"
            self.deleted.append(ident)
            del self.rows[ident]
        elif path.startswith("actions/caches?"):
            self.reads += 1
            self.update()
            return listing([row.copy() for row in self.rows.values()])
        elif path == "git/ref/heads/main":
            return [dict(ref=p.MAIN, object=dict(sha=self.head))]
        else:
            assert path.startswith("actions/runs?")
            if path.endswith("=queued") and self.queued_pages:
                return self.queued_pages.pop(0)
            return listing([r for r in self.runs if path.endswith("=" + r["status"])], "workflow_runs")


class Protection(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.keys = p.production_keys()

    def setUp(self):
        zig, fixed, site = self.keys
        keys = [prefix + "full-" + "f" * 16 for prefix in zig] + fixed
        self.rows = {i: entry(i, k) for i, k in enumerate(keys, 1)}
        self.rows[7] = entry(7, LEGACY + "1" * 64)
        self.fake = Fake(self.rows)
        self.args = argparse.Namespace(apply=True, snapshot_json=None, min_age_hours=72, max_deletes=40)

    def execute(self):
        with patch.object(p, "api", self.fake), patch.dict(p.os.environ, JOB_START_EPOCH=str(int(p.time.time()))), \
                contextlib.redirect_stdout(io.StringIO()):
            p.execute(self.args, HEAD, self.keys, NOW)

    def test_missing_or_partial(self):
        for i in range(1, 1 + len(self.keys[0]) + len(self.keys[1])):
            row = self.rows.pop(i)
            with self.assertRaises(ValueError):
                self.execute()
            self.rows[i] = row
        self.rows[1]["key"] = self.rows[1]["key"].replace("-full-", "-part-")
        with self.assertRaises(ValueError):
            self.execute()
        self.assertFalse(self.fake.deleted)

    def test_windows_qbe_producer(self):
        # Both Windows saves must use the prefixes `changes` hashed, never their own hashFiles.
        git = p.git
        ci = git("show", "HEAD:.github/workflows/ci.yml").decode()
        for output, producer in ((p.QBE_WIN_X64_OUTPUT, p.QBE_WIN_X64_PRODUCER),
                                 (p.QBE_WIN_ARM64_OUTPUT, p.QBE_WIN_ARM64_PRODUCER)):
            ref = output + "${{ steps.qbe_key.outputs.h }}"
            self.assertEqual(ci.count("key: " + ref), 2)
            for old, new in ((ref, producer + "${{ steps.qbe_key.outputs.h }}"),
                             ("            " + producer + "\n", "")):
                bad = ci.replace(old, new)
                self.assertNotEqual(bad, ci)
                with patch.object(p, "git", side_effect=lambda *a: bad.encode() if a[-1].endswith("/ci.yml") else git(*a)), \
                        self.assertRaises(ValueError):
                    p.production_keys()

    def test_formal_proofs_producer(self):
        git = p.git
        formal = git("show", "HEAD:.github/workflows/formal-proofs.yml").decode()
        self.assertEqual(formal.count("key: " + p.LEAN_TOOLCHAIN), 1)
        self.assertEqual(formal.count("key: " + p.LEAN_BUILD), 1)
        self.assertEqual(formal.count("key: " + p.LEAN_CAS), 1)
        self.assertEqual(formal.count("key: " + p.GENMC), 2)
        genmc_head, genmc_tail = formal.rsplit("key: " + p.GENMC, 1)
        for bad in (formal.replace("key: " + p.LEAN_TOOLCHAIN, "key: lean-toolchain-v3-"),
                    formal.replace("key: " + p.LEAN_BUILD, "key: lean-build-v2-"),
                    formal.replace("key: " + p.LEAN_CAS, "key: lean-pion-cas-v2-"),
                    formal.replace("key: " + p.GENMC, "key: genmc-noble-arm64-", 1),
                    genmc_head + "key: genmc-noble-arm64-" + genmc_tail):
            self.assertNotEqual(bad, formal)
            with patch.object(p, "git", side_effect=lambda *a: bad.encode() if a[-1].endswith("/formal-proofs.yml") else git(*a)), \
                    self.assertRaises(ValueError):
                p.production_keys()

    def test_pion_seed_producer(self):
        git = p.git
        ci = git("show", "HEAD:.github/workflows/ci.yml").decode()
        macos = git("show", "HEAD:.github/workflows/macos-lanes.yml").decode()
        ci_assign = 'seed_cache_prefix=' + p.PION_SEED + '${SEED_BLOB}-"'
        macos_assign = 'prefix=' + p.PION_SEED + '${SEED_BLOB}-"'
        self.assertEqual(ci.count(ci_assign), 1)
        self.assertEqual(macos.count(macos_assign), 1)
        save_step = "      - name: Save bootstrap seed cache (main only)\n"
        self.assertEqual(ci.count(save_step), 1)
        save_head, save_tail = ci.split(save_step, 1)
        save_key = "key: ${{ needs.changes.outputs.seed_cache_prefix }}${{ github.sha }}"
        ci_mutations = (
            ci.replace(ci_assign, 'seed_cache_prefix=pion-seed-v2-${SEED_BLOB}-"'),
            ci.replace(ci_assign, 'seed_cache_prefix=' + p.PION_SEED + '${SEED_BLOB}"'),
            ci.replace(ci_assign, ci_assign + '\n                echo "seed_cache_prefix=pion-seed-v2-${SEED_BLOB}-"'),
            ci.replace("key: ${{ steps.decide.outputs.seed_cache_prefix }}${{ github.sha }}",
                       "key: ${{ steps.decide.outputs.seed_cache_prefix }}${{ github.sha }}-extra"),
            save_head + save_step + save_tail.replace(save_key, save_key + "-extra", 1),
        )
        for bad in ci_mutations:
            self.assertNotEqual(bad, ci)
            with patch.object(p, "git", side_effect=lambda *a: bad.encode() if a[-1].endswith("/ci.yml") else git(*a)), \
                    self.assertRaises(ValueError):
                p.production_keys()
        macos_mutations = (
            macos.replace(macos_assign, 'prefix=pion-seed-v2-${SEED_BLOB}-"'),
            macos.replace(macos_assign, 'prefix=' + p.PION_SEED + '${SEED_BLOB}"'),
            macos.replace(macos_assign, macos_assign + '\n                echo "prefix=pion-seed-v2-${SEED_BLOB}-"'),
        )
        for bad in macos_mutations:
            self.assertNotEqual(bad, macos)
            with patch.object(p, "git", side_effect=lambda *a: bad.encode() if a[-1].endswith("/macos-lanes.yml") else git(*a)), \
                    self.assertRaises(ValueError):
                p.production_keys()

    def test_pages(self):
        rows = [entry(i, "unknown") for i in range(1, 103)]
        data = listing(rows)
        self.assertEqual(len(p.pages(data, "actions_caches")), 102)
        for bad in ([], data[:1], data + data, [data[0], dict(data[1], total_count=101)],
                    listing(rows + rows[:1]), listing([entry(True, "bad")])):
            with self.assertRaises(ValueError):
                p.pages(bad, "actions_caches")

    def test_protection(self):
        for i, key in enumerate(("new-tool", "msys2-clangarm64-v3-clang", p.SITE + "X",
                                 p.ZIG + "x64-e2e-v5-unknown", LEGACY + "e" * 65,
                                 "msys2-pkgs-upd:false-malformed", "wasm-plugin-wasmi-new"), 8):
            self.rows[i] = entry(i, key)
        for i, change in enumerate((dict(ref="refs/pull/1/merge"), dict(created_at=NEW),
                                    dict(last_accessed_at=NEW)), 20):
            self.rows[i] = entry(i, LEGACY + str(i) * 32, **change)
        self.execute()
        # Retired keys (priority 0) bypass the 72h recent hold; other refs stay protected.
        self.assertEqual(self.fake.deleted, [7, 22, 21])

    def test_retired_msys2_v1(self):
        self.rows[30] = entry(30, "msys2-ucrt64-v1-gcc")
        self.rows[31] = entry(31, "msys2-clangarm64-v1-clang")
        self.rows[32] = entry(32, "msys2-ucrt64-v1-gcc", last_accessed_at=NEW)
        self.rows[33] = entry(33, "msys2-clangarm64-v1-clang", ref="refs/pull/1/merge")
        self.rows[34] = entry(34, "msys2-ucrt64-v1-other")
        self.rows[35] = entry(35, "msys2-clangarm64-v3-clang")
        candidates, keep = p.plan(self.rows, self.keys, CUTOFF)
        self.assertEqual(set(candidates), {7, 30, 31, 32})
        self.assertNotIn(32, keep)
        self.assertEqual(keep[33], "other ref")
        self.assertEqual(keep[34], "outside allowlist")
        self.assertEqual(keep[35], "outside allowlist")
        # Current v2 caches remain protected.
        for i in (4, 5):
            self.assertEqual(keep[i], "current toolchain")

    def test_generations(self):
        prefix = p.ZIG + "x64-e2e-v5-"
        for i in range(8, 12):
            key = prefix + f"{i:064x}" + "-full-" + "1" * 16
            self.rows[i] = entry(i, key, created_at=f"2026-12-{i:02d}T00:00:00Z")
            self.rows[i + 10] = entry(i + 10, p.SITE + f"{i:064x}")
        self.rows[22] = entry(22, self.keys[2])
        # Within the 168h orphan window (144h old), past the 72h recent cutoff.
        self.rows[23] = entry(23, prefix + "b" * 64 + "-part-" + "1" * 16,
                              last_accessed_at="2026-12-15T00:00:00Z")
        self.rows[24] = entry(24, prefix + "c" * 64 + "-" + "1" * 16,
                              created_at="2026-12-12T00:00:00Z")
        self.rows[25] = entry(25, self.rows[8]["key"], version="b" * 64)
        candidates, keep = p.plan(self.rows, self.keys, CUTOFF, now=NOW)
        self.assertEqual(candidates[0], 7)
        self.assertEqual(set(candidates), {7, 8, 9, 18, 19, 20})
        self.assertEqual(keep[23], "incomplete fallback")
        self.assertTrue({1, 10, 11, 21, 22, 23, 24, 25} <= keep.keys())

    def test_qbe_darwin_arm64_generations(self):
        for i in range(8, 12):
            self.rows[i] = entry(i, p.QBE + f"{i:064x}-" + "1" * 16,
                                 created_at=f"2026-12-{i:02d}T00:00:00Z")
        # Same latest generation with an older cc-ver suffix: newest kept, older eligible when aged.
        self.rows[12] = entry(12, p.QBE + f"{11:064x}-" + "2" * 16, created_at="2026-12-10T00:00:00Z")
        self.rows[13] = entry(13, p.QBE + f"{8:064x}-" + "3" * 16, last_accessed_at=NEW)
        self.rows[14] = entry(14, p.QBE + f"{8:064x}-" + "4" * 16, ref="refs/pull/1/merge")
        self.rows[15] = entry(15, p.QBE + "e" * 63 + "-" + "1" * 16)
        self.rows[16] = entry(16, "qbe-darwin-arm64-v2-" + "e" * 64 + "-" + "1" * 16)
        candidates, keep = p.plan(self.rows, self.keys, CUTOFF)
        self.assertEqual(set(candidates), {7, 8, 9, 12})
        self.assertTrue({10, 11, 13, 14, 15, 16} <= keep.keys())
        self.assertEqual(keep[13], "recent")
        self.assertEqual(keep[14], "other ref")
        self.assertEqual(keep[15], "outside allowlist")
        self.assertEqual(keep[16], "outside allowlist")

    def test_qbe_windows_x86_64_generations(self):
        for i in range(8, 12):
            self.rows[i] = entry(i, p.QBE_WIN_X64 + f"{i:064x}-" + "1" * 16,
                                 created_at=f"2026-12-{i:02d}T00:00:00Z")
        self.rows[12] = entry(12, p.QBE_WIN_X64 + f"{11:064x}-" + "2" * 16, created_at="2026-12-10T00:00:00Z")
        self.rows[13] = entry(13, p.QBE_WIN_X64 + f"{8:064x}-" + "3" * 16, last_accessed_at=NEW)
        self.rows[14] = entry(14, p.QBE_WIN_X64 + f"{8:064x}-" + "4" * 16, ref="refs/pull/1/merge")
        self.rows[15] = entry(15, p.QBE_WIN_X64 + "e" * 63 + "-" + "1" * 16)
        self.rows[16] = entry(16, "qbe-windows-x86_64-v2-" + "e" * 64 + "-" + "1" * 16)
        candidates, keep = p.plan(self.rows, self.keys, CUTOFF, now=NOW)
        self.assertEqual(set(candidates), {7, 8, 9, 12})
        self.assertTrue({10, 11, 13, 14, 15, 16} <= keep.keys())
        self.assertEqual(keep[13], "recent")
        self.assertEqual(keep[14], "other ref")
        self.assertEqual(keep[15], "outside allowlist")
        self.assertEqual(keep[16], "outside allowlist")

    def test_qbe_windows_arm64_generations(self):
        for i in range(8, 12):
            self.rows[i] = entry(i, p.QBE_WIN_ARM64 + f"{i:064x}-" + "1" * 16,
                                 created_at=f"2026-12-{i:02d}T00:00:00Z")
        self.rows[12] = entry(12, p.QBE_WIN_ARM64 + f"{11:064x}-" + "2" * 16, created_at="2026-12-10T00:00:00Z")
        self.rows[13] = entry(13, p.QBE_WIN_ARM64 + f"{8:064x}-" + "3" * 16, last_accessed_at=NEW)
        self.rows[14] = entry(14, p.QBE_WIN_ARM64 + f"{8:064x}-" + "4" * 16, ref="refs/pull/1/merge")
        self.rows[15] = entry(15, p.QBE_WIN_ARM64 + "e" * 63 + "-" + "1" * 16)
        self.rows[16] = entry(16, "qbe-windows-arm64-v2-" + "e" * 64 + "-" + "1" * 16)
        candidates, keep = p.plan(self.rows, self.keys, CUTOFF, now=NOW)
        self.assertEqual(set(candidates), {7, 8, 9, 12})
        self.assertTrue({10, 11, 13, 14, 15, 16} <= keep.keys())
        self.assertEqual(keep[13], "recent")
        self.assertEqual(keep[14], "other ref")
        self.assertEqual(keep[15], "outside allowlist")
        self.assertEqual(keep[16], "outside allowlist")

    def test_qbe_san_linux_generations(self):
        # The two architectures are separate lanes: each keeps its own two newest generations.
        for base, arch_ver in ((20, "x86_64-v2"), (30, "arm64-v1")):
            prefix = p.QBE_SAN + arch_ver + "-"
            for i in range(4):
                self.rows[base + i] = entry(base + i, prefix + f"{i:064x}-" + "1" * 16,
                                            created_at=f"2026-12-{8 + i:02d}T00:00:00Z")
        self.rows[40] = entry(40, p.QBE_SAN + "x86_64-v2-" + "0" * 64 + "-" + "2" * 16, ref="refs/pull/1/merge")
        self.rows[41] = entry(41, p.QBE_SAN + "riscv64-v1-" + "0" * 64 + "-" + "1" * 16)
        self.rows[42] = entry(42, p.QBE_SAN + "x86_64-v1-" + "0" * 64 + "-" + "1" * 16, last_accessed_at=NEW)
        candidates, keep = p.plan(self.rows, self.keys, CUTOFF, now=NOW)
        self.assertEqual(set(candidates), {7, 20, 21, 30, 31, 42})
        self.assertTrue({22, 23, 32, 33} <= keep.keys())
        self.assertEqual(keep[40], "other ref")
        self.assertEqual(keep[41], "outside allowlist")

    def test_lean_cas_hard_cap(self):
        # 11 fresh entries (1h..6h old, past the 30m grace window): strictly capped to newest LEAN_CAS_KEEP (2).
        lc_pre = p.LEAN_CAS + "Linux-X64-" + "4" * 64 + "-"
        for i in range(1, 12):
            ident = 40 + i
            ts = (NOW - p.dt.timedelta(minutes=30 * (13 - i))).strftime("%Y-%m-%dT%H:%M:%SZ")
            self.rows[ident] = entry(ident, lc_pre + f"{ident:064x}", created_at=ts, last_accessed_at=ts)
        self.rows[60] = entry(60, lc_pre + "a" * 64, ref="refs/pull/1/merge", created_at=NEW, last_accessed_at=NEW)
        self.rows[61] = entry(61, lc_pre + "short", created_at=NEW, last_accessed_at=NEW)
        candidates, keep = p.plan(self.rows, self.keys, CUTOFF, now=NOW)
        self.assertEqual(set(candidates), {7, *range(41, 50)})
        self.assertTrue({50, 51} <= keep.keys())
        self.assertEqual(keep[60], "other ref")
        self.assertEqual(keep[61], "outside allowlist")

    def test_lean_cas_grace_period(self):
        lc_pre = p.LEAN_CAS + "Linux-X64-" + "4" * 64 + "-"
        fmt = lambda delta: (NOW - delta).strftime("%Y-%m-%dT%H:%M:%SZ")
        # 50 and 51 occupy the 2 LEAN_CAS_KEEP slots; 41, 42, 43 survive only via the 30m grace window.
        self.rows[50] = entry(50, lc_pre + f"{50:064x}", created_at=fmt(p.dt.timedelta(minutes=10)),
                              last_accessed_at=fmt(p.dt.timedelta(minutes=10)))
        self.rows[51] = entry(51, lc_pre + f"{51:064x}", created_at=fmt(p.dt.timedelta(minutes=5)),
                              last_accessed_at=fmt(p.dt.timedelta(minutes=5)))
        self.rows[41] = entry(41, lc_pre + f"{41:064x}", created_at=fmt(p.dt.timedelta(minutes=29)),
                              last_accessed_at=fmt(p.dt.timedelta(minutes=29)))
        self.rows[42] = entry(42, lc_pre + f"{42:064x}", created_at=OLD,
                              last_accessed_at=fmt(p.dt.timedelta(minutes=15)))
        self.rows[43] = entry(43, lc_pre + f"{43:064x}", created_at=fmt(p.dt.timedelta(minutes=30)),
                              last_accessed_at=fmt(p.dt.timedelta(minutes=30)))
        self.rows[44] = entry(44, lc_pre + f"{44:064x}", created_at=fmt(p.dt.timedelta(minutes=30, seconds=1)),
                              last_accessed_at=fmt(p.dt.timedelta(minutes=30, seconds=1)))
        candidates, keep = p.plan(self.rows, self.keys, CUTOFF, now=NOW)
        self.assertEqual(candidates, [7, 44])
        self.assertEqual(keep[41], "recent")
        self.assertEqual(keep[42], "recent")
        self.assertEqual(keep[43], "recent")
        self.assertTrue({50, 51} <= keep.keys())
        # Verify grace is what keeps 41/42/43: moving now past the 30m window makes them eligible.
        later_candidates, later_keep = p.plan(self.rows, self.keys, CUTOFF, now=NOW + p.dt.timedelta(minutes=31))
        self.assertEqual(set(later_candidates), {7, 41, 42, 43, 44})
        self.assertTrue({50, 51} <= later_keep.keys())

    def test_lean_build_v1_hard_cap_and_grace(self):
        # 5 fresh lean-build-v1 entries (3 aged 2h..3h past 30m grace; 2 newest at 10m/5m kept).
        lb_pre = p.LEAN_BUILD + "1" * 64 + "-" + "2" * 64 + "-Linux-X64-v4.4.0-" + "3" * 40 + "-"
        fmt = lambda delta: (NOW - delta).strftime("%Y-%m-%dT%H:%M:%SZ")
        for ident, mins in ((40, 180), (41, 150), (42, 120), (43, 10), (44, 5)):
            ts = fmt(p.dt.timedelta(minutes=mins))
            self.rows[ident] = entry(ident, lb_pre + f"{ident:064x}", created_at=ts, last_accessed_at=ts)
        # Grace-window checks relative to the two kept newest entries (43, 44).
        self.rows[50] = entry(50, lb_pre + f"{50:064x}", created_at=fmt(p.dt.timedelta(minutes=29)),
                              last_accessed_at=fmt(p.dt.timedelta(minutes=29)))
        self.rows[51] = entry(51, lb_pre + f"{51:064x}", created_at=OLD,
                              last_accessed_at=fmt(p.dt.timedelta(minutes=15)))
        self.rows[52] = entry(52, lb_pre + f"{52:064x}", created_at=fmt(p.dt.timedelta(minutes=30)),
                              last_accessed_at=fmt(p.dt.timedelta(minutes=30)))
        self.rows[53] = entry(53, lb_pre + f"{53:064x}", created_at=fmt(p.dt.timedelta(minutes=30, seconds=1)),
                              last_accessed_at=fmt(p.dt.timedelta(minutes=30, seconds=1)))
        self.rows[60] = entry(60, lb_pre + "a" * 64, ref="refs/pull/1/merge", created_at=NEW, last_accessed_at=NEW)
        self.rows[61] = entry(61, lb_pre + "short", created_at=NEW, last_accessed_at=NEW)
        candidates, keep = p.plan(self.rows, self.keys, CUTOFF, now=NOW)
        self.assertEqual(set(candidates), {7, 40, 41, 42, 53})
        self.assertEqual(keep[50], "recent")
        self.assertEqual(keep[51], "recent")
        self.assertEqual(keep[52], "recent")
        self.assertTrue({43, 44} <= keep.keys())
        self.assertEqual(keep[60], "other ref")
        self.assertEqual(keep[61], "outside allowlist")
        # Once past the 30m grace window, 50/51/52 become eligible while 43/44 remain.
        later_candidates, later_keep = p.plan(self.rows, self.keys, CUTOFF, now=NOW + p.dt.timedelta(minutes=31))
        self.assertEqual(set(later_candidates), {7, 40, 41, 42, 50, 51, 52, 53})
        self.assertTrue({43, 44} <= later_keep.keys())

    def test_pion_seed_v1_cap_and_grace(self):
        # 5 entries across two SEED_BLOBs: 40/41 (old blob) and 42 (same new blob, older sha)
        # aged 2h..3h past 30m grace; 43/44 (new blob) at 10m/5m kept.
        blob1, blob2, blob3 = "1" * 40, "2" * 40, "3" * 40
        fmt = lambda delta: (NOW - delta).strftime("%Y-%m-%dT%H:%M:%SZ")
        key = lambda blob, i: f"{p.PION_SEED}{blob}-{i:040x}"
        for ident, blob, mins in ((40, blob1, 180), (41, blob1, 150), (42, blob2, 120),
                                  (43, blob2, 10), (44, blob2, 5)):
            ts = fmt(p.dt.timedelta(minutes=mins))
            self.rows[ident] = entry(ident, key(blob, ident), created_at=ts, last_accessed_at=ts)
        # Grace-window checks relative to the two kept newest entries (43, 44).
        self.rows[50] = entry(50, key(blob1, 50), created_at=fmt(p.dt.timedelta(minutes=29)),
                              last_accessed_at=fmt(p.dt.timedelta(minutes=29)))
        self.rows[51] = entry(51, key(blob1, 51), created_at=OLD,
                              last_accessed_at=fmt(p.dt.timedelta(minutes=15)))
        self.rows[52] = entry(52, key(blob2, 52), created_at=fmt(p.dt.timedelta(minutes=30)),
                              last_accessed_at=fmt(p.dt.timedelta(minutes=30)))
        self.rows[53] = entry(53, key(blob2, 53), created_at=fmt(p.dt.timedelta(minutes=30, seconds=1)),
                              last_accessed_at=fmt(p.dt.timedelta(minutes=30, seconds=1)))
        # Non-main ref and malformed keys remain protected.
        self.rows[60] = entry(60, key(blob2, 60), ref="refs/pull/1/merge", created_at=NEW, last_accessed_at=NEW)
        self.rows[61] = entry(61, p.PION_SEED + "1" * 39 + "-" + "a" * 40, created_at=NEW, last_accessed_at=NEW)
        self.rows[62] = entry(62, p.PION_SEED + "1" * 40 + "-" + "a" * 39, created_at=NEW, last_accessed_at=NEW)
        self.rows[63] = entry(63, key(blob2, 63) + "-extra", created_at=NEW, last_accessed_at=NEW)
        self.rows[64] = entry(64, p.PION_SEED + "A" * 40 + "-" + "b" * 40, created_at=NEW, last_accessed_at=NEW)
        self.rows[65] = entry(65, "pion-seed-v2-" + blob2 + "-" + "c" * 40, created_at=NEW, last_accessed_at=NEW)
        candidates, keep = p.plan(self.rows, self.keys, CUTOFF, now=NOW)
        self.assertEqual(set(candidates), {7, 40, 41, 42, 53})
        self.assertEqual(keep[50], "recent")
        self.assertEqual(keep[51], "recent")
        self.assertEqual(keep[52], "recent")
        self.assertTrue({43, 44} <= keep.keys())
        self.assertEqual(keep[60], "other ref")
        for bad in (61, 62, 63, 64, 65):
            self.assertEqual(keep[bad], "outside allowlist")
        # Once past the 30m grace window, 50/51/52 become eligible while 43/44 remain.
        later_candidates, later_keep = p.plan(self.rows, self.keys, CUTOFF, now=NOW + p.dt.timedelta(minutes=31))
        self.assertEqual(set(later_candidates), {7, 40, 41, 42, 50, 51, 52, 53})
        self.assertTrue({43, 44} <= later_keep.keys())
        # Upgrading SEED_BLOB to blob3 keeps the newest 2 across all blobs (45, 44), retiring 43 once aged.
        ts3 = (NOW + p.dt.timedelta(minutes=32)).strftime("%Y-%m-%dT%H:%M:%SZ")
        self.rows[45] = entry(45, key(blob3, 45), created_at=ts3, last_accessed_at=ts3)
        upgrade_candidates, upgrade_keep = p.plan(self.rows, self.keys, CUTOFF, now=NOW + p.dt.timedelta(minutes=41))
        self.assertEqual(set(upgrade_candidates), {7, 40, 41, 42, 43, 50, 51, 52, 53})
        self.assertTrue({44, 45} <= upgrade_keep.keys())

    def test_aged_orphan_part(self):
        prefix = p.ZIG + "arm64-prep-v5-"
        # Newer complete generation in the same (arm64-prep, version) group.
        self.rows[30] = entry(30, prefix + "1" * 64 + "-full-" + "1" * 16,
                              created_at="2026-12-20T00:00:00Z", last_accessed_at="2026-12-20T00:00:00Z")
        # >168h (222h) superseded orphan -part- -> candidate.
        self.rows[31] = entry(31, prefix + "2" * 64 + "-part-" + "2" * 16,
                              created_at="2026-12-11T00:00:00Z", last_accessed_at="2026-12-12T00:00:00Z")
        # <=168h (144h) superseded orphan -part- -> kept.
        self.rows[32] = entry(32, prefix + "3" * 64 + "-part-" + "3" * 16,
                              created_at="2026-12-15T00:00:00Z", last_accessed_at="2026-12-15T00:00:00Z")
        # >168h created, recently accessed (144h) -> kept.
        self.rows[33] = entry(33, prefix + "4" * 64 + "-part-" + "4" * 16,
                              created_at="2026-12-01T00:00:00Z", last_accessed_at="2026-12-15T00:00:00Z")
        # >168h other ref -> kept.
        self.rows[34] = entry(34, prefix + "5" * 64 + "-part-" + "5" * 16,
                              created_at="2026-12-01T00:00:00Z", last_accessed_at="2026-12-01T00:00:00Z",
                              ref="refs/pull/1/merge")
        # >168h orphan -part- in another cache version with NO newer -full- -> kept.
        self.rows[35] = entry(35, prefix + "6" * 64 + "-part-" + "6" * 16, version="b" * 64,
                              created_at="2026-12-01T00:00:00Z", last_accessed_at="2026-12-01T00:00:00Z")
        candidates, keep = p.plan(self.rows, self.keys, CUTOFF, now=NOW)
        self.assertEqual(set(candidates), {7, 31})
        self.assertEqual(keep[32], "incomplete fallback")
        self.assertEqual(keep[33], "incomplete fallback")
        self.assertEqual(keep[34], "other ref")
        self.assertEqual(keep[35], "latest fallback")

    def test_retired_x64_prep_v5(self):
        h = "a" * 64
        prefix = p.ZIG + "x64-prep-v5-"
        self.rows[30] = entry(30, prefix + h + "-full-" + "1" * 16)
        self.rows[31] = entry(31, prefix + h + "-part-" + "2" * 16)
        self.rows[32] = entry(32, prefix + h + "-full-" + "3" * 16, last_accessed_at=NEW)
        self.rows[33] = entry(33, prefix + h + "-full-" + "4" * 16, ref="refs/pull/1/merge")
        self.rows[34] = entry(34, prefix + "short-full-" + "5" * 16)
        self.rows[35] = entry(35, prefix + h + "-other-" + "6" * 16)
        candidates, keep = p.plan(self.rows, self.keys, CUTOFF)
        self.assertEqual(set(candidates), {7, 30, 31, 32})
        self.assertNotIn(32, keep)
        self.assertEqual(keep[33], "other ref")
        self.assertEqual(keep[34], "outside allowlist")
        self.assertEqual(keep[35], "outside allowlist")

    def test_formal_proofs_and_qbe_linux_generations(self):
        # qbe-linux-x86_64-v1: keep newest 2 complete generations + recent + other ref.
        for i in range(8, 12):
            self.rows[i] = entry(i, p.QBE_LINUX + f"{i:064x}-" + "1" * 16,
                                 created_at=f"2026-12-{i:02d}T00:00:00Z")
        self.rows[12] = entry(12, p.QBE_LINUX + "e" * 63 + "-" + "1" * 16)
        # lean-toolchain-v2: keep newest 2 complete generations + recent + other ref; retired lean-toolchain-v1 is pruned first.
        lt_pre = p.LEAN_TOOLCHAIN + "1" * 64 + "-Linux-X64-v4.4.0-" + "3" * 40 + "-"
        for i in range(29, 32):
            self.rows[i] = entry(i, lt_pre + f"{i:064x}",
                                 created_at=f"2026-12-{i - 20:02d}T00:00:00Z")
        self.rows[32] = entry(32, lt_pre + "bad")
        self.rows[33] = entry(33, lt_pre + "8" * 64, last_accessed_at=NEW)
        # lean-build-v1: keep newest 2 complete generations; retired lean-proof-v3/v4 are pruned first.
        lb_pre = p.LEAN_BUILD + "1" * 64 + "-" + "2" * 64 + "-Linux-X64-v4.4.0-" + "3" * 40 + "-"
        for i in range(13, 16):
            self.rows[i] = entry(i, lb_pre + f"{i:064x}",
                                 created_at=f"2026-12-{i:02d}T00:00:00Z")
        self.rows[16] = entry(16, lb_pre + "bad")
        # lean-pion-cas-v1: keep newest 2 complete generations.
        lc_pre = p.LEAN_CAS + "Linux-X64-" + "4" * 64 + "-"
        for i in range(17, 20):
            self.rows[i] = entry(i, lc_pre + f"{i:064x}",
                                 created_at=f"2026-12-{i:02d}T00:00:00Z")
        self.rows[20] = entry(20, lc_pre + "short")
        # genmc-noble-x64: keep newest 2 complete generations.
        gm_pre = p.GENMC + "llvm18-o1-"
        for i in range(21, 24):
            self.rows[i] = entry(i, gm_pre + f"{i:040x}",
                                 created_at=f"2026-12-{i - 10:02d}T00:00:00Z")
        self.rows[24] = entry(24, gm_pre + "short")
        retired_v3 = "lean-proof-v3-" + "1" * 64 + "-" + "2" * 64 + "-Linux-X64-v4.4.0-" + "3" * 40 + "-"
        retired_v4 = "lean-proof-v4-" + "1" * 64 + "-" + "2" * 64 + "-Linux-X64-v4.4.0-" + "3" * 40 + "-"
        self.rows[25] = entry(25, retired_v3 + "5" * 64)
        self.rows[26] = entry(26, retired_v3 + "bad")
        self.rows[27] = entry(27, retired_v3 + "6" * 64, last_accessed_at=NEW)
        self.rows[28] = entry(28, retired_v3 + "7" * 64, ref="refs/pull/1/merge")
        self.rows[34] = entry(34, retired_v4 + "9" * 64, last_accessed_at=NEW)
        self.rows[35] = entry(35, retired_v4 + "a" * 64, ref="refs/pull/1/merge")
        retired_lt1 = "lean-toolchain-v1-" + "1" * 64 + "-Linux-X64-v4.4.0-" + "3" * 40 + "-"
        self.rows[36] = entry(36, retired_lt1 + "b" * 64)
        self.rows[37] = entry(37, retired_lt1 + "bad")
        self.rows[38] = entry(38, retired_lt1 + "c" * 64, last_accessed_at=NEW)
        self.rows[39] = entry(39, retired_lt1 + "d" * 64, ref="refs/pull/1/merge")
        candidates, keep = p.plan(self.rows, self.keys, CUTOFF)
        self.assertEqual(candidates[:6], [7, 25, 27, 34, 36, 38])
        self.assertEqual(set(candidates), {7, 8, 9, 13, 17, 21, 25, 27, 29, 34, 36, 38})
        self.assertTrue({10, 11, 14, 15, 18, 19, 22, 23, 30, 31, 33} <= keep.keys())
        self.assertNotIn(27, keep)
        self.assertNotIn(34, keep)
        self.assertEqual(keep[28], "other ref")
        self.assertEqual(keep[35], "other ref")
        self.assertEqual(keep[39], "other ref")
        self.assertEqual(keep[33], "recent")
        for bad in (12, 16, 20, 24, 26, 32, 37):
            self.assertEqual(keep[bad], "outside allowlist")

    def test_concurrent_change(self):
        for read in (2, 3):
            for change in (dict(last_accessed_at=NEW), dict(ref="refs/heads/other"),
                           dict(version="b" * 64), dict(key=LEGACY + "2" * 64)):
                self.rows[7] = entry(7, LEGACY + "1" * 64)
                self.fake.reads = 0
                self.fake.update = lambda: self.rows[7].update(change) if self.fake.reads == read else None
                self.execute()
                self.assertFalse(self.fake.deleted)

    def test_busy_or_changed_head(self):
        with patch.dict(p.os.environ, GITHUB_RUN_ID="12"):
            for state in ("queued", "in_progress"):
                self.fake.runs = [dict(id=13, status=state, created_at=OLD, updated_at="2026-12-21T04:00:00Z")]
                self.execute()
                self.assertFalse(self.fake.deleted)
            self.fake.runs = [dict(id=12, status="in_progress")]
            self.fake.head = "2" * 40
            self.execute()
            self.assertFalse(self.fake.deleted)
            self.fake.head = HEAD
            self.execute()
            self.assertEqual(self.fake.deleted, [7])

    def test_move_before_delete(self):
        def move():
            if self.fake.reads == 3:
                self.fake.head = "3" * 40
        self.fake.update = move
        self.execute()
        self.assertFalse(self.fake.deleted)

    def test_move_mid_batch(self):
        for i in (8, 9):
            self.rows[i] = entry(i, LEGACY + f"{i:064x}")

        def move():
            if self.fake.deleted:
                self.fake.head = "a" * 40
        self.fake.update = move
        self.execute()
        self.assertEqual(self.fake.deleted, [7])

    def test_invalid_ref(self):
        valid = dict(ref=p.MAIN, object=dict(sha=HEAD))
        for bad in (None, [], [valid, valid], [None], [{}], [dict(valid, ref="other")],
                    [dict(valid, object=None)], [dict(valid, object={})]):
            with patch.object(p, "api", return_value=bad), self.assertRaises(ValueError):
                p.verify_head(HEAD)
        for sha in (None, 42, "a" * 39, "A" * 40, "z" * 40, "0" * 41):
            self.fake.head = sha
            with self.assertRaises(ValueError):
                self.execute()
        self.assertFalse(self.fake.deleted)

    def test_retry_run_count(self):
        self.fake.queued_pages = [[dict(total_count=1, workflow_runs=[])]]
        with patch.object(p.time, "sleep") as sleep:
            self.execute()
            sleep.assert_called_once_with(2)
        self.assertEqual(self.fake.deleted, [7])

    def test_unstable_or_large_run_listing(self):
        for response in ([dict(total_count=1, workflow_runs=[])],
                         listing([dict(id=13, status="in_progress")], "workflow_runs"),
                         [dict(total_count=101, workflow_runs=[])],
                         listing([dict(id=i, status="queued", created_at=OLD, updated_at=OLD)
                                  for i in range(1, 102)], "workflow_runs")):
            self.fake.queued_pages = [response, response]
            with patch.object(p.time, "sleep") as sleep:
                self.execute()
                sleep.assert_called_once_with(2)
            self.assertFalse(self.fake.queued_pages)
            self.assertFalse(self.fake.deleted)

    def test_stale_queue(self):
        self.fake.runs = [dict(id=13, status="queued", created_at=OLD, updated_at="2026-12-20T04:07:59Z")]
        self.execute()
        self.assertEqual(self.fake.deleted, [7])

    def test_active_runs(self):
        boundary = "2026-12-20T04:08:00Z"
        recent = "2026-12-21T04:00:00Z"
        with patch.dict(p.os.environ, GITHUB_RUN_ID="12"):
            for state, created, updated in (("in_progress", OLD, OLD), ("queued", OLD, boundary),
                                            ("queued", recent, OLD), ("queued", OLD, recent)):
                self.fake.runs = [dict(id=13, status=state, created_at=created, updated_at=updated)]
                self.execute()
                self.assertFalse(self.fake.deleted)

    def test_read_only_events_do_not_defer(self):
        recent = "2026-12-21T04:00:00Z"
        with patch.dict(p.os.environ, GITHUB_RUN_ID="12"):
            for state in ("queued", "in_progress"):
                for event in ("pull_request", "pull_request_target", "merge_group"):
                    self.rows[7] = entry(7, LEGACY + "1" * 64)
                    self.fake.deleted = []
                    self.fake.runs = [dict(id=13, status=state, event=event, created_at=recent, updated_at=recent)]
                    self.execute()
                    self.assertEqual(self.fake.deleted, [7], (state, event))
            self.rows[7] = entry(7, LEGACY + "1" * 64)
            self.fake.deleted = []
            self.fake.runs = [
                dict(id=13, status="queued", event="pull_request", created_at=recent, updated_at=recent),
                dict(id=14, status="in_progress", event="merge_group", created_at=recent, updated_at=recent),
            ]
            self.execute()
            self.assertEqual(self.fake.deleted, [7])

    def test_active_non_pr_and_missing_event_defer(self):
        recent = "2026-12-21T04:00:00Z"
        with patch.dict(p.os.environ, GITHUB_RUN_ID="12"):
            for state in ("queued", "in_progress"):
                for event in ("push", "schedule", "workflow_dispatch", None, "", 123, ["pull_request"], {"e": "pull_request"}):
                    self.fake.runs = [dict(id=13, status=state, event=event, created_at=recent, updated_at=recent)]
                    self.execute()
                    self.assertFalse(self.fake.deleted, (state, event))
                self.fake.runs = [dict(id=13, status=state, created_at=recent, updated_at=recent)]
                self.execute()
                self.assertFalse(self.fake.deleted, (state, "missing"))
            self.fake.runs = [
                dict(id=13, status="in_progress", event="pull_request", created_at=recent, updated_at=recent),
                dict(id=14, status="queued", event="push", created_at=recent, updated_at=recent),
            ]
            self.execute()
            self.assertFalse(self.fake.deleted)

    def test_invalid_queue_time(self):
        for field in ("created_at", "updated_at"):
            for bad in (None, "badZ", "2026-12-01Z", "2026-12-01T00:00:00"):
                run = dict(id=13, status="queued", created_at=OLD, updated_at=OLD)
                run[field] = bad
                self.fake.runs = [run]
                with self.assertRaises(ValueError):
                    self.execute()
                self.assertFalse(self.fake.deleted)

    def test_offline(self):
        with patch.object(p, "api", side_effect=AssertionError), contextlib.redirect_stdout(io.StringIO()):
            with patch.object(Path, "read_text", return_value=json.dumps(listing(list(self.rows.values())))):
                p.main(["--snapshot-json", "offline.json"])

    def test_api_failure(self):
        def fail():
            if self.fake.reads == 2:
                raise OSError("unavailable")
        self.fake.update = fail
        with self.assertRaises(OSError):
            self.execute()
        self.assertFalse(self.fake.deleted)

    def test_postcondition(self):
        def lose():
            if self.fake.deleted:
                self.rows.pop(1)
        self.fake.update = lose
        with self.assertRaises(ValueError):
            self.execute()

    def test_default_and_cap(self):
        with patch.object(p, "api", self.fake), patch.object(p, "git", return_value=HEAD.encode()), \
                patch.object(p, "production_keys", return_value=self.keys), contextlib.redirect_stdout(io.StringIO()):
            p.main([])
            p.main(["--dry-run"])
            p.main(["--dry-run", "--max-deletes", "80"])
            p.main(["--dry-run", "--max-deletes", "100"])
            for args in (["--apply", "--snapshot-json", "unused"], ["--min-age-hours", "1"],
                         ["--max-deletes", "0"], ["--max-deletes", "101"]):
                with self.assertRaises(ValueError):
                    p.main(args)
        self.assertFalse(self.fake.deleted)
        for i in range(8, 60):
            self.rows[i] = entry(i, LEGACY + f"{i:064x}")
        self.execute()
        self.assertEqual(self.fake.deleted, list(range(7, 47)))


def replay(path):
    with path.open() as stream:
        data = [dict(id=int(r["id"]), key=r["key"], ref=r["ref"], version=r["version"],
                     size_in_bytes=int(r["bytes"]), created_at=r["created"], last_accessed_at=r["accessed"])
                for r in csv.DictReader(stream)]
    rows = p.pages(listing(data), "actions_caches")
    keys = p.production_keys()
    candidates, keep = p.plan(rows, keys, CUTOFF, now=NOW)
    for i in candidates:
        row = rows[i]
        assert row["ref"] == p.MAIN
        if p.RETIRED.fullmatch(row["key"]):
            continue
        if not row["key"].startswith((p.LEAN_CAS, p.LEAN_BUILD, p.PION_SEED)):
            assert max(p.timestamp(row[k]) for k in ("created_at", "last_accessed_at")) < CUTOFF
        else:
            assert max(p.timestamp(row[k]) for k in ("created_at", "last_accessed_at")) < NOW - p.LEAN_CAS_GRACE
        assert not row["key"].startswith(tuple(keys[0] + keys[1] + [keys[2]]))
    for prefix in [p.ZIG + lane + "-v5-" for lane in p.LANES] + [p.SITE]:
        matching = [r for r in data if r["ref"] == p.MAIN and r["key"].startswith(prefix)]
        matching.sort(key=lambda r: (r["created_at"], r["id"]), reverse=True)
        complete = [r for r in matching if prefix == p.SITE or "-full-" in r["key"]]
        if matching:
            assert matching[0]["id"] in keep
        assert all(r["id"] in keep for r in complete[:2])
    print("total", len(rows), "protected", len(keep))
    for label, ids in (("eligible", candidates), ("batch", candidates[:40])):
        print(label, len(ids), "bytes", sum(rows[i]["size_in_bytes"] for i in ids))
    print(json.dumps(candidates))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--replay", type=Path)
    args = parser.parse_args()
    if args.replay:
        replay(args.replay)
    else:
        unittest.main(argv=[__file__], verbosity=2)
