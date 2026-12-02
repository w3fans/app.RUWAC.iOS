#!/usr/bin/env python3
"""Loopback SSH responder. An optional private daemon supplies read-only PTY observations."""

import argparse
import base64
import hashlib
import hmac
import io
import itertools
import json
import os
import re
import secrets
import socket
import threading
import uuid
import zlib
from pathlib import Path

import paramiko
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from relay_frames import event_frame, relay_request
from importlib.util import module_from_spec, spec_from_file_location
from thread_daemon_fixture import ThreadFixture
from live_ssh_pty import read_pty_request, reviewed_input_request

LIVE_PTY = None
REVIEWED_PANE = None


IMAGE_USERS = {"image-receipt", "image-bad-receipt", "image-lost-receipt", "image-queued", "image-queued-ui", "image-large"}
IMAGE_ROUTE = br"""if [ "${RUWAC_SOCKET+x}" = x ]; then printf '%s\000' "$RUWAC_SOCKET"; else exec '/fixture/ruwac' engine status --json; fi"""
IMAGE_STAGE = b"umask 077; exec mktemp -d /tmp/ruwac-ios-XXXXXXXXXX"
IMAGE_DIRECTORY = "/tmp/ruwac-ios-Abc123def4"
USERNAME = "fixture"
INTERACTIVE = {"interactive", "changed-target", "lost-paste", "reconnect", "threads", "threads-ui", "threads-loss",
               "dictation-target"}
EXECUTABLE = "/fixture/ruwac"
SOCKET = "/fixture/socket path"
COMMAND = f"exec '{EXECUTABLE}' --socket '{SOCKET}' request".encode()
INTERACTIVE.add("changed-folder")
LIMIT = 1024 * 1024
SESSION_ID = "session_" + "1" * 32
BUILD_WINDOW = "window_" + "1" * 32
SHELL_WINDOW = "window_" + "2" * 32
ENDED_PANE = "pane_" + "1" * 32
RUNNING_PANE = "pane_" + "2" * 32
SHELL_PANE = "pane_" + "3" * 32
MOVED_PANE = "pane_" + "4" * 32
ORPHAN_PANE = "pane_" + "5" * 32
REMOVED_PANE = "pane_" + "6" * 32
PICKER_WINDOW = "window_" + "9" * 32
PICKER_PANE = "pane_" + "9" * 32

INTERACTIVE.add("output-events")

SESSIONS = [{"id": SESSION_ID, "name": "SSH fixture session", "size_policy": "legacy_minimum"}]
WINDOWS = [
    {"id": BUILD_WINDOW, "name": "SSH build window", "panes": [ENDED_PANE, RUNNING_PANE, REMOVED_PANE, MOVED_PANE]},
    {"id": SHELL_WINDOW, "name": "SSH shell window", "panes": [SHELL_PANE]},
]
# Rows are intentionally out of order. Two panes moved or were created after the window read.
PANES = [
    {"id": SHELL_PANE, "window": SHELL_WINDOW, "ended": False},
    {"id": RUNNING_PANE, "window": BUILD_WINDOW, "ended": False},
    {"id": ENDED_PANE, "window": BUILD_WINDOW, "ended": True},
    {"id": MOVED_PANE, "window": SHELL_WINDOW, "ended": False},
    {"id": ORPHAN_PANE, "window": BUILD_WINDOW, "ended": False},
]


PICKER_SESSIONS = {
    "session_" + "7" * 32: ("agents", "window_" + "7" * 32, "pane_" + "7" * 32),
    "session_" + "8" * 32: ("d", "window_" + "8" * 32, "pane_" + "8" * 32),
}


