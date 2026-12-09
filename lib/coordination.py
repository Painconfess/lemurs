#!/usr/bin/env python3
"""Same-machine coordination. No provider calls, background service, or remote writes on send."""

import argparse
import base64
import contextlib
from functools import lru_cache
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import sys
import tempfile
import time
import urllib.parse
import uuid
from datetime import datetime, timezone


class Invalid(Exception):
    pass


class Superseded(Invalid):
    pass


class Pending(Invalid):
    pass


class Usage(Invalid):
    """Invalid command-line usage; exits 64."""


class Parser(argparse.ArgumentParser):
    def error(self, message):
        self.print_usage(sys.stderr)
        self.exit(64, f"{self.prog}: error: {message}\n")


NAME = r"[a-z0-9]+(?:-[a-z0-9]+)*"
PLAN_NAME = r"[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?"
IDENTITY = r"[0-9a-f]{32}"
MESSAGE_ID = r"[0-9a-f]{64}"
HANDOFF = NAME + r"@[1-9][0-9]*"
ADDRESS = rf"({NAME})/({IDENTITY})/({PLAN_NAME})/(maurice|mort|julien|clover|all)"
REQUIREMENT = rf"({NAME})/({IDENTITY})/({PLAN_NAME})/({HANDOFF}) (spec|reviewed)"
TASK = re.compile(r"^### (T[0-9]{3}) \[(pending|review|done|blocked)\] .+$", re.M)
ROLES = ("maurice", "mort", "julien", "clover", "all")
FIELDS = ("Recipient", "Contract", "Prerequisites", "Pitfalls", "Environment", "Verification limits", "Evidence")
LIMIT = 4 * 1024 * 1024


def require(condition, message):
    if not condition:
        raise Invalid(message)


def usage(condition, message):
    if not condition:
        raise Usage(message)


def match(pattern, value):
    return isinstance(value, str) and re.fullmatch(pattern, value)


def canonical(value):
    return json.dumps(value, sort_keys=True, ensure_ascii=True, separators=(",", ":"))


def digest(data):
    return hashlib.sha256(data).hexdigest()


def safe(root, path):
    """Reject traversal and symlinks, including ancestors of a not-yet-created file."""
    path = Path(path)
    if not path.is_absolute():
        path = root / path
    require(".." not in path.parts, f"unsafe path: {path}")
    try:
        parts = path.relative_to(root).parts
    except ValueError:
        raise Invalid(f"path is outside project: {path}")
    current = root
    for part in parts:
        current /= part
        require(not current.is_symlink(), f"symbolic links are not coordination storage: {current}")
    return path


def read(root, path, *, limit=LIMIT):
    path = safe(root, path)
    require(path.is_file(), f"missing source: {path}")
    require(limit is None or path.stat().st_size <= limit, f"source exceeds {limit} bytes: {path}")
    return path.read_bytes()


def atomic(root, path, data, immutable=False, *, limit=LIMIT):
    path = safe(root, path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=".publish-", dir=str(path.parent))
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temporary, 0o444 if immutable else 0o600)
        if immutable:
            try:
                os.link(temporary, path)
            except FileExistsError:
                require(read(root, path, limit=limit) == data, f"immutable record collision: {path}")
        else:
            os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


@contextlib.contextmanager
def mailbox(root):
    # A short mailbox lock is independent of repository and plan execution locks.
    lock = safe(root, ".lemurs/.messages.lock")
    owner = lock / "owner"
    token = f"{os.getpid()} {uuid.uuid4().hex}"
    for attempt in range(100):
        try:
            lock.mkdir()
            owner.write_text(token, encoding="utf-8")
            break
        except FileExistsError:
            if os.name != "posix":
                time.sleep(0.02)  # Non-POSIX stale owners require explicit recovery.
                continue
            try:
                previous = read(root, owner).decode("utf-8")
                pid, nonce = previous.split()
                require(pid.isdigit() and int(pid) > 0 and match(IDENTITY, nonce), f"invalid mailbox owner: {owner}")
                try:
                    os.kill(int(pid), 0)
                except ProcessLookupError:
                    claim = safe(root, f".lemurs/.messages-reclaim-{nonce}")
                    try:
                        os.link(owner, claim)
                    except FileExistsError:
                        continue
                    try:
                        if read(root, owner).decode("utf-8") == previous:
                            owner.unlink()
                            lock.rmdir()
                    finally:
                        claim.unlink()
                    continue
                except PermissionError:
                    pass
            except (FileNotFoundError, Invalid, ValueError):
                pass  # The winning process may still be writing its owner file.
            time.sleep(0.02)
    else:
        raise Invalid(f"mailbox is locked: {lock}; inspect its owner before recovering it")
    try:
        yield
    finally:
        if owner.is_file() and owner.read_text(encoding="utf-8") == token:
            owner.unlink()
            lock.rmdir()


def repository(path):
    path = Path(path).resolve()
    result = subprocess.run(["git", "-C", str(path), "rev-parse", "--show-toplevel"], capture_output=True, text=True)
    require(result.returncode == 0 and Path(result.stdout.strip()).resolve() == path, f"not a checkout root: {path}")
    require(safe(path, ".lemurs").is_dir(), f"run lemurs init in {path}")
    return path


def identity(root, create=False):
    path = safe(root, ".lemurs/project.json")
    if create and not path.exists():
        atomic(root, path, canonical({"id": uuid.uuid4().hex, "path": str(root)}).encode())
    value = json.loads(read(root, path))
    require(set(value) == {"id", "path"} and match(IDENTITY, value["id"]), f"invalid checkout identity: {path}")
    require(value["path"] == str(root), f"stale checkout identity at {root}; copied or moved checkouts must be explicitly reconnected with a fresh identity")
    return value["id"]


def connections(root):
    directory = safe(root, ".lemurs/connections")
    result = {}
    seen = set()
    if directory.exists():
        for path in sorted(directory.iterdir()):
            if path.name.startswith(".publish-"):
                continue  # Readers see only the final, atomically linked name.
            require(path.suffix == ".json" and match(NAME, path.stem), f"invalid connection: {path}")
            item = json.loads(read(root, path))
            require(set(item) == {"id", "path"} and match(IDENTITY, item["id"]) and isinstance(item["path"], str), f"invalid connection: {path}")
            require(item["id"] not in seen, f"ambiguous aliases for checkout {item['id']}")
            seen.add(item["id"])
            result[path.stem] = item
    return result


def peer(root, alias, expected=None):
    items = connections(root)
    require(alias in items, f"missing connection '{alias}' in {root}")
    item = items[alias]
    other = repository(item["path"])
    require(identity(other) == item["id"] and (expected is None or expected == item["id"]), f"stale identity for connection {alias}")
    own_id = identity(root)
    reverse = [(name, value) for name, value in connections(other).items() if value["id"] == own_id]
    require(len(reverse) == 1 and reverse[0][1]["path"] == str(root), f"connection {alias} is not reciprocal; reconnect explicitly")
    return other


def alias_for(root, checkout):
    aliases = [name for name, value in connections(root).items() if value["id"] == checkout]
    require(len(aliases) == 1, f"missing or ambiguous connection for checkout {checkout}")
    return aliases[0]


def connect(root, alias, path, own_alias):
    require(match(NAME, alias) and match(NAME, own_alias), "connection aliases use lowercase letters, digits, and interior hyphens; use --self-as for the reciprocal alias")
    other = repository(path)
    require(other != root, "cannot connect a checkout to itself")
    with contextlib.ExitStack() as stack:
        for directory in sorted((root, other)):
            stack.enter_context(mailbox(directory))
        own, remote = identity(root, True), identity(other, True)
        require(own != remote, "checkouts have mismatched or copied identities")
        updates = [(root, alias, {"id": remote, "path": str(other)}), (other, own_alias, {"id": own, "path": str(root)})]
        for directory, name, value in updates:
            items = connections(directory)
            require(name not in items or items[name] == value, f"ambiguous alias '{name}' in {directory}")
            require(all(key == name or item["id"] != value["id"] for key, item in items.items()), f"checkout already has another alias in {directory}")
        for directory, name, value in updates:
            atomic(directory, f".lemurs/connections/{name}.json", canonical(value).encode())
    print(f"Connected {alias} ({remote}) <-> {own_alias} ({own})")


