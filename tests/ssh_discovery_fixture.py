#!/usr/bin/env python3
"""Synthetic SSH responder for simulator and physical-device acceptance."""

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
from ipaddress import IPv4Address, IPv4Network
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
PHYSICAL_SPEECH_ACCOUNT = "physical-speech"
PRIVATE_LAN_NETWORKS = tuple(IPv4Network(network) for network in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))


IMAGE_USERS = {"image-receipt", "image-bad-receipt", "image-lost-receipt", "image-queued", "image-queued-ui", "image-submit-ui", "image-large"}
IMAGE_ROUTE = br"""if [ "${RUWAC_SOCKET+x}" = x ]; then printf '%s\000' "$RUWAC_SOCKET"; else exec '/fixture/ruwac' engine status --json; fi"""
IMAGE_STAGE = b"umask 077; exec mktemp -d /tmp/ruwac-ios-XXXXXXXXXX"
IMAGE_DIRECTORY = "/tmp/ruwac-ios-Abc123def4"
USERNAME = "fixture"
INTERACTIVE = {"interactive", "changed-target", "lost-paste", "reconnect", "threads", "threads-ui", "threads-loss",
               "dictation-target", "preferred-terminal-ui", "speech-target"}
EXECUTABLE = "/fixture/ruwac"
SOCKET = "/fixture/socket path"
COMMAND = f"exec '{EXECUTABLE}' --socket '{SOCKET}' request".encode()
DAEMON_STATUS_COMMAND = COMMAND.removesuffix(b"request") + b"engine status --json"
DAEMON_DEFAULT_REQUEST = f"exec '{EXECUTABLE}' request".encode()
DAEMON_DEFAULT_STATUS = f"exec '{EXECUTABLE}' engine status --json".encode()
DAEMON_START_USERS = {"daemon-start-ui", "daemon-default-start-ui"}
FIRST_SESSION_USERS = {"empty-session-ui", "empty-session-race-ui"}
DAEMON_START_COMMAND = COMMAND.removesuffix(b"request") + b"start"
INTERACTIVE.update({"changed-folder", "fullscreen-scroll", "fullscreen-input", "image-submit-ui"})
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
FIRST_SESSION_HELPER = PHONE_KEY_HELPER.with_name("open-first-session.py")
FIRST_SESSION_COMMAND = (b"exec python3 -c '" + FIRST_SESSION_HELPER.read_bytes().replace(b"'", b"'\\''") + b"'"
                         if FIRST_SESSION_HELPER.is_file() else None)
PACKAGE_HELPER = PHONE_KEY_HELPER.with_name("remote-ruwac-packages.py")
PACKAGE_COMMAND = (b"exec python3 -c '" + PACKAGE_HELPER.read_bytes().replace(b"'", b"'\\''") + b"'"
                   if PACKAGE_HELPER.is_file() else None)



DASHBOARD_USERS = {"dashboard-live", "dashboard-tabs", "dashboard-replaced", "dashboard-reconnect"}
PACKAGE_USERS = {"package-fixture", "debian-package-fixture", "fedora-updater-fixture", "fedora-check-fixture", "user-package-fixture", "user-source-fixture"}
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
        allowed = username in {USERNAME, PHYSICAL_SPEECH_ACCOUNT, "refresh-ui", "picker-ui", "picker-read-fault", "wrong-pin", "oversized", "wrong-id", "legacy", "wrong-pane", "connection-scope", "picker-launch", "shell-window"} | PACKAGE_USERS | INTERACTIVE | IMAGE_USERS | DAEMON_START_USERS | FIRST_SESSION_USERS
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
        package_command = self.username in PACKAGE_USERS and command == PACKAGE_COMMAND
        first_session = self.username in FIRST_SESSION_USERS and command == FIRST_SESSION_COMMAND
        status_command = DAEMON_DEFAULT_STATUS if self.username == "daemon-default-start-ui" else DAEMON_STATUS_COMMAND
        daemon_command = command if self.username in DAEMON_START_USERS and command in {status_command, DAEMON_START_COMMAND} else None
        allows_default_request = self.username in {"daemon-default-start-ui", "unresolved-input"} and command == DAEMON_DEFAULT_REQUEST
        accepted = (command == COMMAND or allows_default_request or is_thread_command or event_id is not None
                    or image_command is not None or key_command is not None or package_command or daemon_command is not None or first_session)
        is_route_probe = False
        if not accepted and thread_fixture is not None:
            route_probe = (br"""if [ "${RUWAC_SOCKET+x}" = x ]; then printf '%s\000' "$RUWAC_SOCKET"; else """
                           + f"exec '{EXECUTABLE}' engine status --json; fi".encode())
            is_route_probe = command == route_probe
            accepted = is_route_probe
        self.audit("exec", accepted=accepted, username=self.username)
        if accepted:
            with self.command_ready:
                self.commands[channel.get_id()] = (is_thread_command, event_id, is_route_probe, image_command, key_command, package_command, daemon_command, first_session)
                self.command_ready.notify_all()
        return accepted