def picker_reply(method, params):
    if method == "session.list" and params == {}:
        return [{"id": SESSION_ID, "name": "a"}] + [
            {"id": session, "name": row[0]} for session, row in PICKER_SESSIONS.items()
        ]
    if (row := PICKER_SESSIONS.get(params.get("session"))) is not None:
        name, window, pane = row
        if method == "window.list":
            return [{"id": window, "name": f"{name} workspace", "panes": [pane]}]
        if method == "pane.list":
            return [{"id": pane, "window": window, "ended": False}]
    for session, (name, window, pane) in PICKER_SESSIONS.items():
        if params.get("pane") == pane and method == "pane.capture":
            return {"pane": pane, "text": f"{name} fixture output", "ended": False,
                    "buffer": "active", "format": params.get("format", "plain")}
    if method == "job.query" and params == {"pane": RUNNING_PANE}:
        return {"session": SESSION_ID, "window": BUILD_WINDOW, "pane": RUNNING_PANE,
                "pid": 401, "started_ms": 1234, "phase": "running", "pane_ended": False,
                "foreground": {"pid": 901, "command": "fixture-shell"}}
    return None


PHONE_KEY_HELPER = Path(__file__).resolve().parents[1] / "RUWAC/Resources/enroll-phone-key.py"
PHONE_KEY_ENROLL = (b"exec python3 -c '" + PHONE_KEY_HELPER.read_bytes().replace(b"'", b"'\\''") + b"'"
                    if PHONE_KEY_HELPER.is_file() else None)
PHONE_KEY_VERIFY = b"printf 'RUWAC_KEY_VERIFIED\\n'"
PHONE_KEY_ACCOUNT = "enroll-phone-key"
PACKAGE_HELPER = PHONE_KEY_HELPER.with_name("remote-ruwac-packages.py")
PACKAGE_COMMAND = (b"exec python3 -c '" + PACKAGE_HELPER.read_bytes().replace(b"'", b"'\\''") + b"'"
                   if PACKAGE_HELPER.is_file() else None)



DASHBOARD_USERS = {"dashboard-live", "dashboard-tabs", "dashboard-replaced", "dashboard-reconnect"}
INTERACTIVE.update(DASHBOARD_USERS)


class FixtureRuns:
    def __init__(self, path):
        self.path = path
        self.lock = threading.Lock()
        self.runs = {}

    def state(self, username, run_id):
        identity = (username, run_id)
        with self.lock:
            if identity not in self.runs:
                thread_fixture = None
                if username in {"threads", "threads-ui", "threads-loss"}:
                    directory = self.path / run_id if run_id else self.path
                    thread_fixture = ThreadFixture(directory / username)
                self.runs[identity] = Terminal(), thread_fixture
            return self.runs[identity]


