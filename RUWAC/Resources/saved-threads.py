"""Saved-thread metadata and explicit resume for the authenticated SSH account."""

import fcntl
import json
import os
import re
import shutil
import sqlite3
import stat
import subprocess
import sys
import time
import uuid
from contextlib import ExitStack, closing, contextmanager
from pathlib import Path


PAGE_SIZE = 100
MAX_OFFSET = 100_000
CODEX_TITLE_BYTES = 16 * 1024 * 1024
CODEX_META_BYTES = 65_536
CODEX_INTERACTIVE = ("cli", "vscode", "exec", "appServer", "mcp")
REQUEST_LIMIT = 16_384
REPLY_LIMIT = 1_048_576
START = time.monotonic()
THREAD_ID = re.compile(r"[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}")
SESSION_ID = re.compile(r"session_[0-9a-fA-F]{32}")
PANE_ID = re.compile(r"pane_[0-9a-fA-F]{32}")


class Refusal(Exception):
    pass


def check_time():
    if time.monotonic() - START > 48:
        raise Refusal("BUSY")


def printable(value, limit):
    if not isinstance(value, str):
        return ""
    return "".join(char for char in value[:limit] if char.isprintable())


def row(thread_id, title, folder, updated, archived=False, internal=False, trusted=True):
    try:
        updated = int(updated or 0)
    except (ValueError, TypeError, OverflowError):
        updated = 0
    shown_folder = printable(folder, 2048)
    return {
        "id": thread_id,
        "title": printable(title, 240),
        "folder": shown_folder,
        "updated": max(0, min(updated, 253_402_300_799)),
        "archived": bool(archived),
        "internal_review": bool(internal),
        "resumable": trusted and not internal and shown_folder == folder and shown_folder.startswith("/"),
    }


def objects(lines):
    for line in lines:
        try:
            item = json.loads(line)
        except (ValueError, UnicodeError):
            continue
        if isinstance(item, dict):
            yield item


def codex_source(source):
    try:
        return json.loads(source) if source else None
    except (ValueError, TypeError):
        return source


def classify_codex_source(source):
    if isinstance(source, dict):
        subagent = source.get("subagent")
        review = (subagent == "review" or isinstance(subagent, dict) and subagent.get("other") == "guardian")
        return review, False
    return False, source in CODEX_INTERACTIVE


def rollout_source(home, filename, identity, folder):
    if not isinstance(filename, str) or not filename or len(filename) > 4096:
        return None
    path = Path(filename)
    try:
        relative = path.relative_to(home)
        if (len(relative.parts) < 2 or relative.parts[0] not in ("sessions", "archived_sessions")
                or ".." in relative.parts or not path.name.startswith("rollout-")
                or not path.name.endswith("-" + identity + ".jsonl")):
            return None
        with ExitStack() as stack:
            directory = os.open(home, os.O_RDONLY | os.O_DIRECTORY)
            stack.callback(os.close, directory)
            for part in relative.parts[:-1]:
                directory = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory)
                stack.callback(os.close, directory)
            descriptor = os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
            with os.fdopen(descriptor, "rb") as stream:
                info = os.fstat(stream.fileno())
                if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
                    return None
                line = stream.readline(CODEX_META_BYTES + 1)
        if len(line) > CODEX_META_BYTES or not line.endswith(b"\n"):
            return None
        event = json.loads(line)
    except (OSError, ValueError, UnicodeError):
        return None
    if isinstance(event, dict) and event.get("type") == "session_meta":
        metadata = event.get("payload")
        if isinstance(metadata, dict) and metadata.get("id") == identity and metadata.get("cwd") == folder:
            return metadata.get("source")
    return None


def matches_query(entry, query):
    return any(query in entry[field].casefold() for field in ("title", "folder", "id"))


