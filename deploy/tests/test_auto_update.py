import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "auto-update.sh"

DOCKER = """#!/usr/bin/env python3
import os, subprocess, sys
from pathlib import Path

args = sys.argv[1:]
root = Path(os.environ["NAS_BACKUP_DIR"])
scenario = os.environ["SCENARIO"]
with (root / "calls").open("a") as log:
    print(" ".join(args[:5]), file=log)
if args[:3] == ["compose", "config", "--quiet"] or args[:2] == ["compose", "pull"]:
    pass
elif args == ["compose", "ps", "-q", "app"]:
    print("new" if (root / "recreated").exists() else "old")
elif args[0] == "inspect":
    if ".State.Health" in args[2]:
        print("unhealthy" if args[3] == "new" and scenario == "unhealthy" else "healthy")
    else:
        print("sha256:" + args[3])
elif args[:2] == ["image", "inspect"]:
    print("sha256:old" if scenario == "same" else "sha256:new")
elif args[:2] == ["pull", "python:3.13-alpine"]:
    pass
elif args[0] == "run":
    if scenario == "backup-fails":
        sys.exit(1)
    code = args[-1].replace("/data/tasks.db", str(root / "live.db"))
    code = code.replace("/tmp/tasks-backup.db", str(root / "helper.db"))
    sys.exit(subprocess.call([sys.executable, "-c", code]))
elif args == ["image", "tag", "sha256:old", "dane-tasks:previous"]:
    pass
elif args == ["compose", "up", "-d", "--no-deps", "--no-build", "--pull", "never", "app"]:
    assert len(list(root.glob("tasks-before-update-*.db"))) == 1
    (root / "recreated").touch()
elif args in (["compose", "ps", "app"], ["compose", "logs", "--tail", "40", "app"]):
    pass
else:
    sys.exit(f"unexpected Docker command: {args}")
"""


class AutoUpdateTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        for name, body in {
            "docker": DOCKER,
            "curl": """#!/bin/sh
[ "$4" = "https://example.test/healthz" ] || exit 1
[ "$SCENARIO" != "tunnel-fails" ] || exit 1
printf '%s' '{"status":"ok"}'
""",
            "sleep": "#!/bin/sh\n:\n",
        }.items():
            path = bin_dir / name
            path.write_text(body)
            path.chmod(0o700)
        self.env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}",
                        NAS_BACKUP_DIR=str(self.root), APP_IMAGE="example.test/app:stable")
        db = sqlite3.connect(self.root / "live.db")
        self.addCleanup(db.close)
        db.execute("PRAGMA journal_mode=WAL")
        db.execute("CREATE TABLE tasks (title TEXT)")
        db.execute("INSERT INTO tasks VALUES ('committed in WAL')")
        db.commit()

    def run_update(self, scenario):
        return subprocess.run(
            ["sh", str(SCRIPT), "https://example.test"], check=False,
            env=dict(self.env, SCENARIO=scenario), capture_output=True, text=True,
        )

    def test_changed_image_backs_up_wal_before_replacing_app_only(self):
        result = self.run_update("changed")
        self.assertEqual(result.returncode, 0, result.stderr)
        backup, = self.root.glob("tasks-before-update-*.db")
        with sqlite3.connect(backup) as db:
            self.assertEqual(db.execute("SELECT title FROM tasks").fetchall(),
                             [("committed in WAL",)])
        self.assertIn("container and public endpoint are healthy", result.stdout)
        self.assertFalse((self.root / ".auto-update.lock").exists())

    def test_same_image_does_not_replace_or_back_up(self):
        result = self.run_update("same")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("compose up", (self.root / "calls").read_text())
        self.assertEqual(list(self.root.glob("tasks-before-update-*.db")), [])

    def test_healthy_container_is_not_enough_when_the_tunnel_fails(self):
        result = self.run_update("tunnel-fails")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("did not pass health checks", result.stderr)

    def test_failed_backup_leaves_app_untouched(self):
        result = self.run_update("backup-fails")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("app was not replaced", result.stderr)
        self.assertNotIn("compose up", (self.root / "calls").read_text())
        self.assertEqual(list(self.root.glob(".tasks-update.*")), [])

    def test_unhealthy_release_keeps_backup_and_does_not_roll_back(self):
        result = self.run_update("unhealthy")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("did not pass health checks", result.stderr)
        calls = (self.root / "calls").read_text()
        self.assertEqual(calls.count("compose up"), 1)
        self.assertIn("image tag sha256:old dane-tasks:previous", calls)
        self.assertEqual(len(list(self.root.glob("tasks-before-update-*.db"))), 1)
