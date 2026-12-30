#!/usr/bin/env python3
"""Read-only bulk history counts for the built-in storage drivers.

One schema inspection and one grouped count query per SQLite store, or one
stable scan per JSONL log. Missing stores are empty; unreadable, locked,
damaged or unsupported stores are unknown. No initialization or migration.
"""
import json
import os
from pathlib import Path
import stat
import sys


def no_duplicates(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON key")
        result[key] = value
    return result


def sqlite_counts(path):
    import sqlite3

    try:
        info = path.stat()
    except FileNotFoundError:
        return {}
    if not stat.S_ISREG(info.st_mode):
        raise ValueError("store is not a regular file")
    # A preview may be unknown; it must not queue behind a writer. This also
    # keeps many individually locked per-team stores from accumulating waits.
    connection = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=0)
    try:
        tables = {row[0] for row in connection.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('events','messages')")}
        parts = []
        if "events" in tables:
            parts.append("SELECT team FROM events WHERE type='message_sent'")
        if "messages" in tables:
            legacy = "SELECT team FROM messages"
            if "events" in tables:
                legacy += " WHERE NOT EXISTS (SELECT 1 FROM events e WHERE e.legacy_id=messages.id)"
            parts.append(legacy)
        if not parts:
            raise ValueError("history schema is unavailable")
        return dict(connection.execute(
            "SELECT team,COUNT(*) FROM (" + " UNION ALL ".join(parts) + ") GROUP BY team"))
    finally:
        connection.close()


def jsonl_counts(path):
    lock = Path(str(path) + ".lock")
    if lock.exists():
        raise ValueError("log is locked")
    try:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NONBLOCK", 0))
    except FileNotFoundError:
        return {}
    source = os.fdopen(fd, "rb")
    counts = {}

    def add(event):
        if not isinstance(event, dict):
            raise ValueError("invalid event")
        if event.get("type") == "message_sent":
            team = event.get("team")
            if not isinstance(team, str):
                raise ValueError("invalid message team")
            counts[team] = counts.get(team, 0) + 1

    with source:
        before = os.fstat(source.fileno())
        if not stat.S_ISREG(before.st_mode):
            raise ValueError("log is not a regular file")
        for line in source:
            if not line.endswith(b"\n"):
                raise ValueError("incomplete log record")
            if not line.strip():
                continue
            event = json.loads(line.decode("utf-8"), object_pairs_hook=no_duplicates)
            if not isinstance(event, dict):
                raise ValueError("invalid log record")
            if event.get("type") == "sync_pull_commit":
                messages = event.get("messages")
                if not isinstance(messages, list):
                    raise ValueError("invalid pull commit")
                for message in messages:
                    if not isinstance(message, dict):
                        raise ValueError("invalid pull outcome")
                    if message.get("status") == "imported":
                        add(message.get("local_event"))
            else:
                add(event)
        after = os.fstat(source.fileno())
    current = path.stat()
    signature = lambda stat: (stat.st_dev, stat.st_ino, stat.st_size, stat.st_mtime_ns)
    if lock.exists() or signature(before) != signature(after) or signature(after) != signature(current):
        raise ValueError("log changed during count")
    return counts


def count_teams(driver, root, requests):
    result = {}
    stores = {}
    filename = "messages.db" if driver == "sqlite" else "events.jsonl"
    for request in requests:
        name = request["name"]
        result[name] = None
        partition = request.get("partition", "shared")
        if partition == "shared":
            path = root / filename
        elif partition == "per-team" and name not in ("", ".", "..") and not any(c in name for c in "/\\\0"):
            path = root / "teams" / name / filename
        else:
            continue  # An external partition needs its own count implementation.
        try:
            path = path.resolve()
        except OSError:
            continue
        stores.setdefault(path, []).append(name)
    for path, names in stores.items():
        try:
            counts = sqlite_counts(path) if driver == "sqlite" else jsonl_counts(path)
        except Exception:
            continue  # Failure never means zero messages.
        for name in names:
            result[name] = counts.get(name, 0)
    return result


if __name__ == "__main__":
    driver, root = sys.argv[1:]
    if driver not in ("sqlite", "jsonl"):
        raise SystemExit(1)
    requests = json.load(sys.stdin)
    print(json.dumps(count_teams(driver, Path(root), requests)))