def codex_titles(home):
    names = {}
    path = home / "session_index.jsonl"
    try:
        if path.is_symlink() or not path.is_file():
            return names
        with path.open("rb") as stream:
            size = os.fstat(stream.fileno()).st_size
            skip = max(0, size - CODEX_TITLE_BYTES)
            if skip:
                stream.seek(skip - 1)
                partial = stream.read(1) != b"\n"
            else:
                partial = False
            lines = stream.read(min(size, CODEX_TITLE_BYTES)).splitlines()
    except OSError:
        # The optional display-name index can rotate independently of the thread database.
        return names
    for entry in objects(lines[1:] if partial else lines):
        identity = entry.get("id")
        label = printable(entry.get("thread_name"), 240)
        if isinstance(identity, str) and label and THREAD_ID.fullmatch(identity):
            names[identity] = label
    return names


def codex_rows(identity=None, query="", offset=0, include_internal=True):
    home = Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex").expanduser().absolute()
    candidates = []
    for path in home.glob("state_*.sqlite"):
        match = re.fullmatch(r"state_(\d{1,12})\.sqlite", path.name)
        if match and not path.is_symlink() and path.is_file():
            candidates.append((int(match[1]), path))
    if not candidates:
        raise Refusal("CODEX_INDEX")
    _, path = max(candidates)
    try:
        connection = sqlite3.connect(path.absolute().as_uri() + "?mode=ro", uri=True, timeout=3)
    except sqlite3.Error:
        raise Refusal("CODEX_INDEX") from None
    with closing(connection):
        connection.execute("PRAGMA query_only=ON")
        columns = {entry[1] for entry in connection.execute("PRAGMA table_info(threads)")}
        if not {"id", "title", "cwd", "updated_at", "archived"}.issubset(columns):
            raise Refusal("CODEX_INDEX")
        source_col = "source" if "source" in columns else "NULL"
        name_col = "name" if "name" in columns else "NULL"
        rollout_col = "rollout_path" if "rollout_path" in columns else "NULL"
        statement = f"SELECT id, title, cwd, updated_at, archived, {source_col}, {name_col}, {rollout_col} FROM threads"
        if identity is None:
            statement += " ORDER BY updated_at DESC, id LIMIT 100001"
            params = ()
            names = codex_titles(home)
        else:
            statement += " WHERE id = ? LIMIT 2"
            params = (identity,)
            names = {}
        matched = 0
        for index, (tid, title, folder, updated, archived, source, name, rollout) in enumerate(connection.execute(statement, params)):
            check_time()
            if index >= MAX_OFFSET:
                raise Refusal("LIMIT")
            if not isinstance(tid, str) or not THREAD_ID.fullmatch(tid):
                continue
            entry = row(tid, names.get(tid) or name or title, folder, updated, archived, trusted=False)
            if query and not matches_query(entry, query):
                continue
            source = codex_source(source)
            internal, trusted = classify_codex_source(source)
            if internal and not include_internal:
                continue
            # Page the index before opening files. A review discovered only in a
            # rollout occupies its slot so subsequent offsets need no earlier files.
            if source is None and rollout and offset <= matched < offset + PAGE_SIZE:
                source = rollout_source(home, rollout, tid, folder)
                internal, trusted = classify_codex_source(source)
            matched += 1
            entry["internal_review"] = internal
            entry["resumable"] = trusted and entry["folder"] == folder and entry["folder"].startswith("/")
            yield entry


def claude_index(project):
    path = project / "sessions-index.json"
    try:
        if path.is_symlink() or not path.is_file():
            return {}
        with path.open("rb") as stream:
            raw = stream.read(16 * 1024 * 1024 + 1)
        if len(raw) > 16 * 1024 * 1024:
            return {}
        index = json.loads(raw)
        entries = index.get("entries", []) if isinstance(index, dict) else []
        return {entry["sessionId"]: entry for entry in entries if isinstance(entry, dict)
                and isinstance(entry.get("sessionId"), str)}
    except (OSError, ValueError, UnicodeError, TypeError):
        return {}