class Fixture(paramiko.ServerInterface):
    def __init__(self, password, authorized_key, audit, runs, key_home):
        self.runs = runs
        self.terminal = None
        self.thread_fixture = None
        self.image_command = None
        self.password = password
        self.authorized_key = authorized_key
        self.key_home = key_home
        self.audit = audit
        self.username = ""
        self.commands = {}
        self.command_ready = threading.Condition()
        self.connection_id = str(uuid.uuid4())

    def get_allowed_auths(self, username):
        return "password,publickey"

    def bind(self, username, run_id):
        self.terminal, self.thread_fixture = self.runs.state(username, run_id)
        self.username = username

    def check_auth_password(self, username, password):
        username, separator, run_id = username.partition("@")
        if separator and not re.fullmatch(r"[a-fA-F0-9]{32}", run_id):
            self.audit("password", username=username, accepted=False)
            return paramiko.AUTH_FAILED
        allowed = username in {USERNAME, "refresh-ui", "picker-ui", "wrong-pin", "oversized", "wrong-id", "legacy", "wrong-pane", "connection-scope", "picker-launch", "shell-window", "package-fixture"} | INTERACTIVE | IMAGE_USERS
        if username == PHONE_KEY_ACCOUNT:
            allowed = self.key_home is not None
        if username == "live-paste":
            allowed = REVIEWED_PANE is not None
        if username == "live-pty":
            allowed = LIVE_PTY is not None
        accepted = allowed and hmac.compare_digest(password.encode(), self.password.encode())
        self.audit("password", username=username, accepted=accepted)
        if accepted:
            self.bind(username, run_id.lower())
        return paramiko.AUTH_SUCCESSFUL if accepted else paramiko.AUTH_FAILED

    def check_auth_publickey(self, username, key):
        accepted = username == USERNAME and self.authorized_key == key.get_base64()
        if username == PHONE_KEY_ACCOUNT and self.key_home is not None:
            authorized_file = self.key_home / ".ssh/authorized_keys"
            accepted = authorized_file.is_file() and any(
                entry.split()[:2] == ["ssh-ed25519", key.get_base64()]
                for entry in authorized_file.read_text().splitlines()
            )
        self.audit("publickey", username=username, accepted=accepted)
        if accepted:
            self.bind(username, "")
        return paramiko.AUTH_SUCCESSFUL if accepted else paramiko.AUTH_FAILED

    def check_channel_request(self, kind, channel_id):
        self.audit("channel", kind=kind, username=self.username)
        return paramiko.OPEN_SUCCEEDED if kind == "session" else paramiko.OPEN_FAILED_ADMINISTRATIVELY_PROHIBITED

    def check_channel_exec_request(self, channel, command):
        image_command = None
        if self.username in IMAGE_USERS and command in {IMAGE_ROUTE, IMAGE_STAGE, COMMAND.removesuffix(b"request") + b"image-receive"}:
            image_command = command
        thread_fixture = self.thread_fixture
        is_thread_command = thread_fixture is not None and command == thread_fixture.command
        event_id = relay_request(command, SOCKET) if self.username == "output-events" and command != COMMAND else None
        key_command = command if self.username == PHONE_KEY_ACCOUNT and command in {PHONE_KEY_ENROLL, PHONE_KEY_VERIFY} else None
        package_command = self.username == "package-fixture" and command == PACKAGE_COMMAND
        accepted = (command == COMMAND or is_thread_command or event_id is not None
                    or image_command is not None or key_command is not None or package_command)
        is_route_probe = False
        if not accepted and thread_fixture is not None:
            route_probe = (br"""if [ "${RUWAC_SOCKET+x}" = x ]; then printf '%s\000' "$RUWAC_SOCKET"; else """
                           + f"exec '{EXECUTABLE}' engine status --json; fi".encode())
            is_route_probe = command == route_probe
            accepted = is_route_probe
        self.audit("exec", accepted=accepted, username=self.username)
        if accepted:
            with self.command_ready:
                self.commands[channel.get_id()] = (is_thread_command, event_id, is_route_probe, image_command, key_command, package_command)
                self.command_ready.notify_all()
        return accepted


INTERACTIVE.update({"changed-after-paste", "lost-enter", "key-confirmation", "shell-window"})


