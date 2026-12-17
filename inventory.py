"""PantiMal inventory. Run only through the scanner, under its existing lock."""
import hashlib
import json
import os
import re
import stat
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

# Walk one component at a time. Never execute site PHP or follow site-owned links.
DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


def field(header, label):
    match = re.search(rb"^[ \t/*#@]*" + label + rb":[ \t]*(.*)$", header, re.I | re.M)
    if not match:
        return ""
    return re.split(rb"\*/|\?>", match[1])[0].strip().decode("utf-8", "replace")


def inspect_header(parent, name, kind, identifier, items):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
    with os.fdopen(fd, "rb") as source:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError("unexpected file type")
        header = source.read(8192).replace(b"\r", b"\n")
    if field(header, kind.encode() + b" Name"):
        items[kind + " " + identifier] = field(header, b"Version") or "(unspecified)"


def collect(content, kind, items):
    root = os.open(kind + "s", DIRECTORY, dir_fd=content)
    try:
        for name in os.listdir(root):
            if name.startswith("."):
                continue
            mode = os.stat(name, dir_fd=root, follow_symlinks=False).st_mode
            if stat.S_ISLNK(mode):
                raise ValueError("linked inventory entry")
            if stat.S_ISDIR(mode):
                child = os.open(name, DIRECTORY, dir_fd=root)
                try:
                    for filename in os.listdir(child):
                        if filename.startswith("."):
                            continue
                        if kind == "plugin" and filename.endswith(".php"):
                            inspect_header(child, filename, kind, name + "/" + filename, items)
                        elif kind == "theme" and filename == "style.css":
                            inspect_header(child, filename, kind, name, items)
                finally:
                    os.close(child)
            elif kind == "plugin" and name.endswith(".php"):
                inspect_header(root, name, kind, name, items)
    finally:
        os.close(root)


def inventory(site):
    items = {}
    content = os.open(os.path.join(site, "wp-content"), DIRECTORY)
    try:
        for kind in ("plugin", "theme"):
            collect(content, kind, items)
    finally:
        os.close(content)
    return items


def changes(before, after):
    for key in sorted(before.keys() | after.keys()):
        label = json.dumps(key)
        if key not in before:
            yield f"added {label} {json.dumps(after[key])}"
        elif key not in after:
            yield f"removed {label} {json.dumps(before[key])}"
        elif before[key] != after[key]:
            yield f"version {label} {json.dumps(before[key])} -> {json.dumps(after[key])}"


def save(path, state):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as out:
        try:
            json.dump(state, out, sort_keys=True)
            out.flush()
            os.fsync(out.fileno())
            os.replace(out.name, path)
        finally:
            if os.path.exists(out.name):
                os.unlink(out.name)


def run(action, directory, docroot):
    if action not in ("scan", "preview", "ack"):
        raise ValueError("invalid inventory action")
    site = os.path.realpath(docroot)
    directory = Path(directory)
    if not directory.is_absolute() or os.path.commonpath([site, str(directory.resolve())]) == site:
        raise ValueError("unsafe state location")
    if action == "scan":
        directory.mkdir(mode=0o700, exist_ok=True)
    path = directory / (hashlib.sha256(os.fsencode(site)).hexdigest() + ".json")
    try:
        info = directory.lstat()
    except FileNotFoundError:
        if action != "preview":
            raise
    else:
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077:
            raise ValueError("unsafe state permissions")
    try:
        state = json.loads(path.read_text())
        if (state["site"] != site or not isinstance(state["items"], dict)
                or not isinstance(state["pending"], list)):
            raise ValueError("invalid state")
    except FileNotFoundError:
        if action == "ack":
            raise
        state = {"site": site, "pending": []}

    if action == "ack":
        state["pending"] = []
        save(path, state)
        return

    now = datetime.now(timezone.utc).isoformat(timespec="seconds")
    try:
        items = inventory(site)
    except (OSError, ValueError):
        # Keep both the last complete snapshot and any unsent alerts.
        print("incomplete read at " + now + " (check permissions, directories and links)")
        # Leave any pending changes queued until a complete read.
        return

    if "items" in state:
        for change in changes(state["items"], items):
            state["pending"].append(f"{change} between {state['time']} and {now}")
    else:
        print(f"BASELINE {len(items)} entries at {now} in {path.name}")
    state.update(items=items, time=now)
    if action == "scan":
        save(path, state)
    for message in state["pending"]:
        print("CHANGE " + message)


if __name__ == "__main__":
    try:
        run(*sys.argv[1:])
    except (OSError, ValueError, TypeError, KeyError) as error:
        sys.exit("Inventory failed: " + type(error).__name__)
