#!/usr/bin/env python3
"""Synthetic provider indexes and a fake RUWAC CLI. Provider commands are recorded, never run."""

import fcntl
import json
import os
import shutil
import sqlite3
from contextlib import closing
import subprocess
import sys
import uuid
from contextlib import closing
from pathlib import Path


CODEX_ID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
CLAUDE_ID = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
REVIEW_ID = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
DUPLICATE_ID = "dddddddd-dddd-4ddd-8ddd-dddddddddddd"
ENDED_SESSION = "session_" + "e" * 32
PRIVATE_TEXT = "SYNTHETIC_PRIVATE_TRANSCRIPT_SHOULD_STAY_ON_HOST"


class ThreadFixture:
    def __init__(self, base):
        self.base = base.resolve()
        self.home = self.base / "thread-home"
        self.project = self.home / "Project O'Neil & team"
        self.project.mkdir(parents=True)
        self.state = self.base / "thread-sessions.json"
        self.executable = self.base / "fixture-ruwac"
        shutil.copyfile(Path(__file__), self.executable)
        self.executable.chmod(0o700)
        source = Path(__file__).resolve().parents[1] / "RUWAC" / "Resources" / "saved-threads.py"
        self.helper = self.base / "bundled-saved-threads.py"
        shutil.copyfile(source, self.helper)
        shell_quote = lambda value: "'" + value.replace("'", "'\\''") + "'"
        self.command = ("exec python3 -c " + shell_quote(self.helper.read_text())).encode()
        self.environment = {"HOME": str(self.home), "PATH": os.defpath, "RUWAC_THREAD_FIXTURE": str(self.base)}
        self.seed()

    def seed(self):
        codex = self.home / ".codex"
        codex.mkdir()
        archive = codex / "archived_sessions"
        archive.mkdir()
        rollout = archive / ("rollout-2026-12-06T09-00-00-" + CODEX_ID + ".jsonl")
        rollout.write_text(json.dumps({"type": "session_meta", "payload": {
            "id": CODEX_ID, "cwd": str(self.project), "source": "cli"}}) + "\n")
        with closing(sqlite3.connect(codex / "state_5.sqlite")) as db, db:
            db.execute("CREATE TABLE threads(id TEXT, title TEXT, cwd TEXT, updated_at INTEGER, archived INTEGER, source TEXT, rollout_path TEXT)")
            sample = [
                (CODEX_ID, "Original Codex label", str(self.project), 1_800_000_000, 1, None, str(rollout)),
                (REVIEW_ID, "Internal fixture review", str(self.project), 1_799_999_999, 0,
                 '{"subagent":{"other":"guardian"}}', None),
            ]
            sample += [(str(uuid.UUID(int=1000 + n)), f"Page fixture {n}", str(self.project),
                        1_799_990_000 - n, 0, '"cli"', None) for n in range(101)]
            db.executemany("INSERT INTO threads VALUES(?, ?, ?, ?, ?, ?, ?)", sample)
        (codex / "session_index.jsonl").write_text(json.dumps({"id": CODEX_ID, "thread_name": "Codex fixture thread"}) + "\n")
        for index in ("one", "two"):
            directory = self.home / ".claude" / "projects" / index
            directory.mkdir(parents=True)
            entries = [(DUPLICATE_ID, "Duplicate Claude session", False)]
            if index == "one":
                entries += [(CLAUDE_ID, "Claude fixture thread", False),
                            (str(uuid.UUID(int=20)), "Nested fixture conversation", True)]
            (directory / "sessions-index.json").write_text(json.dumps({"entries": [
                {"sessionId": identity, "customTitle": title, "projectPath": str(self.project),
                 "isSidechain": sidechain} for identity, title, sidechain in entries
            ]}))
            for identity, _, sidechain in entries:
                (directory / (identity + ".jsonl")).write_text(json.dumps({
                    "sessionId": identity, "cwd": str(self.project), "isSidechain": sidechain,
                    "type": "user", "message": PRIVATE_TEXT
                }) + "\n")
        self.state.write_text(json.dumps([{
            "session": ENDED_SESSION, "name": f"codex-{CODEX_ID}",
            "window": "window_" + "e" * 32, "pane": "pane_" + "e" * 32, "ended": True,
        }]))

    def run(self, body, audit):
        options = json.loads(body)
        if options.get("action") == "resume":
            assert options["executable"] == "/fixture/ruwac"
            assert options["socket"] == "/fixture/socket path"
            options["executable"] = str(self.executable)
        result = subprocess.run([sys.executable, self.helper], input=json.dumps(options).encode(),
                                capture_output=True, timeout=55, env=self.environment, check=True)
        assert PRIVATE_TEXT.encode() not in result.stdout
        reply = json.loads(result.stdout)
        error = reply.get("error", {}).get("code")
        audit("thread_request", action=options["action"], provider=options["provider"],
              error=error, created=reply.get("result", {}).get("created"))
        return result.stdout.removesuffix(b"\n")

    def read(self, method, params):
        with self.state.open() as stream:
            fcntl.flock(stream, fcntl.LOCK_SH)
            state = json.load(stream)
        if method == "session.list":
            return [{"id": item["session"], "name": item["name"]} for item in state]
        for item in state:
            if method == "window.list" and params.get("session") == item["session"]:
                return [{"id": item["window"], "name": "Thread Fixture", "panes": [item["pane"]]}]
            if method == "pane.list" and params.get("session") == item["session"]:
                return [pane_row(item)]
            if method == "pane.capture" and params.get("pane") == item["pane"]:
                return {"pane": item["pane"], "text": "Resumed fixture output", "ended": item["ended"],
                        "buffer": "active", "format": params.get("format", "plain")}
            if method == "job.query" and params.get("pane") == item["pane"]:
                return {"session": item["session"], "window": item["window"], "pane": item["pane"],
                        "pid": 920, "started_ms": 99, "phase": "running", "pane_ended": item["ended"],
                        "foreground": {"pid": 921, "command": "fixture"}}
        return None