class Terminal:
    def __init__(self):
        self.images = {}
        self.picker_receipt = None
        self.lock = threading.Lock()
        self.event_capture = threading.Event()
        self.event_closed = threading.Event()
        self.captures = {}
        self.dictation_commands = itertools.cycle(("agent-é", "agent-é", "agent-e\u0301"))
        self.jobs = {}
        self.entered = {}
        self.pasted = {}

    def stream_events(self, channel, ident):
        self.event_capture.clear()
        self.event_closed.clear()
        ack = event_frame({"version": 0, "id": ident, "result": {"subscribed": True, "revision": 4}})
        channel.sendall(ack[:2])
        channel.sendall(ack[2:])
        if not self.event_capture.wait(8):
            return
        event = {"version": 0, "event": "state.changed", "revision": 4}
        channel.sendall(event_frame(event) + event_frame(dict(event, revision=7)))
        channel.settimeout(8)
        if not channel.recv(1):
            self.event_closed.set()

    def request(self, method, params, username, operation):
        with self.lock:
            if method == "job.query":
                assert operation is None and params == {"pane": RUNNING_PANE}
                count = self.jobs.get(username, 0) + 1
                self.jobs[username] = count
                replaced = (username == "changed-target" and count > 1
                            or username == "changed-after-paste" and self.pasted.get(username, 0) > 0)
                return {"session": SESSION_ID, "window": BUILD_WINDOW, "pane": RUNNING_PANE,
                        "pid": 401, "started_ms": 1234, "phase": "running", "pane_ended": False,
                        "foreground": {"pid": 902 if replaced else 901,
                                       "command": "fixture-shell"}}
            match = re.fullmatch(r"([0-9a-fA-F-]{36})-(paste|enter|key)", operation or "")
            assert match and params.get("pane") == RUNNING_PANE
            uuid.UUID(match[1])
            if method == "pane.sendText":
                assert set(params) == {"pane", "text"}
                text = params["text"]
                if match[2] == "paste":
                    assert text.startswith("\x1b[200~") and text.endswith("\x1b[201~")
                    self.pasted[username] = self.pasted.get(username, 0) + 1
                else:
                    assert match[2] == "key" and text in {"\x1b[D", "\x1b[C", "\x1b[1;2D", "\x13", "n", "?"}
                if username == "lost-paste":
                    raise EOFError("simulated lost reply after accepting paste")
                return {"queued_bytes": len(text.encode())}
            assert method == "pane.sendKey" and match[2] in {"enter", "key"}
            assert set(params) == {"pane", "key"} and params["key"] in {"Enter", "Tab", "Escape", "Up", "Down", "CtrlC"}
            if params["key"] == "Enter":
                self.entered[username] = self.entered.get(username, 0) + 1
                if username == "lost-enter":
                    raise EOFError("simulated lost reply after accepting Enter")
            return {"queued": True}

    def receive_image(self, username):
        with self.lock:
            self.images[username] = self.images.get(username, 0) + 1

    def image_count(self, username):
        with self.lock:
            return self.images.get(username, 0)

    def capture(self, username):
        with self.lock:
            count = self.captures.get(username, 0) + 1
            self.captures[username] = count
            if username == "refresh-ui":
                return f"SSH running pane output\nRead-only capture {count}"
            if username == "output-events":
                self.event_capture.set()
                return "Event channel closed" if self.event_closed.is_set() else "Event channel active"
            if username == "reconnect" and count == 5:
                raise EOFError("simulated disconnection")
            return f"SSH running pane output\nLive tick {count}\nPaste receipts {self.pasted.get(username, 0)}\nEnter receipts {self.entered.get(username, 0)}"


