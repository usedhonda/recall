"""Compare commit granularity for already validated, same-lane receipts."""
import sqlite3
import statistics
import tempfile
import time
from pathlib import Path


def trial(path, width):
    db = sqlite3.connect(path, isolation_level=None)
    db.execute("PRAGMA synchronous=FULL")
    db.execute("CREATE TABLE queue(id INTEGER PRIMARY KEY, state, body, receipt)")
    db.execute("BEGIN IMMEDIATE")
    db.executemany("INSERT INTO queue VALUES (?,1,zeroblob(320),NULL)", [(i,) for i in range(100)])
    db.commit()
    ack = "UPDATE queue SET state=2, body=NULL, receipt=? WHERE id=? AND state=1"
    rows = [(f"receipt-{i}", i) for i in range(100)]
    db.execute("BEGIN IMMEDIATE")
    db.executemany(ack, rows[:width])
    db.rollback()
    if db.execute("SELECT count(*) FROM queue WHERE state=1 AND body IS NOT NULL").fetchone() != (100,):
        raise RuntimeError("rollback lost pending bodies")
    start = time.perf_counter()
    for offset in range(0, len(rows), width):
        db.execute("BEGIN IMMEDIATE")
        db.executemany(ack, rows[offset:offset+width])
        db.commit()
    elapsed = time.perf_counter() - start
    db.close()
    db = sqlite3.connect(path)
    actual = db.execute("SELECT receipt,id FROM queue WHERE state=2 AND body IS NULL ORDER BY id").fetchall()
    db.close()
    if actual != rows:
        raise RuntimeError("receipt mismatch after reopen")
    return elapsed * 1000


with tempfile.TemporaryDirectory(dir=".local") as folder:
    results = {1: [], 10: [], 100: []}
    widths = list(results)
    for rep in range(6):
        for width in widths:
            results[width].append(trial(Path(folder) / f"{rep}-{width}", width))
        widths = widths[1:] + widths[:1]
    for width, times in results.items():
        median = statistics.median(times)
        print(width, "median ms", round(median, 3), "speedup", round(statistics.median(results[1])/median, 2))