def fields(text):
    result = {}
    field = None
    for line in text.splitlines():
        item = re.fullmatch(r"- ([A-Za-z][A-Za-z ]*):\s*(.*)", line)
        if item:
            field = item[1]
            require(field not in result, f"duplicate field: {field}")
            result[field] = item[2]
        elif field and line.startswith("  "):
            content = line.strip()
            result[field] += "\n" + (content[2:] if content.startswith("- ") else content)
        elif line.strip():
            field = None
    return {key: value.strip() for key, value in result.items()}


def lines(value):
    return [line.strip() for line in value.splitlines() if line.strip()]


def plan(root, name, path=None, *, include_sections=False):
    require(match(PLAN_NAME, name), f"unsafe plan name: {name}")
    path = path or root / f".lemurs/plans/{name}/plan.md"
    text = read(root, path).decode("utf-8")
    parts = text.split("---", 2)
    require(len(parts) == 3 and parts[0] == "", f"invalid plan frontmatter: {path}")
    metadata = {}
    for line in parts[1].strip().splitlines():
        key, separator, value = line.partition(":")
        require(separator and key not in metadata, f"invalid plan metadata: {path}")
        metadata[key] = value.strip()
    require(metadata.get("name") == name and metadata.get("lemurs") == "5", f"unsupported plan: {path}; only lemurs: 5 is supported; ongoing work needs a new plan")
    result = {"metadata": metadata, "handoffs": {}, "tasks": {}, "path": str(path), "sha256": digest(text.encode("utf-8"))}
    body = parts[2]
    headings = list(TASK.finditer(body))
    for index, heading in enumerate(headings):
        end = headings[index + 1].start() if index + 1 < len(headings) else len(body)
        data = fields(body[heading.end():end])
        result["tasks"][heading[1]] = {"state": heading[2], "requires": lines(data.get("Requires", "")), "produces": lines(data.get("Produces", ""))}
        if include_sections:
            result["tasks"][heading[1]]["section"] = body[heading.start():end].split("\n## ", 1)[0].strip()
        for key in ("Requires", "Produces"):
            require(key not in data or data[key], f"{heading[1]} has empty {key}")
    for key, internal in (("Requires", "requires"), ("Produces", "produces")):
        require(len(re.findall(rf"^- {key}:", body, re.M)) == sum(bool(task[internal]) for task in result["tasks"].values()), f"{key} belongs only inside a task")
    sections = re.findall(r"^## Handoffs\s*\n(.*?)(?=^## |\Z)", body, re.M | re.S)
    require(len(sections) <= 1, "duplicate Handoffs section")
    if sections:
        definitions = list(re.finditer(r"^#### (.+)\s*$", sections[0], re.M))
        require(definitions, "Handoffs requires at least one definition")
        for index, heading in enumerate(definitions):
            ref = heading[1].strip()
            require(match(HANDOFF, ref) and ref not in result["handoffs"], f"invalid or duplicate handoff: {ref}")
            end = definitions[index + 1].start() if index + 1 < len(definitions) else len(sections[0])
            data = fields(sections[0][heading.end():end])
            require(set(data) == set(FIELDS) and all(data.values()), f"{ref} requires nonempty {', '.join(FIELDS)}")
            require(match(ADDRESS, data["Recipient"]), f"invalid recipient for {ref}; use alias/checkout-id/plan/role")
            result["handoffs"][ref] = data
    producers = set()
    for task in result["tasks"].values():
        for item in task["requires"]:
            require(match(REQUIREMENT, item), f"invalid Requires: {item}; use alias/checkout-id/plan/handoff@revision spec|reviewed")
        for item in task["produces"]:
            require(item in result["handoffs"] and item not in producers, f"missing or duplicate Produces definition: {item}")
            producers.add(item)
    return result


def supported_sources(root, name, path=None, seen=None):
    seen = set() if seen is None else seen
    if (root, name) in seen:
        return
    seen.add((root, name))
    value = plan(root, name, path)
    for task in value["tasks"].values():
        for requirement in task["requires"]:
            alias, checkout, source, _, _ = re.fullmatch(REQUIREMENT, requirement).groups()
            try:
                other = peer(root, alias, checkout)
            except Invalid:
                # Unavailable connections are handled by the existing readiness gate.
                continue
            source_path = safe(other, f".lemurs/plans/{source}/plan.md")
            if source_path.exists():
                supported_sources(other, source, seen=seen)


def contract(value):
    return {"schema": value["metadata"]["lemurs"], "handoffs": value["handoffs"], "tasks": [(key, {field: task[field] for field in ("requires", "produces")}) for key, task in value["tasks"].items()]}


def natural(path):
    return [int(part) if part.isdigit() else part for part in re.split(r"([0-9]+)", str(path))]


def approved(root, name, value):
    directory = safe(root, f".lemurs/plans/{name}/history")
    snapshots = [directory / "activation.md"] + sorted(directory.glob("revisions/*/applied.md"), key=natural)
    snapshot = plan(root, name, snapshots[-1])
    require(snapshot["metadata"]["status"] == "active" and contract(snapshot) == contract(value), f"unapproved coordination changes in {name}; use lemurs maurice {name}")
    return snapshot


def revision_safety(root, original, candidate, autonomous=False):
    name = Path(original).parent.name
    before, after = plan(root, name, Path(original)), plan(root, name, Path(candidate))
    from delivery import tdd_revision
    tdd_revision(root, original, candidate)
    for ref, data in before["handoffs"].items():
        require(after["handoffs"].get(ref) == data, f"handoff {ref} is immutable; retain it and add a new revision for material corrections, including prerequisites")


def evidence(root, name, paths):
    result = []
    for path in dict.fromkeys(str(path) for path in paths):
        data = read(root, path)
        path = safe(root, path)
        try:
            content, encoding = data.decode("utf-8"), "utf-8"
        except UnicodeDecodeError:
            content, encoding = base64.b64encode(data).decode(), "base64"
        result.append({"checkout": identity(root), "plan": name, "path": str(path.relative_to(root)), "sha256": digest(data), "encoding": encoding, "content": content})
    return result


def render(record, summary=False):
    if summary:
        record = dict(record, body=record["body"][:320], subject=record["subject"][:200])
    output = f"# {record['subject']}\n\nFrom: {record['from_checkout']}/{record['from_plan']}/{record['from_role']}\nTo: {record['to_checkout']}/{record['to_plan']}/{record['to_role']}\nSession: {record['session']}\nSent: {record['sent']}\nKind: {record['kind']}\nReply: {record['reply_to']}\nSupersedes: {record['supersedes']}\n\n{record['body']}\n"
    for item in record["evidence"]:
        if summary:
            output += f"\nAttachment: {item['path']} (SHA256 {item['sha256']})\n"
            continue
        fence = "~" * (max([len(run) for run in re.findall(r"~+", item["content"])] + [2]) + 1)
        output += f"\n## Source evidence: {item['checkout']}/{item['plan']}/{item['path']}\nSHA256: {item['sha256']} ({item['encoding']})\n\n{fence}\n{item['content']}\n{fence}\n"
    return output


def encoded(record):
    return ("---\nlemurs_message: 1\nrecord: " + canonical(record) + "\n---\n\n" + render(record)).encode("utf-8")


