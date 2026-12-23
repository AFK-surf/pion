"""Garden anonymous public patches v4. Only the server knows the token MAC keys."""

import base64
from hashlib import sha256, shake_256
from http.client import HTTPConnection
import json
import os
import re
import secrets
import socket
import ssl
import struct
from threading import Timer
import time

LIMIT = 1 << 20
ALGORITHM = "shake256-drsample-2pass-v4"
K, C = 32, 4
BLOCK = 1024
# Reserve four openings per audited step plus genesis, before learning
# the challenge depth or which indices are shared by multiple steps.
MAX_PROOF_BYTES = 10 + (1 + 4 * K * C) * (4 + BLOCK + 32 * 19)
MAX_PAYLOAD = LIMIT - MAX_PROOF_BYTES


class Rejected(ValueError):
    """Safe to display. Never include caller or server strings."""


def check(ok, reason):
    if not ok:
        raise Rejected(reason)


def encode(obj):
    return json.dumps(obj, separators=(",", ":"), ensure_ascii=False).encode()


def validate_text(data):
    check(b"\0" not in data, "NUL in text")
    try:
        return data.decode()
    except UnicodeDecodeError as exc:
        raise Rejected("public text must be UTF-8") from exc


def public_text(data):
    text = validate_text(data)
    check(not re.search(
        r"://[^/\s]+@|-----BEGIN [^\n]*PRIVATE KEY"
        r"|\b(?:gh[pousr]_|github_pat_|gdn_prcp_|sk-[A-Za-z0-9_-]{16,}|(?:AKIA|ASIA)[A-Z0-9]{16}|xox[baprs]-)"
        r"|(?i:\bauthorization\s*:\s*bearer\s+(?!\$)[A-Za-z0-9._~+/=-]{20,})"
        r"|/(?:home|Users|private/var|var/folders)/[^\s/\"'`:;,)]+"
        r"|/mnt/[a-z]/Users/[^\s/\"'`:;,)]+"
        r"|~/[^\s\"'`:;,)]+"
        r"|(?<![\w%])[A-Za-z]:[\\/](?:Users|ProgramData|Temp)[\\/][^\s\"'`:;,)]+",
        text), "possible private data in public text")


def endpoint(repo):
    check(re.fullmatch(r"https://[A-Za-z0-9.-]+(?::[0-9]+)?/[\w.-]+/[\w.-]+", repo, re.ASCII),
          "invalid HTTPS repository")
    host, tenant, name = repo[8:].split("/")
    name = name.removesuffix(".git")
    check(tenant not in (".", "..") and name not in ("", ".", ".."), "invalid repository")
    return host, f"/api/v1/public/{tenant}/repos/{name}/patches/"


class HTTPSConnection(HTTPConnection):
    default_port = 443

    def connect(self):
        context = ssl.create_default_context()
        self.timeout = self.deadline - time.monotonic()
        check(self.timeout > 0, "connection deadline exceeded")
        super().connect()
        remaining = self.deadline - time.monotonic()
        check(remaining > 0, "TLS deadline exceeded")
        self.sock.settimeout(remaining)
        self.sock = context.wrap_socket(self.sock, server_hostname=self.host)


def interrupt_read(sock):
    try:
        # Interrupt I/O without clearing the TLS state of an SSLSocket.
        socket.socket.shutdown(sock, socket.SHUT_RDWR)
    except OSError:
        pass  # Already closed.


def post(repo, action, body=b"{}", header=None, timeout=30, receipt=None):
    host, path = endpoint(repo)
    deadline = time.monotonic() + timeout
    conn = HTTPSConnection(host, timeout=timeout)
    conn.deadline = deadline
    headers = {"Content-Type": "application/octet-stream" if action == "submit" else "application/json"}
    if header:
        headers.update(header)
    timer = None
    try:
        # TCP and TLS use the remaining budget. System DNS may outlast
        # the socket timeout, so check the deadline again after connect.
        conn.connect()
        remaining = deadline - time.monotonic()
        check(remaining > 0, action + " deadline exceeded")
        # A socket timeout alone restarts on each byte. Bound headers and
        # body together, including chunk framing and Connection: close.
        timer = Timer(remaining, interrupt_read, (conn.sock,))
        timer.start()
        if receipt is not None:
            receipt_path, token = receipt
            save_receipt(receipt_path, repo, token)
            if time.monotonic() >= deadline:
                receipt_path.unlink()
                raise Rejected("expired ticket")
        # Once request starts, retain the receipt even if the response is lost.
        conn.request("POST", path + action, body, headers)
        with conn.getresponse() as response:
            check(response.status == (201 if action == "submit" else 200),
                  f"{action} HTTP {response.status}")
            data = response.read(LIMIT + 1)
        check(time.monotonic() < deadline, action + " deadline exceeded")
        check(len(data) <= LIMIT, "response exceeds 1 MiB")
        obj = json.loads(data)
        check(isinstance(obj, dict), "invalid response")
        return obj
    finally:
        if timer:
            timer.cancel()
        conn.close()