def discovery_reply(query, username, audit, terminal, threads=None):
    if username == "live-paste":
        if LIVE_PTY is None or REVIEWED_PANE is None:
            raise ValueError("The reviewed input fixture is disabled")
        return reviewed_input_request(*LIVE_PTY, REVIEWED_PANE, query)
    if username == "live-pty":
        if LIVE_PTY is None:
            raise ValueError("The live PTY lane is disabled")
        return read_pty_request(*LIVE_PTY, query)
    method, params = query["method"], query["params"]
    if username in IMAGE_USERS and method in {"schema", "agent.probe", "job.query"}:
        assert query["version"] == 0
        if method == "schema":
            assert params == {}
            result = {"methods": ["pane.attachImage", "agent.probe"]}
        else:
            assert params == {"pane": RUNNING_PANE}
            if method == "agent.probe":
                result = {"pane": RUNNING_PANE, "selected": True, "process_detected": True,
                          "adapter": "codex", "foreground_pid": 901}
            else:
                assert method == "job.query"
                result = terminal.request(method, params, username, None)
        return {"version": 0, "id": query["id"], "result": result}, 0
    operation = query.get("idempotency_key")
    if username in {"picker-launch", "shell-window"} and method == "window.create":
        assert query["version"] == 0 and uuid.UUID(operation)
        if username == "picker-launch":
            assert params == {"session": SESSION_ID, "name": "Codex Resume", "argv": ["codex", "resume", "--all"]}
        else:
            assert params == {"session": SESSION_ID}
        with terminal.lock:
            assert terminal.picker_receipt in {None, operation}
            terminal.picker_receipt = operation
        audit("request", method=method, session=SESSION_ID, username=username)
        result = {"pane": PICKER_PANE, "window": PICKER_WINDOW, "pid": 909}
        return {"version": 0, "id": query["id"], "result": result}, 0
    if username in {"picker-launch", "shell-window"} and params.get("pane") == PICKER_PANE:
        assert terminal.picker_receipt
        assert method in {"job.query", "pane.capture"}
        audit("request", method=method, pane=PICKER_PANE, username=username)
        if method == "job.query":
            result = {"session": SESSION_ID, "window": PICKER_WINDOW, "pane": PICKER_PANE,
                      "pid": 909, "started_ms": 1234, "phase": "running", "pane_ended": False,
                      "foreground": {"pid": 909, "command": "codex" if username == "picker-launch" else "bash"}}
        else:
            result = {"pane": PICKER_PANE, "text": "Reviewed provider picker" if username == "picker-launch" else "Reviewed new shell", "ended": False,
                      "buffer": "active", "format": params.get("format", "plain")}
        return {"version": 0, "id": query["id"], "result": result}, 0
    if username == "shell-window" and method == "job.query" and params == {"pane": SHELL_PANE}:
        audit("request", method=method, pane=SHELL_PANE, username=username)
        result = {"session": SESSION_ID, "window": SHELL_WINDOW, "pane": SHELL_PANE,
                  "pid": 503, "started_ms": 1234, "phase": "running", "pane_ended": False,
                  "foreground": {"pid": 503, "command": "bash"}}
        return {"version": 0, "id": query["id"], "result": result}, 0
    if username == "picker-ui" and operation is None:
        result = picker_reply(method, params)
        if result is not None:
            audit("request", method=method, session=params.get("session"), pane=params.get("pane"), username=username)
            return {"version": 0, "id": query["id"], "result": result}, 0
    if threads is not None and method in {"window.list", "pane.list", "pane.capture", "job.query"}:
        result = threads.read(method, params)
        if result is not None:
            audit("request", method=method, username=username)
            return {"version": 0, "id": query["id"], "result": result}, 0
    if method in {"job.query", "pane.sendText", "pane.sendKey"}:
        expected = {"id", "version", "method", "params"}
        assert set(query) == (expected | ({"idempotency_key"} if operation else set()))
        assert type(query["version"]) is int and query["version"] == 0
        uuid.UUID(query["id"])
        audit("request", method=method, pane=params.get("pane"), username=username)
        if username in DASHBOARD_USERS:
            assert method == "job.query"
            job = terminal.request(method, params, username, operation)
            unchanged = username in {"dashboard-live", "dashboard-tabs"} or (
                username == "dashboard-reconnect" and terminal.jobs[username] % 2 == 1
            )
            job["foreground"]["command"] = "codex" if unchanged else "claude"
            return {"version": 0, "id": query["id"], "result": job}, 0
        if username not in INTERACTIVE:
            assert method == "job.query"
            return {"version": 0, "id": query["id"],
                    "error": {"code": "METHOD_NOT_FOUND", "message": "legacy fixture"}}, 1
        result = terminal.request(method, params, username, operation)
        if username == "dictation-target":
            assert method == "job.query"
            result["foreground"]["command"] = next(terminal.dictation_commands)
        return {"version": 0, "id": query["id"], "result": result}, 0

    assert set(query) == {"id", "version", "method", "params"}
    assert type(query["version"]) is int and query["version"] == 0
    uuid.UUID(query["id"])
    if method == "job.list":
        assert params == {"offset": 0, "limit": 32}
        audit("request", method=method, username=username)
        rows = [{"pane": pane, "window": BUILD_WINDOW, "window_name": "SSH build window",
                 "session": SESSION_ID, "session_name": "SSH fixture session", "pane_ended": ended,
                 "pid": 401, "started_ms": 1234,
                 "foreground": {"command": "codex", "pid": 901} if not ended else None}
                for pane, ended in [(RUNNING_PANE, False), (ENDED_PANE, True)]]
        return {"version": 0, "id": query["id"], "result": {"jobs": rows, "offset": 0, "total": 2,
                "next_offset": None, "membership": "stable"}}, 0
    if method == "session.list":
        assert params == {}
        session = None
    elif method == "pane.capture":
        pane = params.get("pane")
        assert re.fullmatch(r"pane_[0-9a-fA-F]{32}", pane)
        expected = {"pane": pane, "lines": 200, "buffer": "active"}
        if "format" in params:
            assert params["format"] in {"ansi", "plain"}
            expected["format"] = params["format"]
        assert params == expected
        audit("request", method=method, pane=pane, format=params.get("format"), username=username)
        reply = {"version": 0, "id": query["id"]}
        if pane not in {ENDED_PANE, RUNNING_PANE, SHELL_PANE}:
            reply["error"] = {"code": "STALE_ID", "message": "pane does not exist"}
            return reply, 1
        if username == "legacy" and params.get("format") == "ansi":
            reply["error"] = {"code": "INVALID_PARAMS", "message": "unsupported format"}
            return reply, 1
        ended = pane == ENDED_PANE
        text = "SSH saved pane output" if ended else "SSH running pane output"
        if pane == RUNNING_PANE and username in IMAGE_USERS:
            text = str(terminal.image_count(username))
        if pane == RUNNING_PANE and (username in INTERACTIVE or username == "refresh-ui"):
            text = terminal.capture(username)
        format = params.get("format", "plain")
        if format == "ansi":
            text = "\033[32m" + text + "\033[0m"
        reply["result"] = {
            "pane": SHELL_PANE if username == "wrong-pane" else pane,
            "ended": ended, "text": text, "lines": len(text.splitlines()), "buffer": "active", "format": format,
        }
        return reply, 0
    else:
        assert method in {"window.list", "pane.list"} and isinstance(params, dict) and set(params) == {"session"}
        session = params["session"]
        assert re.fullmatch(r"session_[0-9a-fA-F]{32}", session)
    audit("request", method=method, session=session, username=username)

    reply = {"version": 0, "id": "wrong-id" if username == "wrong-id" else query["id"]}
    if session is not None and session != SESSION_ID:
        reply["error"] = {"code": "STALE_ID", "message": "session does not exist"}
        return reply, 1
    reply["result"] = {"session.list": SESSIONS, "window.list": WINDOWS, "pane.list": PANES}[method]
    if method == "session.list" and threads is not None:
        reply["result"] = SESSIONS + threads.read(method, params)
    if username == "oversized":
        reply["result"] = [{"id": SESSION_ID, "name": "x" * LIMIT}]
    return reply, 0


