"""Loopback transport with a fixed v4 transcript from the reference client."""

import base64
import contextlib
import io
import hashlib
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import struct
import tempfile
import time
from threading import Thread
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import garden_patch as garden
import pion_repro as repro

DIFF = b"diff --git a/n b/n\n--- a/n\n+++ b/n\n@@ -1 +1 @@\n-a\n+b\n"
CHANGE = dict(base_oid="1"*40, result_tree_oid="2"*40, patch_sha256=hashlib.sha256(DIFF).hexdigest())
RAW = b"\4" + bytes(64) + struct.pack(">QQBBB", 100, 220, 16, 32, 4)
AUDIT = bytes(range(32))
# Independent v4 test vector using the raw challenge
# and audit above, receipt suffix A * 32. Check every proof byte, including order.
META = "91c1b46e044252a612fe6369a38aeeaf2f877584418cc5e7aadf654ee278823d"
ROOT = "fb10185eb3d35f17b4f208440776d9234251ec4f7bb38076a8d36a6de1903c71"
FRAME = "98a122fb9a77e8331e25ace5b5c3c9fdf72606a36e6febbda649a51d96000cdb"


def token(raw):
    return ".".join(base64.urlsafe_b64encode(s).rstrip(b"=").decode() for s in (raw, bytes(32)))


COMMIT = dict(challenge=token(RAW), patch_sha256=CHANGE["patch_sha256"], meta_sha256=META,
              merkle_root=ROOT)
TICKET = token(RAW[:49] + hashlib.sha256(RAW).digest() + RAW[73:81] +
               bytes.fromhex(CHANGE["patch_sha256"] + META + ROOT) + AUDIT + RAW[-3:] +
               struct.pack(">Q", 160))