def claude_metadata(path, index, remaining):
    title = index.get("customTitle") or index.get("summary")
    folder = index.get("projectPath")
    nested = index.get("isSidechain") is True
    trusted = index.get("isSidechain") is False
    if remaining[0] > 0:
        with path.open("rb") as stream:
            size = os.fstat(stream.fileno()).st_size
            budget = min(size, remaining[0], 131_072)
            if budget == size:
                data = stream.read(size)
                remaining[0] -= len(data)
                lines = data.splitlines()
            else:
                head = stream.read(min(65_536, budget))
                remaining[0] -= len(head)
                lines = head.splitlines()
                if not head.endswith(b"\n"):
                    lines = lines[:-1]
                tail_size = budget - len(head)
                if tail_size:
                    stream.seek(size - tail_size)
                    tail = stream.read(tail_size)
                    remaining[0] -= len(tail)
                    # The first byte provides boundary context for the rest of the tail.
                    tail_lines = tail[1:].splitlines()
                    lines.extend(tail_lines if tail.startswith(b"\n") else tail_lines[1:])
        for entry in objects(lines):
            if entry.get("sessionId") not in (None, path.stem):
                continue
            nested = nested or entry.get("isSidechain") is True
            trusted = trusted or entry.get("isSidechain") is False
            if isinstance(entry.get("cwd"), str):
                folder = entry["cwd"]
                trusted = True
            if entry.get("type") == "custom-title" and isinstance(entry.get("customTitle"), str):
                title = entry["customTitle"]
            elif not title and entry.get("type") == "summary":
                title = entry.get("summary")
    if nested:
        return None
    return row(path.stem, title or "Claude " + path.stem[:8], folder, path.stat().st_mtime, trusted=trusted)


def claude_rows(identity=None):
    root = Path(os.environ.get("CLAUDE_CONFIG_DIR") or Path.home() / ".claude").expanduser() / "projects"
    if not root.is_dir():
        return [], None
    remaining = [128 * 1024 * 1024]
    entries = {}
    count = 0
    warning = None
    for project in root.iterdir():
        check_time()
        if project.is_symlink() or not project.is_dir():
            continue
        index = None
        paths = project.glob("*.jsonl") if identity is None else [project / (identity + ".jsonl")]
        for path in paths:
            check_time()
            if path.is_symlink() or not path.is_file() or not THREAD_ID.fullmatch(path.stem):
                continue
            count += 1
            if count > MAX_OFFSET:
                raise Refusal("LIMIT")
            if index is None:
                index = claude_index(project)
            try:
                entry = claude_metadata(path, index.get(path.stem, {}), remaining)
            except OSError:
                warning = "Some Claude metadata was unavailable."
                continue
            if entry is None:
                continue
            previous = entries.get(path.stem)
            if previous is not None:
                if identity is not None:
                    raise Refusal("AMBIGUOUS")
                entry = max((previous, entry), key=lambda item: item["updated"])
                entry["resumable"] = False
            entries[path.stem] = entry
    if not remaining[0]:
        warning = "Some Claude metadata was outside the scan limit."
    return sorted(entries.values(), key=lambda item: (-item["updated"], item["id"])), warning


def folder_identity(path):
    try:
        info = os.stat(path)
    except (ValueError, OSError):
        return None
    if stat.S_ISDIR(info.st_mode):
        return f"{info.st_dev}:{info.st_ino}"
    return None


def listing(options, provider):
    query = options.get("query", "")
    offset = options.get("offset", 0)
    include_internal = options.get("include_internal", False)
    if not isinstance(query, str) or len(query) > 200 or type(offset) is not int or not 0 <= offset <= MAX_OFFSET:
        raise Refusal("INVALID")
    if type(include_internal) is not bool:
        raise Refusal("INVALID")
    query = query.casefold()
    if provider == "claude":
        rows, warning = claude_rows()
        rows = (entry for entry in rows if matches_query(entry, query))
    else:
        rows = codex_rows(query=query, offset=offset, include_internal=include_internal)
        warning = None
    result = []
    for index, entry in enumerate(rows):
        if index < offset:
            continue
        if index == offset + PAGE_SIZE:
            return {"threads": result, "next_offset": offset + PAGE_SIZE, "warning": warning}
        if entry["internal_review"] and not include_internal:
            continue
        if entry["resumable"]:
            entry["folder_identity"] = folder_identity(entry["folder"])
            entry["resumable"] = entry["folder_identity"] is not None
        result.append(entry)
    return {"threads": result, "next_offset": None, "warning": warning}


