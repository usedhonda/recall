"""Store reviewed Recall notes locally and search them alongside Git handoffs."""
import argparse
from datetime import date
import json
import os
import sqlite3
from statistics import median
import subprocess
import sys

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("action", choices=["import", "search", "stats"])
parser.add_argument("--term")
parser.add_argument("--before", type=date.fromisoformat, default=date.today())
args = parser.parse_args()
os.umask(0o077)
os.makedirs(".local", exist_ok=True)
db = sqlite3.connect(".local/recall-work.sqlite")
db.execute("""CREATE TABLE IF NOT EXISTS work(
    ref TEXT PRIMARY KEY NOT NULL, day TEXT NOT NULL, note TEXT NOT NULL,
    queue_ms INTEGER NOT NULL CHECK(queue_ms >= 0),
    run_ms INTEGER NOT NULL CHECK(run_ms >= 0))""")
if args.action == "import":
    with db:
        for line in sys.stdin:
            item = json.loads(line)
            date.fromisoformat(item["day"])
            if any(type(item[key]) is not int for key in ("queue_ms", "run_ms")):
                raise ValueError("expected integer milliseconds")
            db.execute("""INSERT INTO work VALUES (:ref,:day,:note,:queue_ms,:run_ms)
                          ON CONFLICT(ref) DO NOTHING""", item)
elif args.action == "search":
    if not args.term:
        parser.error("search requires --term")
    for row in db.execute("SELECT day, ref FROM work WHERE day <= ? AND instr(lower(note), lower(?)) ORDER BY day",
                          (args.before.isoformat(), args.term)):
        print(*row)
    # Search changed lines, including retired notes. Never print their contents.
    import re
    subprocess.run(["git", "log", "--format=%cs %h", f"--before={args.before} 23:59:59",
                    "-i", "-G", re.escape(args.term), "--", "docs/log/codex", "docs/handoff"], check=True)
else:
    rows = db.execute("SELECT queue_ms,run_ms FROM work WHERE day <= ?", (args.before.isoformat(),)).fetchall()
    print("runs", len(rows))
    for label, values in zip(("queue_ms", "run_ms"), zip(*rows)):
        print(label, "sum", sum(values), "median", median(values), "max", max(values))