def message(root, path):
    data = read(root, path)
    header = data.split(b"\n", 4)
    require(len(header) == 5 and header[:2] == [b"---", b"lemurs_message: 1"] and header[2].startswith(b"record: ") and header[3] == b"---", f"invalid message record: {path}")
    item = json.loads(header[2][8:])
    keys = {"from_checkout", "from_plan", "from_created", "from_role", "to_checkout", "to_plan", "to_created", "to_role", "session", "sent", "subject", "body", "kind", "reply_to", "supersedes", "evidence", "proof"}
    require(isinstance(item, dict) and set(item) == keys, f"invalid message fields: {path}")
    for key in keys - {"evidence", "proof"}:
        require(isinstance(item[key], str) and item[key], f"invalid message {key}: {path}")
    for key in ("from_checkout", "to_checkout"):
        require(match(IDENTITY, item[key]), f"invalid message identity: {path}")
    for key in ("from_plan", "to_plan"):
        require(match(PLAN_NAME, item[key]), f"invalid message plan: {path}")
    require(item["from_role"] in ROLES + ("user",) and item["to_role"] in ROLES, f"invalid message role: {path}")
    require(item["kind"] in ("message", "guidance", "correction", "spec", "reviewed", "reuse"), f"invalid message kind: {path}")
    for key in ("reply_to", "supersedes"):
        require(item[key] == "none" or match(MESSAGE_ID, item[key]), f"invalid message reference: {path}")
    require(match(r"[A-Za-z0-9-]+", item["session"]) and "\n" not in item["subject"], f"invalid session or subject: {path}")
    for key in ("sent", "from_created", "to_created"):
        datetime.strptime(item[key], "%Y-%m-%dT%H:%M:%SZ")
    require(isinstance(item["evidence"], list), f"invalid evidence: {path}")
    for entry in item["evidence"]:
        require(isinstance(entry, dict) and set(entry) == {"checkout", "plan", "path", "sha256", "encoding", "content"}, f"invalid evidence record: {path}")
        require(all(isinstance(value, str) for value in entry.values()), f"invalid evidence values: {path}")
        require(entry["checkout"] == item["from_checkout"] and entry["plan"] == item["from_plan"], f"mismatched evidence provenance: {path}")
        require(entry["encoding"] in ("utf-8", "base64"), f"invalid evidence encoding: {path}")
        content = entry["content"].encode() if entry["encoding"] == "utf-8" else base64.b64decode(entry["content"], validate=True)
        require(digest(content) == entry["sha256"], f"corrupt evidence: {path}")
    if item["kind"] == "guidance":
        require(item["from_role"] == "user" and item["to_role"] == "all"
                and all(item["from_" + key] == item["to_" + key] for key in ("checkout", "plan", "created"))
                and match(r"[0-9]+-[a-f0-9]{64}-[a-f0-9]{32}", item["session"])
                and item["reply_to"] == "none" and not item["evidence"], f"invalid local guidance: {path}")
    if item["kind"] == "reuse":
        require(item["from_role"] in ("maurice", "user") and match(MESSAGE_ID, item["reply_to"]),
                f"invalid reviewed handoff authorization: {path}")
    if item["kind"] == "correction":
        require(item["evidence"] and item["supersedes"] != "none" and item["reply_to"] == item["supersedes"], "corrections require evidence and an exact superseded handoff")
    else:
        require(item["supersedes"] == "none", "only corrections may supersede a handoff")
    require(isinstance(item["proof"], dict), f"invalid handoff proof: {path}")
    require((item["kind"] in ("spec", "reviewed")) == bool(item["proof"]), f"invalid message authority: {path}")
    require(Path(path).stem == digest(canonical(item).encode()) and encoded(item) == data, f"modified or invalid immutable message: {path}")
    return item


def publish_record(root, record):
    data = encoded(record)
    require(len(data) <= LIMIT, "message and embedded evidence exceed the mailbox size limit")
    identifier = digest(canonical(record).encode())
    atomic(root, f".lemurs/messages/outbox/{identifier}.md", data, True)
    return identifier


def local_address(root):
    # Standalone plans have no connected-project identity.
    return digest(str(root).encode())[:32]


def new_record(root, source_plan, source_role, other, target_plan, target_role, subject, body, paths, kind="message", reply_to="none", supersedes="none", proof=None):
    source, target = plan(root, source_plan), plan(other, target_plan)
    sender = local_address(root) if kind == "guidance" else identity(root)
    recipient = sender if kind == "guidance" else identity(other)
    return {"from_checkout": sender, "from_plan": source_plan, "from_created": source["metadata"]["created"], "from_role": source_role, "to_checkout": recipient, "to_plan": target_plan, "to_created": target["metadata"]["created"], "to_role": target_role, "session": os.environ.get("LEMURS_MESSAGE_SESSION", "manual-" + uuid.uuid4().hex), "sent": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), "subject": subject, "body": body, "kind": kind, "reply_to": reply_to, "supersedes": supersedes, "evidence": evidence(root, source_plan, paths), "proof": proof or {}}


def outbox(root):
    # ponytail: scan outboxes at boundaries; add an index only if message volume warrants it.
    directory = safe(root, ".lemurs/messages/outbox")
    if directory.exists():
        for path in sorted(directory.iterdir()):
            if path.name.startswith(".publish-"):
                continue
            require(path.suffix == ".md" and match(MESSAGE_ID, path.stem), f"invalid outbox entry: {path}")
            item = message(root, path)
            expected = local_address(root) if item["kind"] == "guidance" else identity(root)
            require(item["from_checkout"] == expected, f"mismatched outbox identity: {path}")
            yield path, item


def local_guidance(root, name):
    generation = None
    result = []
    for path, item in outbox(root):
        if item["kind"] != "guidance" or item["to_plan"] != name:
            continue
        generation = generation or execution(root, name).replace(":", "-")
        if item["session"].startswith(generation + "-"):
            result.append((path, item))
    return result


def guide(root, name, body):
    require(body.strip(), "guidance body is empty")
    require(not os.environ.get("LEMURS_MESSAGE_ROLE"), "guide requires a human sender")
    with mailbox(root):
        current = plan(root, name)
        directory = Path(current["path"]).parent
        closed = safe(root, directory / "history/guidance-cutoff.json").exists()
        approval = safe(root, directory / "approval.json")
        if not closed and approval.exists():
            # Older executions may already have sealed final approval before upgrading.
            data = read(root, approval)
            value = json.loads(data)
            closed = (value["kind"] == "final" and "guidance" not in value
                      and all(value["reports"].get(role, {}).get("outcome") == "approve" for role in ("julien", "clover"))
                      and safe(root, directory / "history/approvals" / f"{digest(data)}.json").exists())
        require(current["metadata"]["status"] == "active" and not closed,
                f"guidance intake closed; use lemurs maurice {name} for revision or lemurs pr {name} --review")
        generation = execution(root, name)
        record = new_record(root, name, "user", root, name, "all", "Local plan guidance", body, [], "guidance")
        record["session"] = generation.replace(":", "-") + "-" + uuid.uuid4().hex
        print(publish_record(root, record), "queued")


REQUESTS = ".lemurs/messages/requests"


BASE_REQUEST = {"subject", "body", "sent"}


def encoded_request(record):
    version = 2 if "sources" in record else 1
    return (f"---\nlemurs_request: {version}\nrecord: " + canonical(record) + f"\n---\n\n# {record['subject']}\n\n{record['body']}\n").encode("utf-8")


def provenance_error(sources, label):
    """Return why request provenance is unsafe to store or show, or None."""
    if not 1 <= len(sources) <= 20:
        return "a request takes 1 to 20 --source URLs when provenance is given"
    for url in sources:
        try:
            parts = urllib.parse.urlsplit(url)
            valid = (len(url) <= 2048 and url.isascii() and url.isprintable() and " " not in url
                     and parts.scheme in ("http", "https") and parts.hostname)
        except ValueError:
            valid = False
        if not valid:
            return f"invalid source URL (http or https with a host, no spaces or control characters, at most 2048 characters): {url!r}"
    if label is not None and not (label.strip() == label and label and len(label) <= 200 and label.isprintable()):
        return "source label must be a single nonempty line of at most 200 characters"
    return None


def unplanned(root, identifier):
    require(match(MESSAGE_ID, identifier), "request ID must be an exact 64-character SHA256")
    path = safe(root, f"{REQUESTS}/{identifier}.md")
    require(path.is_file(), f"unknown request: {identifier}")
    data = read(root, path)
    header = data.split(b"\n", 4)
    require(len(header) == 5 and header[0] == b"---" and header[1] in (b"lemurs_request: 1", b"lemurs_request: 2")
            and header[2].startswith(b"record: ") and header[3] == b"---", f"invalid request record: {path}")
    item = json.loads(header[2][8:])
    require(isinstance(item, dict) and BASE_REQUEST <= set(item) and (set(item) == BASE_REQUEST or {"sources"} <= set(item) <= BASE_REQUEST | {"sources", "source_label"})
            and all(isinstance(item[key], str) and item[key].strip() for key in BASE_REQUEST) and "\n" not in item["subject"], f"invalid request fields: {path}")
    if "sources" in item:
        sources, label = item["sources"], item.get("source_label")
        require(isinstance(sources, list) and all(isinstance(url, str) for url in sources) and ("source_label" not in item or isinstance(label, str))
                and provenance_error(sources, label) is None, f"invalid request provenance: {path}")
    datetime.strptime(item["sent"], "%Y-%m-%dT%H:%M:%SZ")
    require(digest(canonical(item).encode()) == identifier and encoded_request(item) == data, f"modified or invalid immutable request: {path}")
    closure = safe(root, f"{REQUESTS}/{identifier}.closed")
    item["closed"] = json.loads(read(root, closure)) if closure.exists() else None
    return item