def daemon_command(options):
    executable = options.get("executable", "ruwac")
    socket = options.get("socket", "")
    if not isinstance(executable, str) or not re.fullmatch(r"[a-zA-Z0-9_./-]{1,512}", executable) or executable.startswith("-"):
        raise Refusal("INVALID")
    if not isinstance(socket, str) or len(socket) > 512 or any(ord(char) < 32 for char in socket):
        raise Refusal("INVALID")
    if executable == "ruwac":
        for candidate in (Path("/usr/bin/ruwac"), Path("/usr/local/bin/ruwac"), Path.home() / ".local/bin/ruwac"):
            if candidate.is_file() and os.access(candidate, os.X_OK):
                executable = str(candidate)
                break
    resolved = shutil.which(executable)
    if resolved is None:
        raise Refusal("DAEMON")
    return [resolved, *(["--socket", socket] if socket else []), "request"]


def rpc(command, method, params, operation=None):
    check_time()
    identity = str(uuid.uuid4())
    request = {"version": 0, "id": identity, "method": method, "params": params}
    if operation:
        request["idempotency_key"] = operation
    try:
        result = subprocess.run(command, input=json.dumps(request).encode(), stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, timeout=24, check=True)
        if len(result.stdout) > REPLY_LIMIT:
            raise ValueError()
        reply = json.loads(result.stdout)
        if reply.get("id") != identity or reply.get("version") != 0 or "error" in reply:
            raise ValueError()
        return reply["result"]
    except (subprocess.SubprocessError, OSError, ValueError, AttributeError, KeyError):
        raise Refusal("UNCONFIRMED" if operation else "DAEMON") from None


@contextmanager
def launch_lock(provider, identity):
    # Share the lock lineage with Android so the two clients do not launch the same thread together.
    directory = Path.home() / ".local" / "state" / "ruwac-mobile"
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    name = "thread-" + ("claude-" if provider == "claude" else "") + identity.lower() + ".lock"
    info = directory.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise Refusal("BUSY")
    dir_fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        try:
            flags = os.O_RDWR | os.O_NOFOLLOW
            try:
                fd = os.open(name, flags | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=dir_fd)
            except FileExistsError:
                fd = os.open(name, flags, dir_fd=dir_fd)
        except FileNotFoundError:
            raise Refusal("BUSY") from None
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077 or info.st_nlink != 1:
                raise Refusal("BUSY")
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise Refusal("BUSY") from None
            yield
        finally:
            os.close(fd)
    finally:
        os.close(dir_fd)


def valid_id(value, pattern):
    return isinstance(value, str) and pattern.fullmatch(value) is not None