def pane_row(item):
    return {"id": item["pane"], "window": item["window"], "ended": item["ended"],
            "restored": False, "pid": None if item["ended"] else 920}


def run_daemon():
    assert sys.argv[1:] == ["--socket", "/fixture/socket path", "request"]
    directory = Path(os.environ["RUWAC_THREAD_FIXTURE"])
    query = json.load(sys.stdin)
    method, params = query["method"], query["params"]
    assert query["version"] == 0
    with (directory / "thread-sessions.json").open("r+") as stream:
        fcntl.flock(stream, fcntl.LOCK_EX)
        state = json.load(stream)
        if method == "session.list":
            result = [{"id": entry["session"], "name": entry["name"]} for entry in state]
        elif method == "pane.list":
            result = [pane_row(item) for item in state if item["session"] == params["session"]]
        elif method == "job.query":
            entry, = [item for item in state if item["pane"] == params["pane"]]
            result = dict(session=entry["session"], pane=entry["pane"], pid=920,
                          pane_ended=entry["ended"], cwd=entry["cwd"])
        else:
            assert method == "session.create"
            assert set(params) == {"name", "argv"}
            uuid.UUID(query["idempotency_key"])
            helper, login, script, label, folder, identity, reviewed, interpreter = params["argv"]
            assert (helper, login, label) == ("bash", "-lic", "ruwac-phone-thread")
            assert folder == str(directory / "thread-home" / "Project O'Neil & team")
            info = Path(folder).stat()
            assert Path(interpreter).resolve() == Path(sys.executable).resolve()
            assert reviewed == f"{info.st_dev}:{info.st_ino}"
            check = """cd -P -- "$1" && [[ "$("$4" -c 'import os; info = os.stat("."); print(f"{info.st_dev}:{info.st_ino}")')" == "$3" ]] && """
            expected = {CODEX_ID: (check + 'exec codex resume "$2"', "codex"),
                        CLAUDE_ID: (check + 'exec claude --resume "$2"', "claude")}
            assert script == expected[identity][0]
            assert params["name"].startswith(f"{expected[identity][1]}-{identity}")
            assert not any(item["name"] == params["name"] for item in state)
            entry = {key: key + "_" + uuid.uuid4().hex for key in ("session", "window", "pane")}
            state.append(dict(entry, ended=False, name=params["name"], cwd=folder))
            stream.seek(0)
            json.dump(state, stream)
            stream.truncate()
            result = entry
            with (directory / "thread-launches.jsonl").open("a") as audit:
                print(json.dumps({"provider": expected[identity][1], "thread": identity, "argv": params["argv"]}), file=audit)
    print(json.dumps({"version": 0, "id": query["id"], "result": result}))


if __name__ == "__main__":
    run_daemon()