def request(root, body, subject=None, sources=(), label=None):
    require(not os.environ.get("LEMURS_MESSAGE_ROLE"), "request requires a human sender")
    sources = list(sources)
    if sources or label is not None:
        usage(provenance_error(sources, label) is None, provenance_error(sources, label))
    require(body.strip(), "request body is empty")
    subject = subject or next(line.strip() for line in body.splitlines() if line.strip())[:200]
    require("\n" not in subject and subject.strip(), "request subject must be a single nonempty line")
    record = {"subject": subject, "body": body, "sent": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")}
    if sources:
        record["sources"] = sources
    if label is not None:
        record["source_label"] = label
    identifier = digest(canonical(record).encode())
    with mailbox(root):
        atomic(root, f"{REQUESTS}/{identifier}.md", encoded_request(record), True)
    return identifier, subject


def provenance_lines(item):
    lines = [f"Source: {item['source_label']}"] if "source_label" in item else []
    return lines + [f"Source URL: {url}" for url in item.get("sources", [])]


def close_locked(root, identifier, closure):
    require(unplanned(root, identifier)["closed"] is None, f"request already closed: {identifier}")
    closure["at"] = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    atomic(root, f"{REQUESTS}/{identifier}.closed", canonical(closure).encode(), True)


def close_request(root, identifier, closure):
    with mailbox(root):
        if closure["state"] == "adopted":
            owner = claimants(root).get(identifier, closure["plan"])
            require(owner == closure["plan"], f"request is claimed by plan {owner}: {identifier}")
        close_locked(root, identifier, closure)
    print(identifier, closure["state"])


# A plan claims requests while its approval is pending; approval adopts them (docs/planning.md).
CLAIMS = "request-claims.json"


def claims(root, name):
    path = safe(root, f".lemurs/plans/{name}/{CLAIMS}")
    if not path.exists():
        return []
    value = json.loads(read(root, path))
    require(isinstance(value, list) and all(match(MESSAGE_ID, item) for item in value), f"invalid request claims: {path}")
    return value


def claimants(root):
    """Map each claimed request ID to the existing plan claiming it."""
    directory = safe(root, ".lemurs/plans")
    owners = {}
    for path in sorted(directory.glob(f"*/{CLAIMS}")) if directory.is_dir() else []:
        if (path.parent / "plan.md").is_file():
            for identifier in claims(root, path.parent.name):
                owners.setdefault(identifier, path.parent.name)
    return owners


def approval_pending(root, name):
    return plan(root, name)["metadata"]["status"] == "draft" or safe(root, f".lemurs/plans/{name}/revision.md").exists()


def claimable(root, name, identifiers):
    """Refuse closed, unknown or elsewhere-claimed requests."""
    owners = claimants(root)
    for identifier in identifiers:
        require(unplanned(root, identifier)["closed"] is None, f"request already closed: {identifier}")
        owner = owners.get(identifier, name)
        require(owner == name, f"request already claimed by plan {owner}: {identifier}")


def claim(root, name, identifiers):
    plan(root, name)
    with mailbox(root):
        claimable(root, name, identifiers)
        merged = list(dict.fromkeys(claims(root, name) + list(identifiers)))
        atomic(root, f".lemurs/plans/{name}/{CLAIMS}", canonical(merged).encode())
    for identifier in identifiers:
        print(identifier, "claimed", name)


def adopt_claims(root, name):
    """On approval: adopt every still-open claim, print adopted IDs, and clear the claims."""
    created = plan(root, name)["metadata"]["created"]
    with mailbox(root):
        for identifier in claims(root, name):
            try:
                closed = unplanned(root, identifier)["closed"]
            except Invalid as error:
                closed = {"state": "unreadable", "reason": str(error)}
            if closed is None:
                close_locked(root, identifier, {"state": "adopted", "plan": name, "plan_created": created})
                print(identifier)
            else:
                print(f"lemurs: warning: claimed request {identifier} is {closure_label(closed)}; not adopted", file=sys.stderr)
        safe(root, f".lemurs/plans/{name}/{CLAIMS}").unlink(missing_ok=True)


def claimed_context(root, name):
    for identifier in claims(root, name):
        item = unplanned(root, identifier)
        lines = [f"Request ID: {identifier}", f"Subject: {item['subject']}", f"State: {closure_label(item['closed'])}", *provenance_lines(item)]
        print("\n".join(lines) + f"\nBody:\n{item['body'].rstrip()}\n")


def requests(root, include_closed=False):
    directory = safe(root, REQUESTS)
    items = [(path.stem, unplanned(root, path.stem)) for path in directory.glob("*.md")] if directory.exists() else []
    items.sort(key=lambda entry: (entry[1]["sent"], entry[0]))
    return [(identifier, item) for identifier, item in items if include_closed or item["closed"] is None]


def closure_label(closed):
    if closed is None:
        return "open"
    return f"adopted {closed['plan']}" if closed["state"] == "adopted" else f"{closed['state']}: {closed['reason']}"


def collect(root, name):
    own = identity(root) if safe(root, ".lemurs/project.json").exists() else None
    target = plan(root, name)
    retained = safe(root, f".lemurs/plans/{name}/messages")
    with mailbox(root):
        if safe(root, f".lemurs/plans/{name}/history/activation.md").exists():
            for path, item in local_guidance(root, name):
                atomic(root, retained / path.name, encoded(item), True)
        peers = connections(root)
        require(own is not None or not peers, "missing checkout identity; reconnect explicitly")
        for alias in peers:
            try:
                other = peer(root, alias)
                for path, item in outbox(other):
                    if (item["to_checkout"], item["to_plan"]) != (own, name):
                        continue
                    if item["to_created"] != target["metadata"]["created"]:
                        continue
                    atomic(root, retained / path.name, encoded(item), True)
            except (Invalid, OSError, ValueError) as error:
                print(f"lemurs: message source {alias}: {error}", file=sys.stderr)
        result = []
        for path in sorted(retained.iterdir()) if retained.exists() else ():
            item = message(root, path)
            recipient = local_address(root) if item["kind"] == "guidance" else own
            require(item["to_checkout"] == recipient and item["to_plan"] == name and item["to_created"] == target["metadata"]["created"], f"mismatched retained recipient: {path}")
            if item["kind"] == "guidance":
                require(read(root, path) == read(root, f".lemurs/messages/outbox/{path.name}"), "modified local guidance")
            result.append((path, item))
    return result


def guidance_history(root, name, identifiers):
    if not identifiers:
        return
    directory = safe(root, f".lemurs/plans/{name}")
    pattern = re.compile(r"(?m)^## (?:Implementation Summary|Feedback)\n(.*?)(?=^## |\Z)", re.S)
    for folder in ("runs", "reviews"):
        for report in sorted(safe(root, directory / folder).glob("*.md")):
            for section in pattern.findall(read(root, report, limit=None).decode()):
                for line in section.splitlines():
                    if any(identifier in line for identifier in identifiers):
                        print(f"Retained disposition ({folder}/{report.name}): {line}")


def find_message(root, identifier):
    require(match(MESSAGE_ID, identifier), "message ID must be an exact 64-character SHA256")
    for pattern in (f".lemurs/messages/outbox/{identifier}.md", f".lemurs/plans/*/messages/{identifier}.md", f".lemurs/plans/*/executions/*/messages/{identifier}.md"):
        for path in root.glob(pattern):
            return path, message(root, path)
    for alias in connections(root):
        other = peer(root, alias)
        path = safe(other, f".lemurs/messages/outbox/{identifier}.md")
        if path.exists():
            return path, message(other, path)
    raise Invalid(f"message not found: {identifier}")


def execution(root, name):
    directory = safe(root, f".lemurs/plans/{name}")
    archives = safe(root, directory / "executions")
    generations = [int(path.name) for path in archives.iterdir() if path.name.isdigit()] if archives.exists() else []
    return f"{max(generations + [0]) + 1}:{digest(read(root, directory / 'history/activation.md'))}"


def latest_handoff(value, ref):
    stem = ref.split("@")[0]
    return max((key for key in value["handoffs"] if key.split("@")[0] == stem), key=lambda key: int(key.split("@")[1]), default=None)


def handoff_body(ref, definition):
    return f"Handoff: {ref}\n\n" + "\n\n".join(f"## {key}\n\n{definition[key]}" for key in FIELDS)


def publish_handoffs(root, name, task=None, review=None):
    value = plan(root, name)
    snapshot = approved(root, name, value)
    refs = value["tasks"][task]["produces"] if task else value["handoffs"]
    with mailbox(root):
        existing = list(outbox(root))
        for ref in refs:
            if latest_handoff(value, ref) != ref:
                continue
            definition = value["handoffs"][ref]
            address = re.fullmatch(ADDRESS, definition["Recipient"])
            other = peer(root, address[1], address[2])
            proof = {"ref": ref, "definition": digest(canonical(definition).encode()), "execution": execution(root, name), "snapshot": str(Path(snapshot["path"]).relative_to(root)), "snapshot_hash": digest(read(root, snapshot["path"])), "task": task or "none", "review": str(Path(review).relative_to(root)) if review else "none", "review_hash": digest(read(root, review)) if review else "none"}
            if any(item["from_plan"] == name and item["proof"] == proof for _, item in existing):
                continue
            paths = [snapshot["path"]] + [item for item in lines(definition["Evidence"]) if item != "none"]
            if review:
                review_text = read(root, review).decode()
                require(value["tasks"][task]["state"] == "done" and outcome(review_text) == "approve", "implementation handoff needs a Julien-approved task")
                from delivery import validate_set_report
                paths += validate_set_report(root, review_text, task)
                paths.append(review)
                paths += list(safe(root, f".lemurs/plans/{name}/runs").glob(f"*-{task}*.md"))
                paths += list(safe(root, f".lemurs/plans/{name}/messages").glob("*.md"))
            record = new_record(root, name, "julien" if task else "maurice", other, address[3], address[4], f"{ref}: {'reviewed implementation' if task else 'approved specification'}", handoff_body(ref, definition), paths, "reviewed" if task else "spec", proof=proof)
            publish_record(root, record)
    if task is None:
        for task_id, item in value["tasks"].items():
            if item["state"] != "done" or not item["produces"]:
                continue
            reviews = []
            for path in safe(root, f".lemurs/plans/{name}/reviews").glob("*.md"):
                text = read(root, path).decode()
                if f"- Plan: `{name}`" in text and f"- Target: `{task_id}`" in text:
                    reviews.append(path)
            if reviews:
                review_path = sorted(reviews, key=natural)[-1]
                if outcome(read(root, review_path).decode()) == "approve":
                    publish_handoffs(root, name, task_id, str(review_path))


def outcome(text):
    found = re.findall(r"^## Outcome\s*\n\s*([^\n]+)", text, re.M)
    return found[0].strip() if len(found) == 1 else None


@lru_cache(maxsize=None)  # One validation per source per short-lived coordinator invocation.
def supported(root, name):
    binary = os.environ["LEMURS_COORD_BIN"]
    result = subprocess.run(["bash", binary, "list-plans", "--all", "--status", "active", "--status", "completed"], cwd=str(root), capture_output=True, text=True)
    require(result.returncode == 0 and any(line in (f"{name} [active]", f"{name} [completed]") for line in result.stdout.splitlines()), f"source plan is missing, unapproved, or invalid: {root}/{name}")


def valid_publication(root, other, source, definition, path, item):
    source_name = source["metadata"]["name"]
    proof = item["proof"]
    ref, level = proof["ref"], item["kind"]
    require(set(proof) == {"ref", "definition", "execution", "snapshot", "snapshot_hash", "task", "review", "review_hash"}, f"invalid readiness proof: {path}")
    if proof["execution"] != execution(other, source_name):
        return False
    recipient = re.fullmatch(ADDRESS, definition["Recipient"])
    require((item["to_checkout"], item["to_plan"], item["to_role"]) == recipient.groups()[1:],
            f"invalid declared recipient: {path}")
    require(item["from_created"] == source["metadata"]["created"] and item["to_created"] == plan(root, recipient[3])["metadata"]["created"], f"stale handoff plan identity: {path}")
    require(proof["definition"] == digest(canonical(definition).encode()) and item["body"] == handoff_body(ref, definition), f"invalid handoff context: {path}")
    snapshot_path = safe(other, proof["snapshot"])
    history = other / f".lemurs/plans/{source_name}/history"
    require(snapshot_path == history / "activation.md" or (snapshot_path.name == "applied.md" and snapshot_path.parent.parent == history / "revisions"), f"specification is not an approved live snapshot: {path}")
    require(digest(read(other, proof["snapshot"])) == proof["snapshot_hash"], f"invalid approved specification evidence: {path}")
    source_snapshot = plan(other, source_name, safe(other, proof["snapshot"]))
    require(source_snapshot["metadata"]["status"] == "active" and source_snapshot["handoffs"].get(ref) == definition, f"unapproved specification: {path}")
    if level == "reviewed":
        producer = source["tasks"].get(proof["task"], {})
        require(ref in producer.get("produces", []), f"invalid producer for {ref}")
        if producer.get("state") != "done":
            return False
        review_path = safe(other, proof["review"])
        require(review_path.parent == other / f".lemurs/plans/{source_name}/reviews", f"review is not from the live execution: {path}")
        review_text = read(other, review_path).decode()
        require(digest(review_text.encode()) == proof["review_hash"] and outcome(review_text) == "approve" and f"- Plan: `{source_name}`" in review_text and f"- Target: `{proof['task']}`" in review_text, f"invalid Julien readiness evidence: {path}")
        from delivery import validate_set_report
        validate_set_report(other, review_text, proof["task"])
    return True


def source_contract(root, name, requirement, *, include_sections=False, recover=False):
    address = re.fullmatch(REQUIREMENT, requirement)
    require(address, f"invalid requirement: {requirement}")
    alias, checkout, source_name, ref, level = address.groups()
    other = peer(root, alias, checkout)
    supported(other, source_name)
    source = plan(other, source_name, include_sections=include_sections)
    snapshot = approved(other, source_name, source)
    require(ref in source["handoffs"], f"missing handoff {alias}/{source_name}/{ref}")
    definition = source["handoffs"][ref]
    recipient = re.fullmatch(ADDRESS, definition["Recipient"])
    mismatch = f"handoff {ref} declares a different recipient {recipient[3]}; requesting plan {name}"
    require(recipient[2] == identity(root) and peer(other, recipient[1], recipient[2]) == root, mismatch)
    current = latest_handoff(source, ref)
    if current != ref:
        replacement = requirement.replace(f"/{ref} ", f"/{current} ")
        if recover and recipient[3] == name and source["handoffs"][current]["Recipient"] == definition["Recipient"]:
            if level == "reviewed":
                require(any(current in task["produces"] for task in source["tasks"].values()),
                        f"missing producer for {replacement}")
            raise Superseded(canonical({"obsolete": requirement, "replacement": replacement,
                                        "definitions": snapshot["path"], "sha256": snapshot["sha256"]}))
        raise Invalid(f"superseded handoff {alias}/{source_name}/{ref}; resolve the new revision with Maurice")
    if level == "reviewed":
        require(any(ref in task["produces"] for task in source["tasks"].values()), f"missing producer for {requirement}; declare Produces on the delivering task")
    records = list(outbox(other))
    corrections = records + list(outbox(root))
    related_ids = {path.stem for path, item in records if item["from_plan"] == source_name and item["proof"].get("ref") == ref}
    participants = {(identity(root), recipient[3]), (checkout, source_name)}
    require(not any(item["kind"] == "correction" and item["supersedes"] in related_ids and {(item["from_checkout"], item["from_plan"]), (item["to_checkout"], item["to_plan"])} == participants for _, item in corrections), f"material correction supersedes handoff {requirement}; resolve prerequisites and contract with Maurice")
    reuse = None
    if recipient[3] != name:
        require(level == "reviewed", mismatch)
        created = plan(root, name)["metadata"]["created"]
        grants = {item["reply_to"]: path for path, item in records
                  if item["kind"] == "reuse" and item["from_plan"] == source_name
                  and item["from_created"] == source["metadata"]["created"]
                  and (item["to_checkout"], item["to_plan"], item["to_created"], item["to_role"])
                  == (recipient[2], name, created, recipient[4])}
        hint = ""
        for path, item in records:
            if path.stem not in related_ids or item["kind"] != level:
                continue
            if valid_publication(root, other, source, definition, path, item):
                if path.stem in grants:
                    reuse = (grants[path.stem], path)
                    break
                hint = f"; in producer checkout {other} run: lemurs messages authorize-reuse {path.stem} {name}"
        require(reuse, mismatch + hint)
    return other, source, definition, reuse


def authorize_reuse(root, identifier, target):
    require(match(MESSAGE_ID, identifier), "expected an exact reviewed message ID")
    path = safe(root, f".lemurs/messages/outbox/{identifier}.md")
    review = message(root, path)
    name = review["from_plan"]
    require(review["kind"] == "reviewed" and review["from_checkout"] == identity(root),
            "authorization requires the producer's reviewed publication")
    role = os.environ.get("LEMURS_MESSAGE_ROLE", "user")
    if any(os.environ.get("LEMURS_MESSAGE_" + key) for key in ("PLAN", "ROLE", "SESSION")):
        require(role == "maurice" and os.environ.get("LEMURS_MESSAGE_PLAN") == name,
                "only the producer plan's Maurice session can authorize reuse")
    other = peer(root, alias_for(root, review["to_checkout"]))
    ref = review["proof"]["ref"]
    requirement = f"{alias_for(other, identity(root))}/{identity(root)}/{name}/{ref} reviewed"
    _, source, definition, _ = source_contract(other, review["to_plan"], requirement)
    require(valid_publication(other, root, source, definition, path, review), "reviewed publication is no longer current")
    require(target != review["to_plan"], "reviewed publication already addresses this plan")
    record = new_record(root, name, role, other, target, review["to_role"], f"Authorized reuse of {ref}",
                        f"Inspect the original reviewed evidence with lemurs messages show {identifier}",
                        [], "reuse", reply_to=identifier)
    require(record["from_created"] == review["from_created"], "stale producer plan identity")
    with mailbox(root):
        for existing, item in outbox(root):
            if item["kind"] == "reuse" and item["reply_to"] == identifier and all(
                    item[key] == record[key] for key in ("to_plan", "to_created", "to_checkout", "to_role", "from_plan", "from_created")):
                return existing.stem
        return publish_record(root, record)


def recovery_contract(root, name, task, recorded, candidate_path=None):
    evidence = json.loads(recorded)
    before = plan(root, name)
    approved(root, name, before)
    old = evidence["obsolete"]
    require(old in before["tasks"][task]["requires"], "obsolete requirement no longer applies")
    alias, checkout, source_name, ref, _ = re.fullmatch(REQUIREMENT, old).groups()
    other = peer(root, alias, checkout)
    require(digest(read(other, evidence["definitions"])) == evidence["sha256"],
            "recorded approved handoff definitions changed")
    try:
        source_contract(root, name, old, recover=True)
    except Superseded as change:
        current = str(change)
    else:
        raise Invalid("recorded handoff is no longer superseded")
    if candidate_path:
        require(current == recorded, f"replacement definition changed: {current}")
        candidate = plan(root, name, Path(candidate_path))
        for key, item in before["tasks"].items():
            if item["state"] == "done":
                continue
            for requirement in item["requires"]:
                _, owner, source, handoff, level = re.fullmatch(REQUIREMENT, requirement).groups()
                if (owner, source, handoff.split("@")[0]) == (checkout, source_name, ref.split("@")[0]):
                    replacement = evidence["replacement"].split()[0] + " " + level
                    require(replacement in candidate["tasks"][key]["requires"], f"{key} must adopt {replacement}")
        prerequisite_context(root, name, candidate_path, digest_only=True)
    return current


def selected_requirements(value, task):
    requirements = value["tasks"][task]["requires"] if task != "all" else []
    if task == "all":
        # Corrective tasks can replace history's prerequisite, but cannot weaken readiness.
        latest = {}
        for item in value["tasks"].values():
            for requirement in item["requires"]:
                address = re.fullmatch(REQUIREMENT, requirement)
                key = (address[2], address[3], address[4].split("@")[0])
                if key not in latest or address[5] == "reviewed" or latest[key].endswith(" spec"):
                    latest[key] = requirement
        requirements = list(latest.values())
    return requirements


def prerequisite_context(root, name, path, *, digest_only=False):
    candidate = plan(root, name, Path(path))
    peers = connections(root)
    for alias in peers:
        peer(root, alias)
    for ref, definition in candidate["handoffs"].items():
        if latest_handoff(candidate, ref) != ref:
            continue
        recipient = re.fullmatch(ADDRESS, definition["Recipient"])
        other = peer(root, recipient[1], recipient[2])
        plan(other, recipient[3])
    sources = {}
    source_contracts = {}
    requirements = selected_requirements(candidate, "all")
    for task in candidate["tasks"].values():
        if task["state"] != "done":
            requirements.extend(task["requires"])
    for requirement in dict.fromkeys(requirements):
        other, source, definition, reuse = source_contract(root, name, requirement, include_sections=True)
        ref = re.fullmatch(REQUIREMENT, requirement)[4]
        producers = {key: task["section"] for key, task in source["tasks"].items() if ref in task["produces"]}
        # A parsed task heading starts with "### Tnnn [state] ". Keep its ID, title and full body.
        source_contracts[requirement] = [source["metadata"]["created"], definition,
                                         {key: section.partition("] ")[2] for key, section in producers.items()},
                                         [p.stem for p in reuse] if reuse else []]
        if digest_only:
            continue
        sources[requirement] = {"definition": definition, "path": source["path"],
                                "producers": list(producers.values())}
        if reuse:
            sources[requirement].update(authorization=str(reuse[0]), reviewed_evidence=str(reuse[1]),
                                        reviewed_summary=render(message(other, reuse[1]), summary=True))
    # collect verifies each immutable filename against the complete record digest.
    messages = [path.stem for path, _ in collect(root, name)]
    fingerprint = digest(canonical([peers, candidate["sha256"], source_contracts, messages]).encode())
    return fingerprint if digest_only else canonical({"connections": peers, "sources": sources}) + "\n" + fingerprint


def source_execution(root, name):
    owners = []
    for relative in (".lemurs/.lock/pid", f".lemurs/.locks/plans/{name}/pid"):
        path = safe(root, relative)
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except FileNotFoundError:
            owners.append(None)
            continue
        try:
            info = os.fstat(fd)
            require(stat.S_ISREG(info.st_mode) and info.st_size <= 32,
                    f"unsafe execution lock owner: {path}")
            value = os.read(fd, 33)
        finally:
            os.close(fd)
        require(re.fullmatch(rb"[0-9]+\n?", value), f"invalid execution lock owner: {path}")
        pid = int(value)
        require(0 < pid <= 2147483647, f"invalid execution lock owner: {path}")
        owners.append(pid)
    active = owners[0] is not None and owners[0] == owners[1]
    if active:
        try:
            os.kill(owners[0], 0)
        except ProcessLookupError:
            active = False
        except PermissionError:
            pass
    return owners, active


def ready(root, name, requirement, trail=(), retain=True, recover=False):
    other, source, definition, reuse = source_contract(root, name, requirement, recover=recover)
    alias, checkout, source_name, ref, level = re.fullmatch(REQUIREMENT, requirement).groups()
    key = (checkout, source_name, ref, level)
    if key in trail:
        chain = " -> ".join(f"{item[0]}/{item[1]}/{item[2]} {item[3]}" for item in trail + (key,))
        raise Invalid(f"dependency cycle: {chain}; revise the dependency/task order with Maurice")
    dependencies, pending = [], []
    if level == "reviewed":
        for task_id, task in source["tasks"].items():
            if task["state"] == "blocked":
                ownership = source_execution(other, source_name)
                if ownership[1]:
                    pending.append(f"source execution is still handling blocked work {alias}/{source_name}/{task_id}")
                else:
                    # Recovery can finish and release its locks after source_contract read the plan.
                    refreshed = plan(other, source_name)
                    refreshed_ownership = source_execution(other, source_name)
                    if refreshed != source or refreshed_ownership != ownership:
                        pending.append(f"source plan or execution ownership changed for {alias}/{source_name}; rechecking blocked work")
                    else:
                        raise Invalid(f"blocked producer work {alias}/{source_name}/{task_id} for {requirement}; resolve with Maurice")
            if task["state"] != "done" or ref in task["produces"]:
                for prerequisite in task["requires"]:
                    try:
                        dependencies.append(ready(other, source_name, prerequisite, trail + (key,), False))
                    except Pending as error:
                        pending.append(str(error))
            if ref in task["produces"]:
                break
    if pending:
        raise Pending(f"{requirement}: " + "; ".join(pending))
    if reuse:
        candidates = [(reuse[1], message(other, reuse[1]))]
    else:
        candidates = [(path, item) for path, item in outbox(other) if item["from_plan"] == source_name
                      and item["kind"] == level and item["proof"].get("ref") == ref
                      and item["to_checkout"] == identity(root) and item["to_plan"] == name]
    for path, item in reversed(candidates):
        if not valid_publication(root, other, source, definition, path, item):
            continue
        if retain:
            addressed = reuse[0] if reuse else path
            with mailbox(root):
                atomic(root, f".lemurs/plans/{name}/messages/{addressed.name}", read(other, addressed), True)
        snapshot = approved(other, source_name, source)
        evidence = [requirement, path.stem, digest(read(other, snapshot["path"])), dependencies]
        return evidence + [reuse[0].stem] if reuse else evidence
    raise Pending(f"waiting for {requirement}; launch or resume that project explicitly (a restart invalidates prior implementation readiness)")


def check(root, name, task):
    if task == 'all' and safe(root, f'.lemurs/plans/{name}/delivery-link.json').exists():
        from delivery import delivery_state, history_decision
        parent, state = delivery_state(root, safe(root, f'.lemurs/plans/{name}'))
        current = state['rounds'][-1]
        if current['plan'] == name and current['status'] == 'preparation-only':
            decision = history_decision(root, state)
            require(decision and current['carried'] == decision['inputs']['recovery']['owners'],
                    'preparation-only readiness requires the approved history owners')
            # The draft has no execution contract; check the approved contributing plans.
            return [{'plan': owner, 'evidence': check(root, owner, 'all')}
                    for owner in dict.fromkeys([parent.name] + current['carried'])]
    value = plan(root, name)
    approved(root, name, value)
    requirements = selected_requirements(value, task)
    evidence, pending = [], []
    for requirement in requirements:
        try:
            evidence.append(ready(root, name, requirement, recover=task != "all" and value["tasks"][task]["state"] != "done"))
        except Superseded:
            raise
        except Pending as error:
            pending.append(str(error))
        except (Invalid, OSError, ValueError) as error:
            raise Invalid(f"{name}/{task}: {requirement}: {error}")
    if pending:
        raise Pending(f"{name}/{task}: " + "; ".join(pending))
    return evidence


def mailbox_snapshot(root, name):
    result = {}
    for directory in (safe(root, ".lemurs/messages/outbox"), safe(root, f".lemurs/plans/{name}/messages")):
        directory.mkdir(parents=True, exist_ok=True)
        result[str(directory.relative_to(root)) + "/"] = ["directory", stat.S_IMODE(directory.stat().st_mode)]
        for path in sorted(directory.iterdir()):
            message(root, path)
            result[str(path.relative_to(root))] = [digest(read(root, path)), stat.S_IMODE(path.stat().st_mode)]
    return result


def audit(root, name, before_file):
    before = json.loads(Path(before_file).read_text())
    with mailbox(root):
        after = mailbox_snapshot(root, name)
        require(all(after.get(path) == value for path, value in before.items()), "protected mailbox evidence was modified or removed")
        for path in after.keys() - before.keys():
            item = message(root, path)
            own = local_address(root) if item["kind"] == "guidance" else identity(root)
            if path.startswith(".lemurs/messages/outbox/"):
                require(item["from_checkout"] == own and item["kind"] in ("message", "correction", "guidance", "reuse"), "unauthorized mailbox publication")
                if item["kind"] == "reuse":
                    require(item["from_plan"] == name and item["from_role"] == os.environ.get("LEMURS_MESSAGE_ROLE") == "maurice",
                            "reuse requires the producer plan's Maurice session")
                source = plan(root, item["from_plan"])
                require(source["metadata"]["created"] == item["from_created"], "invalid sender plan identity")
                if item["kind"] == "guidance":
                    require(item["session"].startswith(execution(root, item["from_plan"]).replace(":", "-") + "-"), "stale guidance execution")
                    continue
                other = peer(root, alias_for(root, item["to_checkout"]), item["to_checkout"])
                require(plan(other, item["to_plan"])["metadata"]["created"] == item["to_created"], "invalid recipient identity")
            else:
                require(item["to_checkout"] == own and item["to_plan"] == name, "invalid retained message recipient")
                other = root if item["kind"] == "guidance" else peer(root, alias_for(root, item["from_checkout"]), item["from_checkout"])
                require(read(root, path) == read(other, f".lemurs/messages/outbox/{Path(path).name}"), "retained evidence is not an exact published message")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("action")
    args, rest = parser.parse_known_args()
    root = args.root.resolve()
    action = args.action
    if action == "validate":
        supported_sources(root, rest[1], Path(rest[0]))
    elif action == "supported-sources":
        supported_sources(root, rest[0], Path(rest[1]) if len(rest) > 1 else None)
    elif action == "revision-safety":
        revision_safety(root, rest[0], rest[1], len(rest) > 2 and rest[2] == "autonomous")
    elif action == "connect":
        options = Parser(
            prog="lemurs config connect",
            usage="%(prog)s PATH --as PEER [--self-as LOCAL-ALIAS]",
            allow_abbrev=False,
        )
        options.add_argument("path")
        options.add_argument("--as", dest="alias", required=True)
        options.add_argument("--self-as", dest="own_alias", default=root.name)
        options = options.parse_args(rest)
        connect(root, options.alias, options.path, options.own_alias)
    elif action == "connections":
        usage(not rest, "connections accepts no arguments")
        items = connections(root)
        own = identity(root) if safe(root, ".lemurs/project.json").exists() else None
        require(own is not None or not items, "missing checkout identity; reconnect explicitly")
        print(f"This checkout: {own or 'uninitialized'} {root}")
        for alias, item in items.items():
            try:
                peer(root, alias)
                state = "connected"
            except (Invalid, OSError, ValueError) as error:
                state = str(error)
            print(f"{alias} {item['id']} {item['path']} [{state}]")
    elif action == "disconnect":
        usage(len(rest) == 1 and match(NAME, rest[0]), "usage: lemurs config disconnect PEER")
        with mailbox(root):
            require(rest[0] in connections(root), f"unknown connection: {rest[0]}")
            safe(root, f".lemurs/connections/{rest[0]}.json").unlink()
        print(f"Disconnected {rest[0]}; reciprocal delivery is disabled")
    elif action == "plans":
        usage(len(rest) == 1 or (len(rest) == 2 and rest[1] == "--all"), "usage: lemurs list-plans --connected PEER [--all]")
        other = peer(root, rest[0])
        result = subprocess.run(["bash", os.environ["LEMURS_COORD_BIN"], "list-plans", *rest[1:]], cwd=str(other))
        raise SystemExit(result.returncode)
    elif action == "guide":
        options = Parser(prog="lemurs messages guide")
        options.add_argument("plan")
        source = options.add_mutually_exclusive_group(required=True)
        source.add_argument("text", nargs="?")
        source.add_argument("--body-file")
        options = options.parse_args(rest)
        body = options.text
        if options.body_file:
            body = sys.stdin.read() if options.body_file == "-" else Path(options.body_file).read_text(encoding="utf-8")
        guide(root, options.plan, body)
    elif action == "authorize-reuse":
        usage(len(rest) == 2, "usage: lemurs messages authorize-reuse REVIEWED-MESSAGE-ID TARGET-PLAN")
        print(authorize_reuse(root, *rest))
    elif action in ("send", "reply"):
        options = Parser()
        if action == "send":
            options.add_argument("peer")
            options.add_argument("plan")
            options.add_argument("role", choices=ROLES)
        else:
            options.add_argument("message")
            options.add_argument("--correction", action="store_true")
        options.add_argument("--from-plan", default=os.environ.get("LEMURS_MESSAGE_PLAN"))
        options.add_argument("--from-role", choices=ROLES[:-1] + ("user",), default=os.environ.get("LEMURS_MESSAGE_ROLE", "user"))
        options.add_argument("--subject")
        options.add_argument("--body-file", required=True)
        options.add_argument("--evidence", action="append", default=[])
        options = options.parse_args(rest)
        reply_to = supersedes = "none"
        kind = "message"
        if action == "reply":
            _, original = find_message(root, options.message)
            inbound = original["to_checkout"] == identity(root)
            require(inbound or original["from_checkout"] == identity(root), "cannot reply to another project's conversation")
            options.peer = alias_for(root, original["from_checkout"] if inbound else original["to_checkout"])
            options.plan = original["from_plan"] if inbound else original["to_plan"]
            options.role = original["from_role"] if inbound else original["to_role"]
            if options.role == "user":
                options.role = "all"
            options.from_plan = options.from_plan or (original["to_plan"] if inbound else original["from_plan"])
            require(options.from_plan == (original["to_plan"] if inbound else original["from_plan"]), "reply sender must be the addressed plan")
            options.subject = options.subject or "Re: " + original["subject"]
            reply_to = options.message
            if options.correction:
                require(original["kind"] in ("spec", "reviewed") and options.evidence, "material corrections require an exact handoff and local evidence")
                kind, supersedes = "correction", options.message
        require(options.from_plan and options.subject and "\n" not in options.subject, "send requires a sender plan and a single-line subject")
        for key, value in (("PLAN", options.from_plan), ("ROLE", options.from_role)):
            require(not os.environ.get("LEMURS_MESSAGE_" + key) or os.environ["LEMURS_MESSAGE_" + key] == value, f"message sender {key.lower()} must match this session")
        other = peer(root, options.peer)
        body = sys.stdin.read(LIMIT) if options.body_file == "-" else Path(options.body_file).read_text(encoding="utf-8")
        require(body.strip(), "message body is empty")
        record = new_record(root, options.from_plan, options.from_role, other, options.plan, options.role, options.subject, body, options.evidence, kind, reply_to, supersedes)
        with mailbox(root):
            print(publish_record(root, record))
    elif action in ("inbox", "context"):
        summary = action == "context" or "--summary" in rest
        if action == "inbox" and summary:
            rest.remove("--summary")
        usage(1 <= len(rest) <= 2, "usage: lemurs messages inbox PLAN [maurice|mort|julien|clover|all] [--summary]")
        name, role = rest[0], rest[1] if len(rest) > 1 else "all"
        usage(role in ROLES, "invalid recipient role")
        items = collect(root, name)
        for path, item in items:
            attention = role == "all" or item["to_role"] in (role, "all")
            print(f"\n--- {'Attention' if attention else 'Retained plan evidence'}: {path.stem} ---\n{render(item, summary)}")
            if summary:
                print(f"Retained file: {path}")
        if action == "context":
            guidance_history(root, name, [path.stem for path, item in items if item["kind"] == "guidance"])
    elif action == "show":
        usage(len(rest) == 1, "usage: lemurs messages show MESSAGE-ID")
        if match(MESSAGE_ID, rest[0]) and safe(root, f"{REQUESTS}/{rest[0]}.md").exists():
            item = unplanned(root, rest[0])
            header = ["Kind: unplanned request", f"Sent: {item['sent']}", f"State: {closure_label(item['closed'])}", *provenance_lines(item)]
            owner = claimants(root).get(rest[0]) if item["closed"] is None else None
            header += [f"Claimed by: {owner} (adopted when that plan is approved)"] if owner else []
            print(f"# {item['subject']}\n\n" + "\n".join(header) + f"\n\n{item['body']}")
            return
        _, item = find_message(root, rest[0])
        print(render(item))
    elif action == "request":
        options = Parser(prog="lemurs messages request")
        source = options.add_mutually_exclusive_group(required=True)
        source.add_argument("text", nargs="?")
        source.add_argument("--body-file")
        options.add_argument("--subject")
        options.add_argument("--source", action="append", default=[])
        options.add_argument("--source-label")
        options.add_argument("--json", action="store_true")
        options = options.parse_args(rest)
        body = options.text
        if options.body_file:
            body = sys.stdin.read(LIMIT) if options.body_file == "-" else Path(options.body_file).read_text(encoding="utf-8")
        label = options.source_label.strip() if options.source_label is not None else None
        identifier, subject = request(root, body, options.subject, options.source, label)
        if options.json:
            print(json.dumps({"interface": int(os.environ["LEMURS_INTERFACE"]), "id": identifier, "subject": subject, "state": "open"}, ensure_ascii=False))
        else:
            print(identifier, "queued")
    elif action == "requests":
        usage(rest == ["--count"] or (len(set(rest)) == len(rest) and set(rest) <= {"--all", "--json"}), "usage: lemurs messages requests [--all] [--json]")
        items = requests(root, "--all" in rest)
        if rest == ["--count"]:
            print(len(items))
            return
        owners = claimants(root)
        claimed = {identifier: owners.get(identifier) if item["closed"] is None else None for identifier, item in items}
        if "--json" in rest:
            listing = [{"id": identifier, "subject": item["subject"], "created_at": item["sent"], "sources": item.get("sources", []),
                        "source_label": item.get("source_label"), "state": item["closed"]["state"] if item["closed"] else "open",
                        "plan": (item["closed"] or {}).get("plan"), "reason": (item["closed"] or {}).get("reason"),
                        "claimed_by": claimed[identifier]} for identifier, item in items]
            print(json.dumps({"interface": int(os.environ["LEMURS_INTERFACE"]), "requests": listing}, ensure_ascii=False))
            return
        for identifier, item in items:
            state = f"  [{closure_label(item['closed'])}]" if "--all" in rest else ""
            state += f"  [claimed by {claimed[identifier]}]" if claimed[identifier] else ""
            print(f"{identifier}  {item['sent']}  {item['subject']}{state}")
            for line in provenance_lines(item):
                print("    " + line)
    elif action == "adopt":
        usage(len(rest) == 2, "usage: lemurs messages adopt REQUEST-ID PLAN")
        if approval_pending(root, rest[1]):
            claim(root, rest[1], [rest[0]])
        else:
            close_request(root, rest[0], {"state": "adopted", "plan": rest[1], "plan_created": plan(root, rest[1])["metadata"]["created"]})
    elif action == "claim-check":
        claimable(root, rest[0], rest[1:])
    elif action == "claim":
        claim(root, rest[0], rest[1:])
    elif action == "adopt-claims":
        adopt_claims(root, rest[0])
    elif action == "claimed":
        claimed_context(root, rest[0])
    elif action == "open-requests":
        owners = claimants(root)
        print(" ".join(identifier for identifier, _ in requests(root) if owners.get(identifier, rest[0]) == rest[0]))
    elif action == "dismiss":
        options = Parser(prog="lemurs messages dismiss")
        options.add_argument("request")
        options.add_argument("--reason", required=True)
        options = options.parse_args(rest)
        require(options.reason.strip() and "\n" not in options.reason, "dismiss requires a single-line reason")
        close_request(root, options.request, {"state": "dismissed", "reason": options.reason.strip()})
    elif action == "publish":
        publish_handoffs(root, rest[0], rest[1] if len(rest) > 1 else None, rest[2] if len(rest) > 2 else None)
    elif action == "prerequisites":
        print(prerequisite_context(root, rest[0], rest[1], digest_only=rest[2:] == ["--digest"]))
    elif action == "recovery-contract":
        print(recovery_contract(root, *rest))
    elif action == "check":
        print(canonical(check(root, rest[0], rest[1])))
    elif action == "snapshot":
        with mailbox(root):
            print(canonical(mailbox_snapshot(root, rest[0])))
    elif action == "audit":
        audit(root, rest[0], rest[1])
    else:
        raise Invalid(f"unknown coordination command: {action}")


if __name__ == "__main__":
    # Delivery imports coordination; share this module and its exception classes.
    sys.modules["coordination"] = sys.modules[__name__]
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(130))
    try:
        main()
    except Superseded as error:
        print(error)
        sys.exit(3)
    except (Invalid, OSError, ValueError, KeyError, TypeError, IndexError) as error:
        print(f"lemurs: coordination: {error}", file=sys.stderr)
        sys.exit(64 if isinstance(error, Usage) else 2 if isinstance(error, Pending) else 1)
