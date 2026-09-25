"""Focused compaction decoder, session-file, and availability fixtures."""

import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


sys.dont_write_bytecode = True

PROJECT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("compactions", PROJECT / "lib/compactions.py")
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)
THREAD = "01234567-89ab-cdef-0123-456789abcdef"
META = {"type": "session_meta", "payload": {"id": THREAD}}
EVENT = {"type": "compacted", "timestamp": "2026-09-25T10:00:00.123Z",
         "payload": {"message": "PRIVATE SUMMARY"}}


with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary)
    sessions = root / "sessions"
    sessions.mkdir()
    path = sessions / f"rollout-{THREAD}.jsonl"

    def write(records):
        path.write_text("".join(json.dumps(record) + "\n" for record in records))

    assert helper.collect("../unsafe", sessions)[1] == "unavailable"
    assert helper.collect(THREAD, sessions)[1] == "unavailable"
    write([META])
    assert helper.collect(THREAD, sessions) == ([], "complete", "")
    write([META, EVENT, {"type": "event_msg", "payload": {"type": "context_compacted"}}, EVENT])
    (sessions / "unrelated.jsonl").write_text(json.dumps(EVENT) + "\n")
    events, coverage, reason = helper.collect(THREAD, sessions)
    assert len(events) == 2 and coverage == "complete" and not reason
    assert "2026-09-25T10:00:00.123Z" in events[0] and "PRIVATE" not in str(events)
    env = dict(os.environ, CODEX_HOME=str(root))
    result = subprocess.check_output(["python3", str(PROJECT / "lib/compactions.py"), THREAD], env=env, text=True)
    assert result.count("compaction\t") == 2 and "coverage\tcomplete" in result
    with path.open("a") as output:
        output.write('{broken\n[]\n')
    events, coverage, _ = helper.collect(THREAD, sessions)
    assert len(events) == 2 and coverage == "partial"
    with path.open("ab") as output:
        output.write(b"\xff\n")
    assert len(helper.collect(THREAD, sessions)[0]) == 2
    duplicate = sessions / f"duplicate-{THREAD}.jsonl"
    duplicate.write_bytes(path.read_bytes())
    assert helper.collect(THREAD, sessions)[1:] == ("unavailable", "missing or ambiguous session file")
    duplicate.unlink()
    write([{"type": "session_meta", "payload": {"id": "other"}}, EVENT])
    assert helper.collect(THREAD, sessions)[1] == "unavailable"
    write([EVENT])
    assert helper.collect(THREAD, sessions)[1] == "unavailable"
    write([META, dict(EVENT, timestamp=None)])
    assert helper.collect(THREAD, sessions)[1] == "partial"
    path.unlink()
    path.mkdir()  # Unreadable as a regular session file on every platform.
    assert helper.collect(THREAD, sessions)[1] == "unavailable"

    boundary = {"type": "system", "subtype": "compact_boundary", "session_id": "session-1",
                "uuid": "event-1", "compact_metadata": {"trigger": "auto", "pre_tokens": 100,
                "post_tokens": 25, "duration_ms": 42.5}, "summary": "PRIVATE SUMMARY"}
    fixtures = [boundary, boundary, dict(boundary, uuid="event-2"),
                dict(boundary, uuid="child-event", parent_tool_use_id="tool-1"),
                {"type": "assistant", "message": "text says compact_boundary context_compacted compacted"},
                dict(boundary, uuid="event-3", compact_metadata={"pre_tokens": -1,
                     "post_tokens": "99", "duration_ms": True}),
                dict(boundary, uuid="event-4", compact_metadata={"pre_tokens": 1.5,
                     "nested": {"post_tokens": 999}})]
    decoded = subprocess.check_output(["awk", "-f", str(PROJECT / "lib/jsonl-decode.awk")],
                                     input="\n".join(map(json.dumps, fixtures)), text=True)
    events = [line for line in decoded.splitlines() if line.startswith("compaction\t")]
    assert len(events) == 4, decoded
    assert "; pre_tokens: 100; post_tokens: 25; duration_ms: 42.5" in events[0]
    assert "T" in events[0].split(";", 1)[0] and "Z; provider:" in events[0]
    assert "tokens:" not in events[2] and "duration_ms:" not in events[2]
    assert "tokens:" not in events[3]
    assert "PRIVATE" not in decoded
    fallback = subprocess.check_output(["awk", "-v", "raw_fallback=1", "-f",
                                        str(PROJECT / "lib/jsonl-decode.awk")],
                                       input=json.dumps(boundary) + "\nLEMURS_REVIEW: approve\n", text=True)
    assert fallback == "LEMURS_REVIEW: approve\n", fallback
    assert "final\ttext says compact_boundary" in decoded
    completed = subprocess.check_output(["awk", "-f", str(PROJECT / "lib/jsonl-decode.awk")],
                                       input='{"type":"result","subtype":"success"}\n', text=True)
    assert "session_end\tresult" in completed

    # Exercise the actual shell accumulator with Python absent, without hiding
    # Python from the unrelated repository-integrity machinery in a full run.
    shell = (PROJECT / "bin/lemurs").read_text()
    functions = shell[shell.index("reset_compactions() {"):shell.index("normalize_autonomous_session() {")]
    decoded_path = root / "decoded"
    decoded_path.write_text("session\t" + THREAD + "\n")
    result = subprocess.check_output(["bash", "-uc", functions + '''
command() { if [ "$*" = '-v python3' ]; then return 1; else builtin command "$@"; fi; }
reset_compactions
SESSION_STATUS=success
write_compaction_report autonomous
collect_compactions codex "$1" Mort
[ "$SESSION_STATUS" = success ] || exit 1
write_compaction_report autonomous
COMPACTION_COUNT=2
COMPACTION_OBSERVED=1
COMPACTION_EVENTS='- known event'
write_compaction_report autonomous
write_compaction_report interactive
reset_compactions
write_compaction_report autonomous
''', "fixture", str(decoded_path)], text=True)
    assert "Python 3 unavailable" in result
    assert "Context compactions observed: `unavailable`" in result
    assert "Context compactions observed: `2`" in result
    assert "Compaction telemetry coverage: `partial`" in result
    assert result.count("Compaction telemetry coverage: `not run`") == 2
    assert "interactive session" in result

print("compaction helper and decoder fixtures passed")