def token_payload(token, size):
    parts = token.split(".")
    check(len(parts) == 2, "invalid token")
    payload, mac = [base64.urlsafe_b64decode(s + "===") for s in parts]
    check(len(payload) == size and len(mac) == 32 and payload[0] == 4 and
          all(base64.urlsafe_b64encode(raw).rstrip(b"=").decode() == part
              for raw, part in zip((payload, mac), parts)), "invalid v4 token")
    return payload


def u32(i):
    return struct.pack(">I", i)


def parents(prev, i, n):
    bucket, a, b = struct.unpack_from(">HII", prev)
    span = 1 << (bucket % (i.bit_length() + 1))
    half = n // 2
    return i - 1 - (a % span) % i, b % i if i < half else i - half + b % half


def xor(a, b):
    return (int.from_bytes(a, "big") ^ int.from_bytes(b, "big")).to_bytes(BLOCK, "big")


def dag(challenge_hash, patch_hash, meta_hash, exp):
    seed = sha256(b"garden:patch-pow:seed:v4:" + challenge_hash + patch_hash + meta_hash).digest()
    prefix = b"garden:patch-pow:blk:v4:" + seed
    blocks = [shake_256(prefix + u32(0)).digest(BLOCK)]
    n = 1 << exp
    for i in range(1, n):
        prev = blocks[-1]
        a, b = parents(prev, i, n)
        left, right = blocks[a], blocks[b]
        x = xor(xor(prev, left[13:] + left[:13]), right[37:] + right[:37])
        blocks.append(xor(x, shake_256(prefix + u32(i) + x).digest(BLOCK)))
    level = [sha256(b"\0" + u32(i) + block).digest() for i, block in enumerate(blocks)]
    levels = [level]
    while len(level) > 1:
        level = [sha256(b"\1" + level[i] + level[i+1]).digest() for i in range(0, len(level), 2)]
        levels.append(level)
    return blocks, levels


def window(audit, j, n):
    low = max(1, j * n // K)
    width = (j + 1) * n // K - low - C + 1
    limit = (1 << 32) // width * width
    for counter in range(1025):  # v4 audit counters range from 0 through 1024.
        h = sha256(b"garden:patch-pow:audit:v4:" + audit + u32(j) + u32(counter))
        for word in struct.unpack(">8I", h.digest()):
            if word < limit:
                start = low + word % width
                return range(start, start + C)
    raise Rejected("audit sample exhausted")


def proof(meta, patch, blocks, levels, audit):
    needed = {0}
    for j in range(K):
        for i in window(audit, j, len(blocks)):
            needed.update((i, i-1, *parents(blocks[i-1], i, len(blocks))))
    header = u32(len(meta)) + meta + u32(len(patch)) + patch + struct.pack(">H", len(needed))
    size = 4 + BLOCK + 32 * (len(levels) - 1)
    check(len(header) + size * len(needed) <= LIMIT, "frame exceeds 1 MiB")
    frame = bytearray(header)
    for i in sorted(needed):
        frame.extend(u32(i) + blocks[i])
        for level in levels[:-1]:
            frame.extend(level[i ^ 1])
            i >>= 1
    # Walk the serialized paths back to the committed root before any upload.
    pos = len(header)
    for expected in sorted(needed):
        i, = struct.unpack_from(">I", frame, pos)
        check(i == expected, "invalid proof index")
        h = sha256(b"\0" + frame[pos:pos + 4 + BLOCK]).digest()
        pos += 4 + BLOCK
        for _ in levels[:-1]:
            sibling = frame[pos:pos+32]
            h = sha256(b"\1" + (sibling + h if i & 1 else h + sibling)).digest()
            pos += 32
            i >>= 1
        check(h == levels[-1][0], "invalid proof path")
    check(pos == len(frame), "invalid frame length")
    return bytes(frame)


def result(obj, status):
    number = obj["number"]
    check(type(number) is int and number > 0 and obj["status"] == status, "unexpected patch state")
    return dict(number=number, status=status)


def withdraw(repo, path):
    check(not path.is_symlink(), "receipt is a symlink")
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "rb") as f:
        data = f.read(LIMIT + 1)
        check(len(data) <= LIMIT, "oversized receipt")
        saved = json.loads(data)
    token = saved["receipt"]
    check(saved["repo"] == repo and re.fullmatch(r"gdn_prcp_[\w-]{32}", token, re.ASCII),
          "invalid receipt or repository")
    return result(post(repo, "withdraw", header={"X-Garden-Receipt": token}), "withdrawn")


