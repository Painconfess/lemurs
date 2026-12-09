#!/usr/bin/env python3
"""Append-only per-delivery event log: .lemurs/plans/PLAN/events.jsonl."""
from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path
import re
import sys

from coordination import Invalid, require, safe

NAME = r"[A-Za-z0-9][A-Za-z0-9._-]*"
KEY = re.compile(r"([a-z][a-z0-9_]*)(\[\]|:)?=(.*)", re.S)


def log_path(root, plan):
    """Corrections and feedback plans share their delivery parent's log."""
    require(re.fullmatch(NAME, plan), "invalid plan name")
    directory = safe(root, f".lemurs/plans/{plan}")
    require(directory.is_dir(), f"plan not found: {plan}")
    link = safe(root, directory / "delivery-link.json")
    if link.exists():
        parent = json.loads(link.read_text(encoding="utf-8")).get("parent")
        require(isinstance(parent, str) and re.fullmatch(NAME, parent), "invalid parent delivery")
        directory = safe(root, f".lemurs/plans/{parent}")
    return safe(root, directory / "events.jsonl")


def events(data):
    """Complete, parseable lines only; a torn final line is ignored."""
    lines = data.split(b"\n")
    for line in lines[:-1]:
        try:
            value = json.loads(line)
        except ValueError:
            continue
        if isinstance(value, dict) and type(value.get("seq")) is int:
            yield line, value


def fields(items):
    data = {}
    for item in items:
        found = KEY.fullmatch(item)
        require(found, f"invalid event field: {item}")
        key, kind, value = found.groups()
        if kind == "[]":
            require(isinstance(data.setdefault(key, []), list), f"mixed event field: {key}")
            data[key].append(value)
        elif kind == ":":
            try:
                data[key] = json.loads(value)
            except ValueError:
                data[key] = value
        else:
            data[key] = value
    return data


def append(root, plan, kind, items):
    require(re.fullmatch(r"[a-z][a-z_]*", kind), f"invalid event type: {kind}")
    data = fields(items)
    path = log_path(root, plan)
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o644)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        # ponytail: rereads the whole log per append; read only the tail if logs reach many megabytes.
        size = os.fstat(fd).st_size
        current = os.pread(fd, size, 0)
        seq = max((value["seq"] for _, value in events(current)), default=0) + 1
        event = {"seq": seq, "at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                 "run": os.environ.get("LEMURS_RUN_ID") or None, "plan": plan, "type": kind, "data": data}
        line = (b"\n" if current and not current.endswith(b"\n") else b"") + \
            json.dumps(event, ensure_ascii=False, separators=(",", ":")).encode() + b"\n"
        require(os.write(fd, line) == len(line), f"short write: {path}")
    finally:
        os.close(fd)


def read(root, plan, since):
    require(re.fullmatch(r"0|[1-9][0-9]*", since), f"invalid --since value: {since}")
    path = log_path(root, plan)
    if not path.exists():
        return
    data = path.read_bytes()  # No lock: a concurrent append is at worst a torn last line.
    out = sys.stdout.buffer
    for line, value in events(data):
        if value["seq"] > int(since):
            out.write(line + b"\n")


def main():
    root, command, plan, *args = sys.argv[1:]
    root = Path(root).resolve()
    if command == "append":
        require(args, "missing event type")
        append(root, plan, args[0], args[1:])
    elif command == "read":
        require(len(args) == 1, "read requires SINCE")
        read(root, plan, args[0])
    else:
        raise Invalid(f"unknown events operation: {command}")


if __name__ == "__main__":
    try:
        main()
    except (Invalid, OSError, ValueError) as error:
        print(f"lemurs: events: {error}", file=sys.stderr)
        sys.exit(1)
