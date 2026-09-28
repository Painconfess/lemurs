"""Durable schema-4 review and delivery operations; provider execution stays in Bash."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import uuid

from coordination import Invalid, atomic, canonical, read, require, safe

FORMAT = 1
REVIEWERS = ["julien", "clover"]


def run(root, *args, **kwargs):
    result = subprocess.run(args, cwd=root, capture_output=True, **kwargs)
    require(result.returncode == 0, f"{args[0]} failed: {result.stderr.decode(errors='replace').strip()}")
    return result.stdout


def git(root, *args):
    return run(root, "git", *args).decode().strip()


def digest(data):
    return hashlib.sha256(data).hexdigest()


def load(root, path):
    value = json.loads(read(root, path))
    require(isinstance(value, dict) and value.get("format") == FORMAT,
            "unsupported delivery format; use a compatible beta (no state was migrated)")
    return value


def save(root, path, value):
    atomic(root, path, (canonical(value) + "\n").encode())


def snapshot(root, plan, evidence):
    """Read-only content identity, independent of task status and commit boundaries."""
    paths = set(run(root, "git", "ls-files", "-z", "--cached", "--others", "--exclude-standard").split(b"\0"))
    contents = []
    for raw in sorted(paths - {b""}):
        path = root / os.fsdecode(raw)
        if path.is_symlink():
            content, mode = os.fsencode(os.readlink(path)), "link"
        elif path.is_file():
            content, mode = path.read_bytes(), "executable" if path.stat().st_mode & 0o111 else "file"
        else:
            require(not path.exists(), f"unsupported source entry: {path}")
            continue
        contents.append([os.fsdecode(raw), mode, digest(content)])
    text = read(root, plan / "plan.md").decode()
    text = re.sub(r"^(status|updated):.*$", "", text, flags=re.M)
    text = re.sub(r"^(### T\d{3}) \[(pending|review|done|blocked)\]", r"\1", text, flags=re.M)
    guidance = [(name, digest(read(root, f".lemurs/{name}")))
                for name in ("instructions.md", "knowledge.md")]
    return digest(canonical([contents, text, guidance, evidence]).encode())


def approval_begin(root, plan, kind, target, evidence):
    path = plan / "approval.json"
    current = {"format": FORMAT, "plan": plan.name, "snapshot": snapshot(root, plan, evidence),
               "kind": kind, "target": target, "required": REVIEWERS, "reports": {}}
    if safe(root, path).exists():
        previous = load(root, path)
        if all(previous.get(key) == current[key] for key in ("plan", "snapshot", "kind", "target", "required")):
            current = previous
        else:
            atomic(root, plan / "history" / "approvals" / f"{uuid.uuid4().hex}.json",
                   (canonical(previous) + "\n").encode(), immutable=True)
    save(root, path, current)
    return current["snapshot"]


def report_fields(root, report):
    text = read(root, report).decode()
    fields = []
    for section in ("Outcome", "Feedback", "Evidence", "User Decision"):
        found = re.search(rf"^## {section}\n\s*\n([^\n]+)", text, re.M)
        require(found, f"missing review field: {section}")
        fields.append(found[1])
    return fields


def approval_record(root, plan, reviewer, report, expected, evidence):
    value = load(root, plan / "approval.json")
    require(reviewer in value["required"] == REVIEWERS, "unexpected reviewer set")
    require(value["snapshot"] == expected == snapshot(root, plan, evidence),
            "reviewed content or guidance changed; fresh approvals required")
    fields = report_fields(root, report)
    text = read(root, report).decode()
    require(text.startswith(f"# {reviewer.title()} {value['kind']} review\n"), "review identity mismatch")
    require(f"- Plan: `{plan.name}`" in text, "review plan mismatch")
    require(f"- Target: `{value['target']}`" in text, "review target mismatch")
    value["reports"][reviewer] = {"path": str(report), "hash": digest(text.encode()), "outcome": fields[0]}
    save(root, plan / "approval.json", value)


def approval_report(root, plan, reviewer):
    value = load(root, plan / "approval.json")
    require(value["required"] == REVIEWERS, "reviewer set changed")
    report = value["reports"].get(reviewer)
    if report and report["outcome"] == "approve":
        require(digest(read(root, report["path"])) == report["hash"], "retained review was modified")
        return report["path"]
    return ""


def approval_check(root, plan, evidence):
    value = load(root, plan / "approval.json")
    require(value["snapshot"] == snapshot(root, plan, evidence), "approval snapshot changed")
    require(value["required"] == REVIEWERS and all(approval_report(root, plan, r) for r in REVIEWERS),
            "complete approval set required")
    return value["snapshot"]


def approval_seal(root, plan, evidence):
    approval_check(root, plan, evidence)
    data = read(root, plan / "approval.json")
    path = plan / "history" / "approvals" / f"{digest(data)}.json"
    atomic(root, path, data, immutable=True)
    return str(path)


def validate_set_report(root, text, target):
    match = re.search(r"^- Approval set: `([^`]+)`$", text, re.M)
    require(match, "schema-4 completion requires complete approval evidence")
    value = load(root, match[1])
    require(safe(root, match[1]).parent == root / f".lemurs/plans/{value['plan']}/history/approvals", "approval is outside plan history")
    require(f"- Plan: `{value['plan']}`" in text, "approval plan mismatch")
    require(value["required"] == REVIEWERS and value["target"] == target and value["kind"] == "task",
            "approval identity mismatch")
    require(f"- Reviewed snapshot: `{value['snapshot']}`" in text, "approval snapshot mismatch")
    paths = [match[1]]
    for reviewer in REVIEWERS:
        report = value["reports"][reviewer]
        require(report["outcome"] == "approve" and digest(read(root, report["path"])) == report["hash"],
                "reviewer approval missing or modified")
        require(read(root, report["path"]).decode().startswith(f"# {reviewer.title()} task review\n"),
                "reviewer identity mismatch")
        paths.append(report["path"])
    return paths


def main():
    root = Path(sys.argv[1]).resolve()
    command, name, *args = sys.argv[2:]
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", name), "invalid plan name")
    plan = safe(root, f".lemurs/plans/{name}")
    if command == "snapshot":
        print(snapshot(root, plan, args[0]))
    elif command == "approval-begin":
        print(approval_begin(root, plan, *args))
    elif command == "approval-record":
        approval_record(root, plan, *args)
    elif command == "approval-report":
        print(approval_report(root, plan, *args))
    elif command == "approval-seal":
        print(approval_seal(root, plan, *args))
    elif command == "approval-check":
        print(approval_check(root, plan, *args))
    else:
        raise Invalid(f"unknown delivery operation: {command}")


if __name__ == "__main__":
    try:
        main()
    except (Invalid, OSError, ValueError, KeyError) as error:
        print(f"lemurs: delivery: {error}", file=sys.stderr)
        sys.exit(1)