def resume(options, provider):
    identity = options.get("thread_id")
    if not valid_id(identity, THREAD_ID):
        raise Refusal("INVALID")
    entries = claude_rows(identity)[0] if provider == "claude" else list(codex_rows(identity))
    if not entries:
        raise Refusal("UNAVAILABLE")
    if len(entries) != 1:
        raise Refusal("AMBIGUOUS")
    entry = entries[0]
    if entry["internal_review"]:
        raise Refusal("INTERNAL")
    folder = entry["folder"]
    reviewed = options.get("folder_identity")
    if (not entry["resumable"] or options.get("folder") != folder or not isinstance(reviewed, str)
            or folder_identity(folder) != reviewed):
        raise Refusal("FOLDER")
    command = daemon_command(options)
    name = f"{provider}-{identity}"
    family = re.compile(re.escape(name) + r"(?:-[a-f0-9]{8})?")
    with launch_lock(provider, identity):
        sessions = rpc(command, "session.list", {})
        matches = [session for session in sessions if family.fullmatch(session.get("name", ""))]
        live = []
        for session in matches:
            session_id = session.get("id")
            if not valid_id(session_id, SESSION_ID):
                raise Refusal("DAEMON")
            for pane in rpc(command, "pane.list", {"session": session_id}):
                if pane.get("ended") is False and pane.get("restored") is False and type(pane.get("pid")) is int and pane["pid"] > 0:
                    if not valid_id(pane.get("id"), PANE_ID):
                        raise Refusal("DAEMON")
                    live.append((session_id, pane["id"], pane["pid"]))
        if len(live) > 1:
            raise Refusal("AMBIGUOUS")
        if live:
            session_id, pane_id, live_pid = live[0]
            job = rpc(command, "job.query", {"pane": pane_id})
            if (job.get("session") != session_id or job.get("pane") != pane_id or job.get("pane_ended") is not False
                    or job.get("pid") != live_pid):
                raise Refusal("UNCONFIRMED")
            cwd = job.get("cwd")
            if not isinstance(cwd, str) or not os.path.isabs(cwd) or folder_identity(cwd) is None:
                raise Refusal("PANE_FOLDER")
            # An agent may work below its project root. Compare the physical directory identities.
            current = Path(os.path.realpath(cwd))
            if not any(folder_identity(path) == reviewed for path in (current, *current.parents)):
                raise Refusal("PANE_FOLDER")
            return {"session_id": session_id, "pane_id": pane_id, "created": False}
        if matches:
            name += "-" + uuid.uuid4().hex[:8]
        # Check the directory actually entered by the provider's login shell.
        check = """cd -P -- "$1" && [[ "$("$4" -c 'import os; info = os.stat("."); print(f"{info.st_dev}:{info.st_ino}")')" == "$3" ]] && """
        launch = check + ('exec codex resume "$2"' if provider == "codex" else 'exec claude --resume "$2"')
        argv = ["bash", "-lic", launch, "ruwac-phone-thread", folder, identity, reviewed, sys.executable]
        result = rpc(command, "session.create", {"name": name, "argv": argv}, options["id"])
        if not isinstance(result, dict):
            raise Refusal("UNCONFIRMED")
        session_id, pane_id = result.get("session"), result.get("pane")
        if not valid_id(session_id, SESSION_ID) or not valid_id(pane_id, PANE_ID):
            raise Refusal("UNCONFIRMED")
        return {"session_id": session_id, "pane_id": pane_id, "created": True}


def main():
    identity = None
    try:
        raw = sys.stdin.buffer.read(REQUEST_LIMIT + 1)
        if len(raw) > REQUEST_LIMIT:
            raise Refusal("INVALID")
        options = json.loads(raw)
        identity = options.get("id")
        provider = options.get("provider")
        if not valid_id(identity, THREAD_ID) or provider not in ("codex", "claude"):
            raise Refusal("INVALID")
        action = options.get("action")
        if action == "list":
            result = listing(options, provider)
        elif action == "resume":
            result = resume(options, provider)
        else:
            raise Refusal("INVALID")
        reply = {"id": identity, "result": result}
    except Refusal as error:
        reply = {"id": identity, "error": {"code": error.args[0]}}
    except (ValueError, TypeError, KeyError, AttributeError, OSError, sqlite3.Error):
        reply = {"id": identity, "error": {"code": "FAILED"}}
    payload = json.dumps(reply, ensure_ascii=False).encode()
    if len(payload) >= REPLY_LIMIT:
        payload = json.dumps({"id": identity, "error": {"code": "LIMIT"}}).encode()
    sys.stdout.buffer.write(payload + b"\n")


if __name__ == "__main__":
    main()
