"""Validate `pr --json` / `list-plans --json` against docs/schemas and cross-check prose status.

Usage: status_json.py SCHEMA JSON_FILE [PROSE_FILE [DECISION]]
       status_json.py SCHEMA --listing JSON_FILE
       status_json.py SCHEMA --record JSON_FILE [DEF]
"""
import json
import sys

TYPES = {"object": dict, "array": list, "string": str, "boolean": bool, "null": type(None)}


def check(value, schema, root, path="$"):
    """Draft 2020-12 subset: $ref (local), type, enum, required, properties, additionalProperties false, items."""
    if "$ref" in schema:
        target = root
        for part in schema["$ref"].removeprefix("#/").split("/"):
            target = target[part]
        return check(value, target, root, path)
    kinds = schema.get("type")
    if kinds is not None:
        kinds = [kinds] if isinstance(kinds, str) else kinds
        integer = isinstance(value, int) and not isinstance(value, bool)
        assert any(integer if kind == "integer" else isinstance(value, TYPES[kind]) and
                   not (kind != "boolean" and isinstance(value, bool)) for kind in kinds), f"{path}: {value!r} is not {kinds}"
    if "enum" in schema:
        assert value in schema["enum"], f"{path}: {value!r} not in {schema['enum']}"
    if isinstance(value, dict):
        for key in schema.get("required", []):
            assert key in value, f"{path}: missing {key}"
        properties = schema.get("properties", {})
        if schema.get("additionalProperties") is False:
            extra = set(value) - set(properties)
            assert not extra, f"{path}: unexpected {sorted(extra)}"
        for key, item in value.items():
            if key in properties:
                check(item, properties[key], root, f"{path}.{key}")
    if isinstance(value, list) and "items" in schema:
        for index, item in enumerate(value):
            check(item, schema["items"], root, f"{path}[{index}]")


def main():
    schema = json.load(open(sys.argv[1]))
    if sys.argv[2] == "--listing":
        check(json.load(open(sys.argv[3])), schema["$defs"]["listing"], schema)
        return
    record_only = sys.argv[2] == "--record"
    text = open(sys.argv[3 if record_only else 2]).read()
    assert text.count("\n") == 1 and text.endswith("\n"), "stdout must be exactly one JSON line"
    record = json.loads(text)
    target = schema["$defs"][sys.argv[4]] if record_only and len(sys.argv) > 4 else schema
    check(record, target, schema)
    assert list(record) == target["required"], ("record keys drifted from schema", list(record))
    if record_only:
        return
    prose = open(sys.argv[3]).read() if len(sys.argv) > 3 and sys.argv[3] else ""
    if prose:
        lines = dict(line.split(": ", 1) for line in prose.splitlines()
                     if line.split(": ", 1)[0] in ("Stage", "Task", "Next", "PR", "Blocker"))
        assert lines["Stage"] == record["stage"], (lines["Stage"], record["stage"])
        assert lines["Next"] == record["next_action"]["text"], (lines["Next"], record["next_action"])
        task = record["task"]
        assert lines["Task"] == (f"{task['id']} {task['title']}" if task else "none"), (lines["Task"], task)
        assert lines["PR"] == ((record["pr"] or {}).get("url") or "not created"), (lines["PR"], record["pr"])
        if record["recorded_blocker"]:
            assert lines["Blocker"] == record["recorded_blocker"], (lines["Blocker"], record["recorded_blocker"])
        if task and task["state"] == "blocked":
            assert record["blocker"] and record["blocker"]["task"] == task["id"], record["blocker"]
    if len(sys.argv) > 4 and sys.argv[4]:
        blocker = record["blocker"]
        assert blocker and blocker["kind"] == "escalation" and blocker["decision"] == sys.argv[4], (blocker, sys.argv[4])
    print(f"{record['stage']} {record['next_action']['token']}")


if __name__ == "__main__":
    main()
