"""Read-only reviewer snapshots, without a process per filesystem entry."""
import fnmatch
import hashlib
import json
import os
from pathlib import Path
import stat
import sys


def entry(path):
    info = path.lstat()
    mode = stat.S_IMODE(info.st_mode)
    if stat.S_ISLNK(info.st_mode):
        value = ['link', os.readlink(path)]
    elif stat.S_ISREG(info.st_mode):
        value = ['file', hashlib.sha256(path.read_bytes()).hexdigest()]
    elif stat.S_ISDIR(info.st_mode):
        value = ['directory']
    else:
        raise ValueError(f'unsupported artifact: {path}')
    return [str(path), mode, value]


def capture(root, selected, parent, excluded):
    records = []
    plans = root / '.lemurs/plans'
    def visit(path):
        if any(fnmatch.fnmatchcase(str(path), pattern) for pattern in excluded if pattern):
            return
        if path.parent == plans and path not in (selected, parent):
            return
        value = entry(path)
        if path == root / '.lemurs/config' and value[2][0] == 'file':
            # A delegation the user set with `config set` may change meanwhile; any other value is audited.
            kept = b''.join(line for line in path.read_bytes().splitlines(True) if not line.startswith(b'approval_delegation='))
            value[2][1] = hashlib.sha256(kept + b'\0' + os.environ.get('LEMURS_UNCONFIRMED_DELEGATION', '').encode()).hexdigest()
        records.append(value)
        if value[2] == ['directory']:
            for child in path.iterdir():
                visit(child)
    visit(root / '.lemurs')
    return sorted(records, key=lambda item: os.fsencode(item[0]))


if __name__ == '__main__':
    operation, directory, *args = sys.argv[1:]
    root = Path(directory)
    if operation == 'control':
        selected, parent, *excluded = args
        records = capture(root, Path(selected), Path(parent), excluded)
    else:
        paths, temporary, output = args
        records = [entry(root / os.fsdecode(raw)) for raw in Path(paths).read_bytes().split(b'\0')
                   if raw and not str(root / os.fsdecode(raw)).startswith(temporary + '/')
                   and str(root / os.fsdecode(raw)) != output]
    print(json.dumps(records, ensure_ascii=True, separators=(',', ':')))