class Inbox(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        data = self.rfile.read(int(self.headers["Content-Length"]))
        op = self.path.removeprefix("/api/v1/public/demo/repos/app/patches/")
        self.server.ops.append(op)
        code, result = 400, {}
        if self.server.oversize:
            code, result = 200, "a" * garden.LIMIT
        elif self.server.redirect:
            code = 307
        elif op == "challenge":
            code = 200
            result = dict(challenge=token(RAW), algorithm="shake256-drsample-2pass-v4",
                          block_bytes=1024, mem_exp=16, audit_k=32, window_c=4,
                          max_patch_bytes=self.server.budget, expires_at=220)
        elif op == "commit" and json.loads(data) == COMMIT and not self.server.receipt.exists():
            code = 200
            result = dict(upload_ticket=TICKET, expires_in=60, audit_seed=AUDIT.hex())
        elif (op == "submit" and self.headers["X-Garden-Upload-Ticket"] == TICKET
              and self.server.receipt.is_file()):
            if (self.headers["Content-Type"] == "application/octet-stream" and
                    hashlib.sha256(data).hexdigest() == FRAME):
                self.server.frame = data
                code = 201
                result = dict(number=7, status="pending", base_oid="1"*40, result_tree_oid="2"*40)
        elif op == "withdraw" and self.headers["X-Garden-Receipt"] == "gdn_prcp_" + "A"*32:
            code, result = 200, dict(number=7, status="withdrawn")
        self.send_response(code)
        if code == 307:
            self.send_header("Location", "/redirected")
        self.end_headers()
        self.wfile.write(json.dumps(result).encode())


class Protocol(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.args = SimpleNamespace(repo="https://example.org/demo/app", name="Lin",
                                    email="lin@example.org", title="Edit", dry_run=False,
                                    receipt_file=Path(tmp.name) / "receipt")
        server = self.server = HTTPServer(("127.0.0.1", 0), Inbox)
        server.ops, server.redirect, server.budget = [], False, garden.LIMIT
        server.receipt = self.args.receipt_file
        server.oversize = False
        thread = Thread(target=server.serve_forever, args=(0.01,))
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(thread.join)
        self.addCleanup(server.shutdown)

        def connect(host, timeout):
            self.assertEqual(host, "example.org")
            return HTTPConnection(*server.server_address, timeout=timeout)

        for mock in (patch.object(garden, "HTTPSConnection", connect),
                     patch.object(garden, "time", SimpleNamespace(time=lambda: 100, monotonic=time.monotonic)),
                     patch.object(garden.secrets, "token_urlsafe", return_value="A"*32)):
            mock.start()
            self.addCleanup(mock.stop)

    def test_v4_submit_tamper_withdraw(self):
        result = garden.submit(self.args, DIFF, CHANGE)
        self.assertEqual((result["number"], result["status"]), (7, "pending"))
        self.assertNotIn("gdn_prcp_", str(result))
        self.assertEqual(self.args.receipt_file.stat().st_mode & 0o777, 0o600)
        bad = bytearray(self.server.frame)
        bad[-1] ^= 1
        with self.assertRaises(garden.Rejected):
            garden.post(self.args.repo, "submit", bad, {"X-Garden-Upload-Ticket": TICKET})
        with self.assertRaises(garden.Rejected):
            garden.post(self.args.repo, "commit", garden.encode(dict(COMMIT, merkle_root="0"*64)))
        self.assertEqual(garden.withdraw(self.args.repo, self.args.receipt_file),
                         dict(number=7, status="withdrawn"))
        self.assertEqual(self.server.ops, ["challenge", "commit", "submit", "submit", "commit", "withdraw"])

    def test_no_upload_or_redirect(self):
        for data in (b"+ghp_example", b"+https://user@example.org/repo", b"+/home/lin/a",
                     b"+-----BEGIN PRIVATE KEY-----", b"a"*garden.LIMIT):
            with self.assertRaises(garden.Rejected):
                garden.submit(self.args, data, CHANGE)
        self.assertEqual(self.server.ops, [])
        self.server.budget = len(DIFF)
        with self.assertRaisesRegex(garden.Rejected, "budget"):
            garden.submit(self.args, DIFF, CHANGE)
        self.server.redirect = True
        with self.assertRaisesRegex(garden.Rejected, "307"):
            garden.submit(self.args, DIFF, CHANGE)
        self.assertEqual(self.server.ops, ["challenge", "challenge"])
        self.assertFalse(self.args.receipt_file.exists())

    def test_public_text(self):
        for line in ('if token == EOF {', 'fn next(token : Token)', 'let next_token = lex(src)',
                     'secret: Bytes,', 'x = cond ? a:/*c*/b', 'let p = "/tmp/out"', '// see /etc/hosts',
                     'diff --git a/data/x.pion b/data/x.pion', 'site/data/x.pion',
                     'a/root/x.pion', 'a/users/x.pion', 'import "app/users/model"', 'route("/users/", …)',
                     r'printf("%s:\n", …)', r'"x:\t"', r'a:\n', r'x:\r', r'x:\0', r'x:\\', r'x:\"', r"x:\'",
                     'let token = "("', 'let token = "x"', '// the bearer of this receipt',
                     'TOKEN=$API_TOKEN', 'TOKEN="$API_TOKEN"', 'token = "<example>"',
                     'SECRET = getenv("SECRET")', 'let token = self.lexer.current_token;',
                     'token: authentication.TokenKind,', '// Uses Bearer authentication.',
                     '-H "Authorization: Bearer $TOKEN"', 'fetch("/data/config.json")',
                     'href="/home/"', 'MAX_TOKEN = 100000', '/opt/app', '/workspace/app'):
            with self.subTest(line=line):
                garden.public_text(("+" + line).encode())
        for line in ('Authorization: Bearer 0123456789abcdefghij', 'ghp_example', 'gho_example',
                     'ghu_example', 'ghs_example', 'ghr_example', 'github_pat_example', 'gdn_prcp_example',
                     'sk-abcdefgh12345678', 'AKIA' + 'A'*16, 'ASIA' + 'B'*16, 'xoxb-example',
                     'xoxa-example', 'xoxp-example', 'xoxr-example', 'xoxs-example',
                     'https://person:pass@example.org', '-----BEGIN OPENSSH PRIVATE KEY-----',
                     '/home/lin/project', '/Users/lin/project', '-I/home/lin/include',
                     '/private/var/folders/user', '/var/folders/lin', 'file:///home/lin/project',
                     '/mnt/c/Users/alice/x', '~/app', r'C:\Users\alice', r'C:\Temp\x',
                     r'D:\ProgramData\x', 'C:/Users/alice'):
            with self.subTest(line=line), self.assertRaisesRegex(garden.Rejected, "private data"):
                garden.public_text(("+" + line).encode())

    def test_only_additions_and_identity_are_screened(self):
        raw = b"From: file:///home/lin/project\n+ghp_example\n"
        garden.metadata(self.args, raw, CHANGE, META)
        for bad in (b"\xff", b"\x00"):
            with self.assertRaises(garden.Rejected):
                garden.metadata(self.args, raw + bad, CHANGE, META)
        diff = (b"diff --git a/home/x.pion b/home/x.pion\n"
                b"--- a/home/x.pion\n+++ b/home/x.pion\n@@ -1,2 +1,2 @@\n"
                b" ghp_context\n-file:///home/lin/project\n+MAX_TOKEN = 100000\n")
        with patch.object(garden, "post", side_effect=garden.Rejected("reached challenge")):
            with self.assertRaisesRegex(garden.Rejected, "reached challenge"):
                garden.submit(self.args, diff, CHANGE)
            with self.assertRaisesRegex(garden.Rejected, "private data"):
                garden.submit(self.args, diff + b"+file:///home/lin/project\n", CHANGE)
            for field in ("name", "title", "email"):
                with patch.object(self.args, field, "ghp_example"), self.assertRaisesRegex(
                        garden.Rejected, "private data"):
                    garden.submit(self.args, diff, CHANGE)

    def test_frame_budget_before_network_or_work(self):
        with patch.object(garden, "dag") as dag:
            for self.args.dry_run in (False, True):
                with self.assertRaisesRegex(garden.Rejected, "worst-case frame"):
                    garden.submit(self.args, b"a" * (garden.LIMIT - 10 - 513 * (1028 + 19*32)), CHANGE)
            dag.assert_not_called()
        self.assertEqual(self.server.ops, [])

    def test_receipt_preflight_and_memory_error(self):
        argv = ["submit-patch", "--title", "Edit", "--name", "Lin", "--email", "lin@example.org",
                "--repo", self.args.repo, "--patch", "change.diff", "program"]
        path = self.args.receipt_file
        path.write_text("existing")

        def run(extra, reason):
            with contextlib.redirect_stdout(io.StringIO()) as output:
                self.assertEqual(repro.main(argv + extra), 1)
            obj = json.loads(output.getvalue())
            self.assertEqual((obj["status"], obj["error"]), ("rejected", reason))

        with patch.object(repro, "verify", side_effect=MemoryError) as verify:
            run([], "--receipt-file is required")
            run(["--receipt-file", str(path)], "--receipt-file already exists")
            reason = "--receipt-file requires a writable parent directory"
            run(["--receipt-file", str(path.parent / "missing" / "receipt")], reason)
            with patch.object(repro.os, "access", return_value=False):
                run(["--receipt-file", str(path.parent / "new")], reason)
            verify.assert_not_called()
            run(["--dry-run"], "insufficient memory")
        with self.assertRaisesRegex(garden.Rejected, "already exists"):
            garden.save_receipt(path, self.args.repo, "new")
        self.assertEqual(path.read_text(), "existing")
        self.assertEqual(self.server.ops, [])

    def test_receipt_lifetime(self):
        path = self.args.receipt_file
        with patch.object(garden, "dag", side_effect=MemoryError), self.assertRaises(MemoryError):
            garden.submit(self.args, DIFF, CHANGE)
        self.assertFalse(path.exists())
        with patch.object(garden.os, "fsync", side_effect=OSError), self.assertRaises(OSError):
            garden.save_receipt(path, self.args.repo, "value")
        self.assertFalse(path.exists())
        with patch.object(garden, "dag", return_value=([], [[bytes.fromhex(ROOT)]])):
            with patch.dict(COMMIT, merkle_root="0"*64), self.assertRaisesRegex(
                    garden.Rejected, "commit HTTP 400"):
                garden.submit(self.args, DIFF, CHANGE)
            self.assertFalse(path.exists())
            with patch.object(garden.time, "time", side_effect=[100, 220]), self.assertRaisesRegex(
                    garden.Rejected, "challenge expired during proof"):
                garden.submit(self.args, DIFF, CHANGE)
            self.assertFalse(path.exists())
            with patch.object(garden.time, "time", side_effect=[100, 100, 160]), self.assertRaisesRegex(
                    garden.Rejected, "expired ticket"):
                garden.submit(self.args, DIFF, CHANGE)
            self.assertFalse(path.exists())
            with patch(
                    __name__ + ".TICKET", token(bytes([4]) + bytes(227))), self.assertRaisesRegex(
                    garden.Rejected, "ticket does not match commitment"):
                garden.submit(self.args, DIFF, CHANGE)
            self.assertFalse(path.exists())
            with patch.object(garden, "proof", return_value=b"bad frame"):
                with patch.object(garden.time, "time", side_effect=[100]*3 + [160]), self.assertRaisesRegex(
                        garden.Rejected, "expired ticket"):
                    garden.submit(self.args, DIFF, CHANGE)
                self.assertFalse(path.exists())
                self.assertNotIn("submit", self.server.ops)
                with self.assertRaisesRegex(garden.Rejected, "submit HTTP 400"):
                    garden.submit(self.args, DIFF, CHANGE)
                self.assertTrue(path.is_file())

    def test_upload_connection_failure_leaves_no_receipt(self):
        path = self.args.receipt_file
        with patch.object(HTTPConnection, "connect", side_effect=garden.ssl.SSLError), \
                patch.object(garden, "save_receipt") as save, self.assertRaises(garden.ssl.SSLError):
            garden.post(self.args.repo, "submit", receipt=(path, "example"))
        save.assert_not_called()
        self.assertFalse(path.exists())
        self.assertEqual(self.server.ops, [])

    def test_interrupt_preserves_tls_state(self):
        sock = object()
        with patch.object(garden.socket.socket, "shutdown") as shutdown:
            garden.interrupt_read(sock)
        shutdown.assert_called_once_with(sock, garden.socket.SHUT_RDWR)

    def test_withdraw_rejects_wrong_repository_and_link(self):
        path = self.args.receipt_file
        garden.save_receipt(path, self.args.repo, "gdn_prcp_" + "A"*32)
        with self.assertRaisesRegex(garden.Rejected, "repository"):
            garden.withdraw(self.args.repo + "2", path)
        link = path.with_name("link")
        link.symlink_to(path)
        with self.assertRaisesRegex(garden.Rejected, "symlink"):
            garden.withdraw(self.args.repo, link)
        self.assertEqual(self.server.ops, [])

    def test_response_limits(self):
        with patch.object(garden.time, "time", return_value=220), self.assertRaisesRegex(
                garden.Rejected, "expired challenge"):
            garden.submit(self.args, DIFF, CHANGE)
        with patch.object(garden.time, "monotonic", side_effect=[0, 1, 31]), self.assertRaisesRegex(
                garden.Rejected, "deadline exceeded"):
            garden.post(self.args.repo, "challenge")
        self.server.oversize = True
        with self.assertRaisesRegex(garden.Rejected, "response exceeds"):
            garden.post(self.args.repo, "challenge")
        self.assertFalse(self.args.receipt_file.exists())


class Preflight(unittest.TestCase):
    def test_input_and_metadata_budget_before_rebuild(self):
        from test_pion_repro import manifest

        with tempfile.TemporaryDirectory() as tmp, patch.object(repro, "rebuild") as rebuild:
            repo = "https://example.org/demo/app"
            m = manifest()
            m["packages"][0]["source"] = dict(kind="git", url=repo, rev="1"*40, subdir="")
            source, diff = Path(tmp) / "manifest", Path(tmp) / "change.diff"
            source.write_bytes(garden.encode(m))
            diff.write_bytes(b"a" * (garden.MAX_PAYLOAD - 1))
            with contextlib.redirect_stdout(io.StringIO()) as output:
                rc = repro.main(["submit-patch", "--dry-run", "--manifest", str(source), "--mode", "l1",
                                 "--repo", repo, "--patch", str(diff), "--title", "Edit",
                                 "--name", "Lin", "--email", "lin@example.org"])
            self.assertEqual(rc, 1)
            self.assertEqual(json.loads(output.getvalue())["error"], "worst-case frame exceeds 1 MiB")
            rebuild.assert_not_called()

    def test_tls_uses_remaining_budget(self):
        conn = garden.HTTPSConnection("example.org")
        conn.deadline = 30
        with patch.object(HTTPConnection, "connect"), patch.object(garden.ssl, "create_default_context") as ctx, \
                patch.object(conn, "sock") as sock, patch.object(garden.time, "monotonic", side_effect=[2, 11]):
            conn.connect()
            self.assertEqual(conn.timeout, 28)
            sock.settimeout.assert_called_once_with(19)
            ctx.return_value.wrap_socket.assert_called_once_with(sock, server_hostname="example.org")
