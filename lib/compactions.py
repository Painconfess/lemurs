"""Read only the directly launched Codex thread's compaction metadata."""

import json
import os
from pathlib import Path
import re
import sys


def collect(thread, root):
    if not re.fullmatch(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", thread):
        return [], "unavailable", "missing or invalid thread ID"
    events = []
    matched = False
    try:
        candidates = list(root.rglob(f"*{thread}.jsonl"))
        if len(candidates) != 1:
            return [], "unavailable", "missing or ambiguous session file"
        damaged = False
        with candidates[0].open("rb") as source:
            for line in source:
                try:
                    record = json.loads(line)
                    if not isinstance(record, dict):
                        raise ValueError("not an object")
                except (ValueError, UnicodeError):
                    damaged = True
                    continue
                if record.get("type") == "session_meta":
                    payload = record.get("payload")
                    if not isinstance(payload, dict) or payload.get("id") != thread:
                        return [], "unavailable", "session metadata mismatch"
                    matched = True
                if record.get("type") == "compacted":
                    timestamp = record.get("timestamp")
                    if not isinstance(timestamp, str) or not re.fullmatch(r"[0-9T:.+Z-]+", timestamp):
                        timestamp = "unavailable"
                        damaged = True
                    events.append(f"{timestamp}; provider: codex; session: {thread}")
        if not matched:
            return [], "unavailable", "missing session metadata"
        return events, "partial" if damaged else "complete", "malformed records" if damaged else ""
    except (OSError, UnicodeError):
        if matched:
            return events, "partial", "unreadable session telemetry"
        return [], "unavailable", "unreadable session telemetry"


if __name__ == "__main__":
    root = Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex") / "sessions"
    events, coverage, reason = collect(sys.argv[1], root)
    for event in events:
        print(f"compaction\t{event}")
    print(f"coverage\t{coverage}")
    if reason:
        print(f"reason\t{reason}")