INTERACTIVE.update({"changed-after-paste", "lost-enter", "key-confirmation", "shell-window", "terminal-choices", "unresolved-input"})


class Terminal:
    def __init__(self):
        self.images = {}
        self.picker_receipt = None
        self.rejected_picker_capture = False
        self.daemon_started = False
        self.first_session_visible = False
        self.highlighted_choice = 1
        self.chosen_option = False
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
                            or username == "speech-target" and count > 2
                            or username == "changed-after-paste" and self.pasted.get(username, 0) > 0)
                return {"session": SESSION_ID, "window": BUILD_WINDOW, "pane": RUNNING_PANE,
                        "pid": 401, "started_ms": 1234, "phase": "running", "pane_ended": False,
                        "foreground": {"pid": 902 if replaced else 901,
                                       "command": "codex" if username == "terminal-choices" else "fixture-shell"}}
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
                if username == "image-submit-ui":
                    assert self.images.get(username, 0) == 1
                if username == "lost-paste":
                    raise EOFError("simulated lost reply after accepting paste")
                return {"queued_bytes": len(text.encode())}
            assert method == "pane.sendKey" and match[2] in {"enter", "key"}
            assert set(params) == {"pane", "key"} and params["key"] in {"Enter", "Tab", "Escape", "Up", "Down", "CtrlC"}
            if username == "terminal-choices":
                if params["key"] == "Down":
                    self.highlighted_choice = min(3, self.highlighted_choice + 1)
                elif params["key"] == "Up":
                    self.highlighted_choice = max(1, self.highlighted_choice - 1)
                elif params["key"] == "Enter":
                    self.chosen_option = True
            if params["key"] == "Enter":
                if username == "image-submit-ui":
                    assert self.images.get(username, 0) == 1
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
            if username == "terminal-choices":
                if self.chosen_option:
                    return f"Selected fixture option {self.highlighted_choice}"
                titles = ["First fixture option", "Second fixture option", "Third fixture option"]
                rows = [f"{'❯' if number == self.highlighted_choice else ' '} {number}. {title}"
                        for number, title in enumerate(titles, 1)]
                return "Select a fixture option\n" + "\n".join(rows) + "\nEnter to confirm"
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
    if username == "preferred-terminal-ui" and method == "session.list":
        assert params == {} and query.get("idempotency_key") is None
        fallback = dict(SESSIONS[0], id="session_" + "7" * 32, name="first session")
        audit("request", method=method, username=username)
        return {"version": 0, "id": query["id"], "result": [fallback, dict(SESSIONS[0], name="a")]}, 0
    if username in FIRST_SESSION_USERS and method == "session.list":
        assert params == {} and query.get("idempotency_key") is None
        with terminal.lock:
            visible = terminal.first_session_visible
        audit("request", method=method, username=username)
        sessions = [dict(SESSIONS[0], name="a")] if visible else []
        return {"version": 0, "id": query["id"], "result": sessions}, 0
    if username in DAEMON_START_USERS and method == "session.list":
        with terminal.lock:
            started = terminal.daemon_started
        if not started:
            audit("daemon_stopped", username=username)
            return {}, 1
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
    if username in {PHYSICAL_SPEECH_ACCOUNT, "picker-ui", "picker-read-fault", "preferred-terminal-ui"} and operation is None:
        if username == "picker-read-fault" and method == "pane.capture" and params.get("pane") == "pane_" + "8" * 32:
            with terminal.lock:
                reject = not terminal.rejected_picker_capture
                terminal.rejected_picker_capture = True
            if reject:
                audit("pane_capture_rejected", username=username, pane=params["pane"])
                return {"version": 0, "id": query["id"],
                        "error": {"code": "STALE_ID", "message": "The reviewed pane is temporarily unavailable."}}, 1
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
        if username == "terminal-choices" and method == "pane.sendKey":
            audit("picker_key", username=username, key=params["key"])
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
            if username == "image-submit-ui":
                text += f"\nImage receipts {terminal.image_count(username)}"
            if username == "fullscreen-scroll":
                text = "\n".join(f"Historical terminal line {line}" for line in range(1, 91)) + "\n" + text
            if username == "speech-target":
                text += "\n" + "\n".join(f"Read aloud fixture line {line}." for line in range(1, 181))
        if pane == RUNNING_PANE and username == PHYSICAL_SPEECH_ACCOUNT:
            text += "\n" + "\n".join(f"Read aloud fixture line {line}." for line in range(1, 181))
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
                is_thread_command, event_id, is_route_probe, image_command, key_command, package_command, daemon_command, first_session = fixture.commands.pop(channel_id)
            if event_id is not None:
                terminal.stream_events(channel, event_id)
                return
            channel.settimeout(5)
            limit = 4 * LIMIT if fixture.username == "image-large" and image_command not in {None, IMAGE_STAGE} else LIMIT
            with channel.makefile("rb") as incoming:
                body = incoming.read(limit + 1)
            assert len(body) <= limit
            if first_session:
                request = json.loads(body)
                assert set(request) == {"id", "executable", "socket"}
                assert str(uuid.UUID(request["id"])) == request["id"].lower()
                assert request["executable"] == EXECUTABLE and request["socket"] == SOCKET
                with terminal.lock:
                    assert not terminal.first_session_visible
                    terminal.first_session_visible = True
                if fixture.username == "empty-session-race-ui":
                    result = {"existing": True}
                    audit("first_session_existing", username=fixture.username)
                else:
                    result = {"existing": False, "session": SESSION_ID}
                    audit("first_session_created", username=fixture.username, session=SESSION_ID)
                channel.sendall(json.dumps({"id": request["id"], "result": result}).encode() + b"\n")
                channel.send_exit_status(0)
                return
            if daemon_command is not None:
                assert not body
                if daemon_command in {DAEMON_STATUS_COMMAND, DAEMON_DEFAULT_STATUS}:
                    with terminal.lock:
                        running = terminal.daemon_started
                    result = {"installed_cli": "0.6.0", "socket": SOCKET, "running": running}
                    audit("daemon_status", username=fixture.username)
                else:
                    with terminal.lock:
                        assert not terminal.daemon_started
                        terminal.daemon_started = True
                    result = {"ready": True, "start_requested": True}
                    audit("daemon_start", username=fixture.username)
                channel.sendall(json.dumps({"version": 0, "result": result}).encode() + b"\n")
                channel.send_exit_status(0)
                return
            if package_command:
                package = json.loads(body)
                assert str(uuid.UUID(package["id"])) == package["id"]
                operation = package["operation"]
                if fixture.username in {"user-package-fixture", "user-source-fixture"}:
                    approved = {"tag": "v0.6.3", "commit": "3" * 40, "installed": None, "desktop": False}
                    if fixture.username == "user-package-fixture":
                        approved["digest"] = "4" * 64
                    else:
                        approved["delivery"] = "source-build"
                    if operation == "inspect":
                        assert set(package) == {"id", "operation"}
                        result = {"supported": True, "installed": False, "managed": False, "per_user_available": True}
                    elif operation == "inspect-user":
                        assert set(package) == {"id", "operation"}
                        result = {"supported": True, "installed": False, "managed": False, "user": approved}
                    else:
                        assert operation == "install" and set(package) == {"id", "operation", "user"}
                        assert package["user"] == approved
                        result = {"status": "Installed verified per-user RUWAC 0.6.3 (fixture).", "changed": True}
                elif fixture.username == "debian-package-fixture":
                    approved = {"tag": "v0.6.1", "commit": "1" * 40, "digest": "2" * 64}
                    if operation == "inspect":
                        assert set(package) == {"id", "operation"}
                        result = {"supported": True, "installed": False, "managed": False, "debian": approved}
                    else:
                        assert operation == "install" and set(package) == {"id", "operation", "debian"}
                        assert package["debian"] == approved
                        result = {"status": "Installed verified RUWAC Debian package 0.6.1-1 (fixture).", "changed": True}
                elif fixture.username == "fedora-check-fixture":
                    assert set(package) == {"id", "operation"} and operation in {"inspect", "inspect-fedora"}
                    if operation == "inspect":
                        result = {"supported": True, "installed": True, "managed": True,
                                  "fedora": {"installed": "0.6.13-1.fc44"}, "fedora_can_check_updates": True}
                    else:
                        result = {"packages": {"ruwac": "0.6.14-1.fc44", "ruwac-desktop": "1:0.6.14-1.fc44"}}
                elif fixture.username == "fedora-updater-fixture":
                    approved = {"installed": "0.6.2-1.fc44"}
                    if operation == "inspect":
                        assert set(package) == {"id", "operation"}
                        result = {"supported": True, "installed": True, "managed": True, "fedora": approved}
                    else:
                        assert operation == "maintain" and set(package) == {"id", "operation", "fedora"}
                        assert package["fedora"] == approved
                        result = {"status": "Updated RUWAC to 0.6.3-1.fc44 (fixture).", "changed": True}
                else:
                    assert set(package) == {"id", "operation"} and operation in {"inspect", "maintain"}
                    result = {"supported": True, "installed": True, "managed": True} if operation == "inspect" else {
                        "status": "RUWAC packages are current (fixture).", "changed": False
                    }
                audit("package_request", username=fixture.username, operation=operation)
                channel.sendall(json.dumps({"id": package["id"], "result": result}).encode() + b"\n")
                channel.send_exit_status(0)
                return
            if key_command is not None:
                if key_command == PHONE_KEY_VERIFY:
                    assert not body
                    output = b"RUWAC_KEY_VERIFIED\n"
                else:
                    parsed = re.fullmatch(rb"ssh-ed25519 ([A-Za-z0-9+/]{68}) ([A-Za-z0-9][A-Za-z0-9 ._@+\-]{0,63})\n", body)
                    assert parsed and fixture.key_home is not None
                    spec = spec_from_file_location("phone_key_enrollment", PHONE_KEY_HELPER)
                    module = module_from_spec(spec)
                    spec.loader.exec_module(module)
                    outcome = module.authorize(fixture.key_home, parsed.group(1), parsed.group(2))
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
                audit("image_received", username=fixture.username, pane=header["pane"])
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
    parser.add_argument("--physical-device", nargs=2, type=IPv4Address, metavar=("HOST_IP", "DEVICE_IP"),
                        help="Bind a private Wi-Fi address and accept one physical device IP")
    args = parser.parse_args()
    listen_ip = "127.0.0.1"
    device_ip = None
    if args.physical_device:
        host, device = args.physical_device
        if host == device or not all(any(ip in network for network in PRIVATE_LAN_NETWORKS) for ip in (host, device)):
            parser.error("--physical-device requires distinct private IPv4 addresses")
        if args.live_pty:
            parser.error("--physical-device uses synthetic panes and cannot be combined with --live-pty")
        listen_ip, device_ip = str(host), str(device)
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
        listener.bind((listen_ip, 0))
        listener.listen(8)
        manifest = {
            "port": listener.getsockname()[1],
            "fingerprint": "SHA256:" + fingerprint,
            "password": password,
            "clientSeed": base64.b64encode(client_seed).decode(),
            "authenticationScopes": True,
        }
        if device_ip is not None:
            host_catalog = {
                "schema": "ruwac.hosts.v1",
                "hosts": [{
                    "id": "physical-speech-fixture",
                    "name": "Speech acceptance fixture",
                    "hostname": listen_ip,
                    "port": manifest["port"],
                    "username": PHYSICAL_SPEECH_ACCOUNT,
                    "auth": "PASSWORD",
                    "fingerprint": manifest["fingerprint"],
                    "executable": EXECUTABLE,
                    "socket": SOCKET,
                }],
            }
            (args.state / "physical-host.json").write_text(json.dumps(host_catalog, indent=2) + "\n")
        pending = args.state / "manifest.tmp"
        pending.write_text(json.dumps(manifest))
        pending.rename(args.state / "manifest.json")
        while True:
            client, peer = listener.accept()
            if device_ip is not None and peer[0] != device_ip:
                client.close()
                continue
            threading.Thread(
                target=serve, args=(client, host_key, password, authorized_key, audit, runs, key_home), daemon=True
            ).start()


if __name__ == "__main__":
    main()