def save_receipt(path, repo, receipt):
    data = encode(dict(repo=repo, receipt=receipt))
    try:
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    except FileExistsError:
        raise Rejected("--receipt-file already exists") from None
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
    except BaseException:
        path.unlink(missing_ok=True)
        raise


def metadata(args, patch, change, receipt_hash):
    for value in (args.title, args.name, args.email):
        check(value.strip() and not re.search(r"[\x00-\x1f<>]", value), "invalid public identity or title")
        public_text(value.encode())
    check(not re.search(r"\s", args.email), "invalid public email")
    validate_text(patch)
    meta = encode(dict(title=args.title, base_oid=change["base_oid"], author_name=args.name,
                       author_email=args.email, receipt_sha256=receipt_hash, description=encode(change).decode()))
    check(len(meta) + len(patch) <= MAX_PAYLOAD, "worst-case frame exceeds 1 MiB")
    return meta


def submit(args, patch, change):
    repo = args.repo
    endpoint(repo)
    receipt = "gdn_prcp_" + secrets.token_urlsafe(24)
    receipt_hash = sha256(receipt.encode()).hexdigest()
    meta = metadata(args, patch, change, receipt_hash)
    # Only the canonical diff leaves the checkout. Context and removals
    # already matched the base tree, and file headers are not additions.
    for line in patch.split(b"\n"):
        if line.startswith(b"+") and not line.startswith(b"+++ "):
            public_text(line[1:])
    size = len(meta) + len(patch)
    if args.dry_run:
        # No network or receipt file. Exercise the minimum v4 work factor.
        exp = 16
        raw = b"\4" + bytes(80) + bytes([exp, K, C])
    else:
        ch = post(repo, "challenge")
        raw = token_payload(ch["challenge"], 84)
        exp = ch["mem_exp"]
        check(type(exp) is int and 16 <= exp <= 19 and ch["algorithm"] == ALGORITHM
              and (ch["block_bytes"], ch["audit_k"], ch["window_c"]) == (BLOCK, K, C)
              and raw[-3:] == bytes([exp, K, C]), "unsupported challenge")
        check(type(ch["max_patch_bytes"]) is int and size <= ch["max_patch_bytes"],
              "challenge budget exceeded")
        expiry = int.from_bytes(raw[73:81], "big")
        check(expiry == ch["expires_at"] and time.time() < expiry, "expired challenge")
    hashes = [sha256(data).digest() for data in (raw, patch, meta)]
    blocks, levels = dag(*hashes, exp)
    root = levels[-1][0]
    if args.dry_run:
        audit = bytes(32)
    else:
        body = encode(dict(challenge=ch["challenge"], patch_sha256=hashes[1].hex(),
                           meta_sha256=hashes[2].hex(), merkle_root=root.hex()))
        remaining = expiry - time.time()
        check(remaining > 0, "challenge expired during proof")
        ticket = post(repo, "commit", body, timeout=min(30, remaining))
        audit = bytes.fromhex(ticket["audit_seed"])
        payload = token_payload(ticket["upload_ticket"], 228)
        deadline = int.from_bytes(payload[-8:], "big")
        check(len(audit) == 32 and 0 < ticket["expires_in"] <= 60 and deadline <= expiry
              and payload[:-8] == raw[:49] + hashes[0] + raw[73:81] + hashes[1] + hashes[2]
              + root + audit + raw[-3:], "ticket does not match commitment")
        check(time.time() < deadline, "expired ticket")
    frame = proof(meta, patch, blocks, levels, audit)
    report = dict(frame_bytes=len(frame), frame_sha256=sha256(frame).hexdigest(),
                  merkle_root=root.hex(), meta_sha256=hashes[2].hex())
    if args.dry_run:
        return dict(report, status="dry_run")
    remaining = deadline - time.time()
    check(remaining > 0, "expired ticket")
    response = post(repo, "submit", frame, {"X-Garden-Upload-Ticket": ticket["upload_ticket"]},
                    timeout=min(remaining, ticket["expires_in"]), receipt=(args.receipt_file, receipt))
    check(response["base_oid"] == change["base_oid"] and
          response["result_tree_oid"] == change["result_tree_oid"], "server tree or base differs")
    return dict(report, receipt_sha256=receipt_hash, **result(response, "pending"))
