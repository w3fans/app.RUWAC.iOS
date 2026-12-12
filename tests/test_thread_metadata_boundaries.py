import importlib.util
import json
from pathlib import Path
import sqlite3
from contextlib import closing
import tempfile
import unittest
from unittest.mock import patch

SOURCE = Path(__file__).resolve().parents[1] / "RUWAC/Resources/saved-threads.py"
spec = importlib.util.spec_from_file_location("saved_threads", SOURCE)
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)


class ThreadMetadataBoundaries(unittest.TestCase):
    def test_codex_title_at_first_complete_tail_record(self):
        identity = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        record = json.dumps({"id": identity, "thread_name": "Current name"}).encode() + b"\n"
        with tempfile.TemporaryDirectory(dir=".") as scratch, patch.object(helper, "CODEX_TITLE_BYTES", len(record)):
            home = Path(scratch)
            path = home / "session_index.jsonl"
            path.write_bytes(b"older entry\n" + record)
            self.assertEqual(helper.codex_titles(home), {identity: "Current name"})
            path.write_bytes(b"partial entry" + record)
            self.assertEqual(helper.codex_titles(home), {})

    def test_unavailable_codex_title_index_still_returns_database_rows(self):
        identity = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        with tempfile.TemporaryDirectory(dir=".") as scratch, patch.dict(helper.os.environ, CODEX_HOME=scratch):
            home = Path(scratch)
            (home / "session_index.jsonl").touch()
            with closing(sqlite3.connect(home / "state_5.sqlite")) as db, db:
                db.execute("CREATE TABLE threads(id, title, cwd, updated_at, archived, source)")
                db.execute("INSERT INTO threads VALUES(?,?,?,?,?,?)",
                           (identity, "SQLite title", str(home.resolve()), 1, 0, "cli"))
            with patch.object(Path, "open", side_effect=FileNotFoundError):
                page = helper.listing({"query": "SQLite title"}, "codex")
            self.assertEqual([row["id"] for row in page["threads"]], [identity])
            self.assertTrue(page["threads"][0]["resumable"])

    def test_codex_rollout_restores_resume_only_for_matching_interactive_metadata(self):
        identity = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        with tempfile.TemporaryDirectory(dir=".") as scratch:
            home = Path(scratch).resolve()
            project = home / "Reviewed project"
            project.mkdir()
            sessions = home / "sessions"
            sessions.mkdir()
            rollout = sessions / ("rollout-2026-12-06T09-00-00-" + identity + ".jsonl")
            with closing(sqlite3.connect(home / "state_5.sqlite")) as db, db:
                db.execute("CREATE TABLE threads(id, title, cwd, updated_at, archived, rollout_path)")
                db.execute("INSERT INTO threads VALUES(?,?,?,?,?,?)",
                           (identity, "SQLite title", str(project), 1, 0, str(rollout)))
            with patch.dict(helper.os.environ, CODEX_HOME=str(home)):
                def write_source(source, folder=project):
                    record = {"type": "session_meta", "payload": {
                        "id": identity, "cwd": str(folder), "source": source}}
                    rollout.write_text(json.dumps(record) + "\n")

                write_source("cli")
                item, = helper.listing({}, "codex")["threads"]
                self.assertEqual(item["folder_identity"], helper.folder_identity(project))
                self.assertTrue(item["resumable"])

                for source in ({"subagent": {"other": "guardian"}}, {"subagent": "review"}):
                    write_source(source)
                    self.assertEqual(helper.listing({}, "codex")["threads"], [])
                    item, = helper.listing({"include_internal": True}, "codex")["threads"]
                    self.assertTrue(item["internal_review"])
                    self.assertFalse(item["resumable"])
                    with self.assertRaisesRegex(helper.Refusal, "INTERNAL"):
                        helper.resume({"thread_id": identity}, "codex")

                write_source("vscode", folder=home)
                item, = helper.listing({}, "codex")["threads"]
                self.assertFalse(item["resumable"])

                write_source("cli")
                outside_rollout = home / rollout.name
                rollout.rename(outside_rollout)
                rollout.symlink_to(outside_rollout)
                item, = helper.listing({}, "codex")["threads"]
                self.assertFalse(item["resumable"])

    def test_later_codex_pages_verify_their_own_rollouts(self):
        with tempfile.TemporaryDirectory(dir=".") as scratch:
            home = Path(scratch).resolve()
            sessions = home / "sessions"
            sessions.mkdir()
            records = []
            for index in range(601):
                identity = f"aaaaaaaa-aaaa-4aaa-8aaa-{index:012d}"
                rollout = sessions / f"rollout-fixture-{identity}.jsonl"
                records.append((identity, f"Thread {index}", str(home), 601 - index, 0, str(rollout)))
                if index in (512, 513, 600):
                    source = {"subagent": "review"} if index == 512 else "cli"
                    event = {"type": "session_meta", "payload": {
                        "id": identity, "cwd": str(home), "source": source}}
                    rollout.write_text(json.dumps(event) + "\n")
            with closing(sqlite3.connect(home / "state_5.sqlite")) as db, db:
                db.execute("CREATE TABLE threads(id, title, cwd, updated_at, archived, rollout_path)")
                db.executemany("INSERT INTO threads VALUES(?,?,?,?,?,?)", records)

            with patch.dict(helper.os.environ, CODEX_HOME=str(home)):
                with patch.object(helper, "rollout_source", wraps=helper.rollout_source) as read:
                    page = helper.listing({"offset": 500}, "codex")
                rows = {item["id"]: item for item in page["threads"]}
                self.assertNotIn(records[512][0], rows)
                self.assertTrue(rows[records[513][0]]["resumable"])
                self.assertFalse(rows[records[514][0]]["resumable"])
                self.assertEqual(page["next_offset"], 600)
                self.assertEqual([call.args[2] for call in read.call_args_list], [r[0] for r in records[500:600]])
                last = helper.listing({"offset": page["next_offset"]}, "codex")
                self.assertIsNone(last["next_offset"])
                item, = last["threads"]
                self.assertEqual(item["id"], records[600][0])
                self.assertTrue(item["resumable"])
                shown = helper.listing({"offset": 500, "include_internal": True}, "codex")
                review = shown["threads"][12]
                self.assertTrue(review["internal_review"])
                self.assertFalse(review["resumable"])

    def test_codex_search_can_continue_past_a_page_of_hidden_rollouts(self):
        with tempfile.TemporaryDirectory(dir=".") as scratch, patch.object(helper, "PAGE_SIZE", 1):
            home = Path(scratch).resolve()
            review = json.dumps({"subagent": "review"})
            with closing(sqlite3.connect(home / "state_5.sqlite")) as db, db:
                db.execute("CREATE TABLE threads(id, title, cwd, updated_at, archived, source, rollout_path)")
                for index, (title, source) in enumerate((
                    ("Unrelated", None), ("Match indexed", review), ("Match rollout", None), ("Match live", "cli")
                )):
                    identity = f"aaaaaaaa-aaaa-4aaa-8aaa-{index:012d}"
                    db.execute("INSERT INTO threads VALUES(?,?,?,?,?,?,?)",
                               (identity, title, str(home), 4 - index, 0, source, str(index)))
            with patch.dict(helper.os.environ, CODEX_HOME=str(home)), \
                    patch.object(helper, "rollout_source", return_value=json.loads(review)) as read:
                first = helper.listing({"query": "MATCH"}, "codex")
                self.assertEqual(first["threads"], [])
                self.assertEqual(first["next_offset"], 1)
                last = helper.listing({"query": "MATCH", "offset": first["next_offset"]}, "codex")
                self.assertIsNone(last["next_offset"])
                item, = last["threads"]
                self.assertEqual(item["title"], "Match live")
                self.assertTrue(item["resumable"])
                read.assert_called_once()
                self.assertEqual(read.call_args.args[1], "2")

    def metadata(self, content):
        with tempfile.TemporaryDirectory(dir=".") as scratch:
            file = Path(scratch) / "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa.jsonl"
            file.write_bytes(content)
            budget = [131072]
            result = helper.claude_metadata(file, {"customTitle": "Old", "projectPath": "/old",
                                                    "isSidechain": False}, budget)
            self.assertEqual(budget[0], max(0, 131072 - len(content)))
            return result

    def test_adjacent_slice_preserves_a_complete_folder_change(self):
        head = b" " * 65535 + b"\n"
        tail = json.dumps({"cwd": "/new project"}).encode() + b"\n"
        self.assertEqual(self.metadata(head + tail)["folder"], "/new project")

    def test_complete_metadata_record_can_cross_the_former_split(self):
        record = b'{"cwd":"/split"}\n'
        self.assertEqual(self.metadata(b" " * 65529 + b"\n" + record)["folder"], "/split")

    def test_separated_tail_keeps_first_complete_sidechain_marker(self):
        tail = b'{"isSidechain":true}\n'.ljust(65535, b" ")
        self.assertIsNone(self.metadata(b" " * 72000 + b"\n" + tail))

    def test_partial_json_suffix_cannot_override_a_reviewed_folder(self):
        # The suffix parses as standalone JSON. The non-newline boundary makes it part of another line.
        tail = b'{"cwd":"/partial"}\n'.ljust(65535, b" ")
        self.assertEqual(self.metadata(b" " * 72000 + b"x" + tail)["folder"], "/old")

    def test_listing_uses_the_folder_from_the_complete_transcript_record(self):
        identity = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        with tempfile.TemporaryDirectory(dir=".") as scratch:
            config = Path(scratch).resolve()
            project = config / "projects" / "fixture"
            current = config / "Current project"
            previous = config / "Previous project"
            project.mkdir(parents=True)
            current.mkdir()
            previous.mkdir()
            (project / "sessions-index.json").write_text(json.dumps({"entries": [
                {"sessionId": identity, "customTitle": "Reviewed thread", "projectPath": str(previous), "isSidechain": False}
            ]}))
            transcript = project / (identity + ".jsonl")
            record = json.dumps({"sessionId": identity, "cwd": str(current)}).encode() + b"\n"
            transcript.write_bytes(b" " * 65529 + b"\n" + record)
            with patch.dict(helper.os.environ, CLAUDE_CONFIG_DIR=str(config)):
                row, = helper.listing({"query": "Reviewed thread"}, "claude")["threads"]
                self.assertEqual((row["folder"], row["resumable"]), (str(current), True))
                self.assertFalse(helper.listing({"query": str(previous)}, "claude")["threads"])