def serve_channel(channel, fixture, audit):
    terminal = fixture.terminal
    try:
        with channel:
            with fixture.command_ready:
                channel_id = channel.get_id()
                if not fixture.command_ready.wait_for(lambda: channel_id in fixture.commands, timeout=5):
                    return
                is_thread_command, event_id, is_route_probe, image_command, key_command, package_command = fixture.commands.pop(channel_id)
            if event_id is not None:
                terminal.stream_events(channel, event_id)
                return
            channel.settimeout(5)
            limit = 4 * LIMIT if fixture.username == "image-large" and image_command not in {None, IMAGE_STAGE} else LIMIT
            with channel.makefile("rb") as incoming:
                body = incoming.read(limit + 1)
            assert len(body) <= limit
            if package_command:
                package = json.loads(body)
                assert set(package) == {"id", "operation"} and str(uuid.UUID(package["id"])) == package["id"]
                operation = package["operation"]
                assert operation in {"inspect", "maintain"}
                audit("package_request", username=fixture.username, operation=operation)
                result = {"supported": True, "installed": True, "managed": True} if operation == "inspect" else {
                    "status": "RUWAC packages are current (fixture).", "changed": False
                }
                channel.sendall(json.dumps({"id": package["id"], "result": result}).encode() + b"\n")
                channel.send_exit_status(0)
                return
            if key_command is not None:
                if key_command == PHONE_KEY_VERIFY:
                    assert not body
                    output = b"RUWAC_KEY_VERIFIED\n"
                else:
                    parsed = re.fullmatch(rb"ssh-ed25519 ([A-Za-z0-9+/]{68}) RUWAC\n", body)
                    assert parsed and fixture.key_home is not None
                    spec = spec_from_file_location("phone_key_enrollment", PHONE_KEY_HELPER)
                    module = module_from_spec(spec)
                    spec.loader.exec_module(module)
                    outcome = module.authorize(fixture.key_home, parsed.group(1))
                    audit("phone_key_enrollment", username=fixture.username, outcome=outcome)
                    output = (outcome + "\n").encode()
                channel.sendall(output)
                channel.send_exit_status(0)
                return
            if image_command == IMAGE_ROUTE:
                assert not body
                output = json.dumps({"version": 0, "result": {"machine": {"route_for_new_sessions": SOCKET}}}).encode()
                status = 0
            elif image_command == IMAGE_STAGE:
                assert not body
                output, status = IMAGE_DIRECTORY.encode(), 0
            elif image_command:
                size = int.from_bytes(body[:4], "big")
                assert 0 < size <= 8192
                header = json.loads(body[4:4 + size])
                png = body[4 + size:]
                assert png.startswith(b"\x89PNG\r\n\x1a\n") and hashlib.sha256(png).hexdigest() == header["sha256"]
                dimension = 1024 if fixture.username == "image-large" else 1
                assert header["bytes"] == len(png) and (header["width"], header["height"]) == (dimension, dimension)
                if fixture.username == "image-large":
                    assert png[16:24] == (1024).to_bytes(4, "big") * 2 and png[37:41] == b"IDAT"
                    end = 41 + int.from_bytes(png[33:37], "big")
                    assert zlib.decompress(png[41:end]) == (bytes(1) + bytes(range(256)) * 12) * 1024
                assert header["pane"] == RUNNING_PANE and header["foreground_pid"] == 901
                assert header["directory"] == IMAGE_DIRECTORY
                terminal.receive_image(fixture.username)
                if fixture.username == "image-lost-receipt":
                    raise EOFError("simulated lost image receipt after accepting PNG")
                receipt = {key: header[key] for key in ("pane", "sha256", "bytes", "width", "height")}
                receipt.update(path=IMAGE_DIRECTORY + "/" + "a" * 32 + ".png", adapter="codex", queued=True,
                               draft_attachment_observed=fixture.username not in {"image-queued", "image-queued-ui"}, consumed=False, submitted=False, file_mode=0o600,
                               directory_mode=0o700)
                if fixture.username == "image-bad-receipt":
                    receipt["pane"] = SHELL_PANE
                output, status = json.dumps({"version": 0, "id": header["id"], "result": receipt}).encode(), 0
            if image_command is not None:
                channel.sendall(output + b"\n")
                channel.send_exit_status(status)
                return
            threads = fixture.thread_fixture
            if is_route_probe:
                assert not body
                channel.sendall(SOCKET.encode() + bytes(1) + b"\n")
                channel.send_exit_status(0)
                return
            if not body:
                # A canceled SSH child may close stdin before writing its request.
                audit("empty_request_channel", username=fixture.username)
                return
            query = json.loads(body)
            if is_thread_command:
                assert threads is not None and len(body) <= 16_384
                output, status = threads.run(body, audit), 0
                if fixture.username == "threads-loss" and query["action"] == "resume":
                    return
            else:
                reply, status = discovery_reply(query, fixture.username, audit, terminal, threads)
                if fixture.username == "changed-folder" and isinstance(reply.get("result"), dict) and "foreground" in reply["result"]:
                    with terminal.lock:
                        count = terminal.jobs[fixture.username]
                    reply["result"]["foreground"]["cwd"] = "/fixture/Café" if count == 1 else "/fixture/Cafe\u0301"
                if fixture.username == "connection-scope" and query["method"] == "session.list":
                    reply["result"] = [dict(SESSIONS[0], name=fixture.connection_id)]
                output = json.dumps(reply).encode()
            channel.sendall(output + b"\n")
            channel.send_exit_status(status)
    except (EOFError, OSError, paramiko.SSHException):
        pass
    except (AssertionError, ValueError, TypeError, KeyError):
        audit("invalid_request")


