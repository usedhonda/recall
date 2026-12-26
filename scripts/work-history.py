#!/usr/bin/env python3
"""Search past agent work on this project, and add up where its tool time went.

Reads the transcripts Claude Code and Codex already keep on this Mac. Nothing is copied,
changed or sent; matches can contain private text, so do not paste them into tracked files.

    scripts/work-history.py coverage                       # how far back each store reaches
    scripts/work-history.py search "outbox" --before 2026-07-01
    scripts/work-history.py waits --since 2026-12-01       # tool time by kind of work
"""
import argparse
import json
import re
from collections import defaultdict
from datetime import date, datetime
from pathlib import Path
from statistics import median

HOME = Path.home()
# A checkout or T3 worktree of this repository, never another project that mentions its name.
PROJECT = re.compile(r'"cwd": ?"[^"]*/(?:ios|worktrees)/recall(?:[/"])')
KINDS = [
    ("build/test", r"xcodebuild|xcodegen|swift (?:build|test)|ios-build|safe-xcodebuild|npm |node --test"),
    ("device/remote", r"devicectl|xcrun simctl|\bssh\b|\bscp\b"),
    ("git/github", r"\bgit \b|\bgh \b"),
    ("search/read", r"\brg\b|\bgrep\b|\bsed -n\b|\bcat\b|\bfind\b|\bls\b|\bhead\b|\btail\b"),
]


def transcripts():
    for path in sorted((HOME / ".claude/projects").glob("*/**/*.jsonl")):
        yield "claude", path
    for folder in ("sessions", "archived_sessions"):
        for path in sorted((HOME / ".codex" / folder).glob("**/*.jsonl")):
            yield "codex", path


def is_ours(path):
    # Both tools write the working folder near the top; the rest can be hundreds of megabytes.
    with open(path, errors="replace") as handle:
        for _, line in zip(range(30), handle):
            if '"cwd"' in line:
                return bool(PROJECT.search(line))
    return False


def entries(path):
    with open(path, errors="replace") as handle:
        for line in handle:
            try:
                yield json.loads(line)
            except ValueError:
                continue  # the last line of a running session


def day(entry):
    return (entry.get("timestamp") or "")[:10]


def texts(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, list):
        for item in value:
            yield from texts(item)
    elif isinstance(value, dict):
        for key in ("text", "content", "message", "payload"):
            if key in value:
                yield from texts(value[key])


def calls(source, path):
    """(start, end, command) of every finished tool call."""
    opened = {}
    for entry in entries(path):
        if source == "codex":
            payload = entry.get("payload") or {}
            kind = payload.get("type") or ""
            begins = [(payload.get("call_id"), payload.get("input") or payload.get("arguments") or "")] \
                if kind in ("custom_tool_call", "function_call") else []
            ends = [payload.get("call_id")] if kind.endswith("_call_output") else []
        else:
            content = (entry.get("message") or {}).get("content")
            blocks = [block for block in content if isinstance(block, dict)] if isinstance(content, list) else []
            begins = [(b["id"], json.dumps(b.get("input"))) for b in blocks if b.get("type") == "tool_use"]
            ends = [b["tool_use_id"] for b in blocks if b.get("type") == "tool_result"]
        if not entry.get("timestamp") or not (begins or ends):
            continue
        at = datetime.fromisoformat(entry["timestamp"].replace("Z", "+00:00")).timestamp()
        for call, command in begins:
            opened[call] = (at, str(command))
        for call in ends:
            if call in opened:
                start, command = opened.pop(call)
                yield start, at, command


def union(spans):
    """Seconds covered by at least one span: parallel calls count once."""
    total, reach = 0.0, float("-inf")
    for start, end in sorted(spans):
        total += max(0.0, end - max(start, reach))
        reach = max(reach, end)
    return total


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("action", choices=["coverage", "search", "waits"])
    parser.add_argument("term", nargs="?")
    parser.add_argument("--since", type=date.fromisoformat, default=date.min)
    parser.add_argument("--before", type=date.fromisoformat, default=date.max)
    args = parser.parse_args()
    if (args.action == "search") != bool(args.term):
        parser.error("search needs a term, the other actions take none")
    first, last = args.since.isoformat(), args.before.isoformat()

    days, durations, spans, sessions = defaultdict(list), defaultdict(list), [], 0
    for source, path in transcripts():
        if not is_ours(path):
            continue
        if args.action == "coverage":
            stamps = [day(entry) for entry in entries(path) if day(entry)]
            if stamps:
                days[source].append((min(stamps), max(stamps)))
        elif args.action == "search":
            for number, entry in enumerate(entries(path), 1):
                if not first <= day(entry) < last:
                    continue
                for text in texts(entry):
                    at = text.lower().find(args.term.lower())
                    if at >= 0:
                        print(day(entry), source, f"{path}:{number}", " ".join(text[max(0, at - 60):at + 100].split()))
                        break
        else:
            found = [call for call in calls(source, path)
                     if first <= datetime.fromtimestamp(call[0]).date().isoformat() < last]
            sessions += bool(found)
            spans.append(union((start, end) for start, end, _ in found))
            for start, end, command in found:
                kind = next((name for name, words in KINDS if re.search(words, command)), "other")
                durations[kind].append(end - start)
    for source, ranges in days.items():
        print(source, len(ranges), "sessions", min(r[0] for r in ranges), "to", max(r[1] for r in ranges))
    if args.action == "waits":
        print(f"{sessions} sessions, {sum(spans):.0f} s with at least one tool running")
        for kind, values in sorted(durations.items(), key=lambda item: -sum(item[1])):
            print(f"{kind:14} calls {len(values):5}  total {sum(values):8.0f} s  median {median(values):6.1f} s  max {max(values):6.0f} s")


if __name__ == "__main__":
    main()
