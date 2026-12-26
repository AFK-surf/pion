"""SQLite peer for the Pion parent's byte-range lock test."""

import sqlite3
import sys
from contextlib import closing


def expect_command(command):
    received = sys.stdin.readline().strip()
    if received != command:
        raise SystemExit(f"expected command {command!r}, received {received!r}")


def expect_busy(db, sql):
    try:
        db.execute(sql).fetchall()
    except sqlite3.OperationalError as error:
        code = getattr(error, "sqlite_errorcode", None)
        # Python before 3.11 exposes SQLite's error text only.
        busy = "locked" in str(error).lower() if code is None else code == sqlite3.SQLITE_BUSY
        if not busy:
            raise SystemExit(f"{sql}: expected SQLITE_BUSY, got {error}")
    else:
        raise SystemExit(f"{sql} succeeded while Pion held the pending byte")


with closing(sqlite3.connect(sys.argv[1], timeout=0, isolation_level=None)) as db:
    if db.execute("PRAGMA journal_mode=DELETE").fetchone() != ("delete",):
        raise SystemExit("expected DELETE journal mode")
    db.execute("CREATE TABLE messages (value INTEGER)")
    print("ready", flush=True)

    expect_command("try")
    # RESERVED also blocks a new writer, so a read distinguishes PENDING.
    expect_busy(db, "SELECT count(*) FROM messages")
    print("SELECT SQLITE_BUSY", flush=True)
    expect_busy(db, "BEGIN IMMEDIATE")
    print("BEGIN IMMEDIATE SQLITE_BUSY", flush=True)

    expect_command("retry")
    db.execute("BEGIN IMMEDIATE")
    db.execute("INSERT INTO messages VALUES (42)")
    db.execute("COMMIT")
    if db.execute("SELECT value FROM messages").fetchall() != [(42,)]:
        raise SystemExit("committed row is missing")

    db.execute("BEGIN IMMEDIATE")
    print("committed; reserved", flush=True)
    expect_command("release")
    db.execute("COMMIT")
