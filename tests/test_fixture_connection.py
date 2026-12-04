"""Exercise the synthetic SSH responder on a real loopback transport."""

import base64
import hashlib
import json
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import uuid

import paramiko

from ssh_discovery_fixture import COMMAND


class FixtureConnectionTests(unittest.TestCase):
    def test_channels_share_identity_only_on_the_same_transport(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory) / "run"
            fixture = Path(__file__).with_name("ssh_discovery_fixture.py")
            server = subprocess.Popen([sys.executable, fixture, state])
            try:
                manifest = state / "manifest.json"
                deadline = time.monotonic() + 10
                while not manifest.exists():
                    if server.poll() is not None or time.monotonic() >= deadline:
                        self.fail("SSH fixture failed to start")
                    time.sleep(0.05)
                settings = json.loads(manifest.read_text())
                identities = []
                for _ in range(2):
                    with socket.create_connection(("127.0.0.1", settings["port"]), timeout=5) as sock:
                        with paramiko.Transport(sock) as transport:
                            transport.start_client(timeout=5)
                            key = transport.get_remote_server_key().asbytes()
                            pin = base64.b64encode(hashlib.sha256(key).digest()).decode().rstrip("=")
                            self.assertEqual("SHA256:" + pin, settings["fingerprint"])
                            transport.auth_password("connection-scope", settings["password"])
                            first = self.session_name(transport)
                            self.assertEqual(self.session_name(transport), first)
                            identities.append(first)
                self.assertNotEqual(*identities)
            finally:
                server.terminate()
                server.wait(timeout=5)

    def test_physical_fixture_rejects_non_private_addresses_and_live_daemon(self):
        fixture = Path(__file__).with_name("ssh_discovery_fixture.py")
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory) / "run"
            cases = [
                (["0.0.0.0", "192.168.5.2"], "distinct private IPv4 addresses"),
                (["192.168.5.1", "127.0.0.1"], "distinct private IPv4 addresses"),
                (["192.168.5.1", "192.168.5.1"], "distinct private IPv4 addresses"),
                (["192.168.5.1", "192.168.5.2", "--live-pty", "/fixture/ruwac", "/fixture/socket"],
                 "cannot be combined with --live-pty"),
            ]
            for arguments, expected in cases:
                with self.subTest(arguments=arguments):
                    result = subprocess.run([sys.executable, fixture, state, "--physical-device", *arguments],
                                            timeout=10, capture_output=True, text=True)
                    self.assertEqual(result.returncode, 2)
                    self.assertIn(expected, result.stderr)
                    self.assertFalse(state.exists())

    def session_name(self, transport):
        request = dict(id=str(uuid.uuid4()), version=0, method="session.list", params={})
        with transport.open_session(timeout=5) as channel:
            channel.settimeout(5)
            channel.exec_command(COMMAND)
            channel.sendall(json.dumps(request).encode())
            channel.shutdown_write()
            with channel.makefile("rb") as output:
                reply = json.load(output)
            self.assertEqual(channel.recv_exit_status(), 0)
            self.assertEqual(reply["id"], request["id"])
            return reply["result"][0]["name"]