def serve(client, host_key, password, authorized_key, audit, runs, key_home):
    transport = paramiko.Transport(client)
    try:
        transport.add_server_key(host_key)
        fixture = Fixture(password, authorized_key, audit, runs, key_home)
        transport.start_server(server=fixture)
        while transport.is_active():
            channel = transport.accept(1)
            if channel is None:
                continue
            threading.Thread(target=serve_channel, args=(channel, fixture, audit),
                             daemon=True).start()
    except (EOFError, OSError, paramiko.SSHException):
        # Probes and refused host keys intentionally close before opening a channel.
        pass
    except (AssertionError, ValueError, TypeError, KeyError):
        audit("invalid_request")
    finally:
        transport.close()
        client.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("state", type=Path, help="Private empty output directory for the fixture manifest and audit")
    parser.add_argument("--live-pty", nargs=2, type=Path, metavar=("BINARY", "SOCKET"),
                        help="Read session and pane state from the assigned disposable daemon")
    parser.add_argument("--reviewed-pane", help="Generated PTY A for the fixed acceptance payload")
    args = parser.parse_args()
    if args.reviewed_pane and (not args.live_pty or not re.fullmatch(r"pane_[0-9a-f]{32}", args.reviewed_pane)):
        parser.error("--reviewed-pane requires the generated live daemon and pane")
    global LIVE_PTY, REVIEWED_PANE
    LIVE_PTY = args.live_pty
    REVIEWED_PANE = args.reviewed_pane
    os.umask(0o077)
    args.state.mkdir(mode=0o700, parents=True, exist_ok=False)

    host_private = Ed25519PrivateKey.generate()
    host_pem = host_private.private_bytes(
        serialization.Encoding.PEM, serialization.PrivateFormat.OpenSSH, serialization.NoEncryption()
    )
    host_key = paramiko.Ed25519Key(file_obj=io.StringIO(host_pem.decode()))
    client_private = Ed25519PrivateKey.generate()
    client_seed = client_private.private_bytes(
        serialization.Encoding.Raw, serialization.PrivateFormat.Raw, serialization.NoEncryption()
    )
    authorized_key = client_private.public_key().public_bytes(
        serialization.Encoding.OpenSSH, serialization.PublicFormat.OpenSSH
    ).decode().split()[1]
    password = secrets.token_hex(12)
    fingerprint = base64.b64encode(hashlib.sha256(host_key.asbytes()).digest()).decode().rstrip("=")
    log_lock = threading.Lock()
    runs = FixtureRuns(args.state)
    key_home = args.state / "phone-key-account"
    key_home.mkdir(mode=0o700)

    def audit(event, **details):
        with log_lock, (args.state / "audit.jsonl").open("a") as handle:
            handle.write(json.dumps({"event": event, **details}) + "\n")

    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(8)
        manifest = {
            "port": listener.getsockname()[1],
            "fingerprint": "SHA256:" + fingerprint,
            "password": password,
            "clientSeed": base64.b64encode(client_seed).decode(),
            "authenticationScopes": True,
        }
        pending = args.state / "manifest.tmp"
        pending.write_text(json.dumps(manifest))
        pending.rename(args.state / "manifest.json")
        while True:
            client, _ = listener.accept()
            threading.Thread(
                target=serve, args=(client, host_key, password, authorized_key, audit, runs, key_home), daemon=True
            ).start()


if __name__ == "__main__":
    main()
