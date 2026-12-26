#!/usr/bin/env python3
"""Break production code one small step at a time and report which breaks no test notices.

Each listed file is built with only what it needs, for the Mac, and its XCTest classes run against
it, so a mutant costs seconds instead of an app build. The working tree is never changed.
Exit status is 1 when a survivor is not listed in ACCEPTED with a reason.

    scripts/mutation-sweep.py                      # every target
    scripts/mutation-sweep.py HubRawStream -j 2    # targets whose path contains the word
    scripts/mutation-sweep.py --baseline           # only run the tests, unmodified, on the Mac
    scripts/mutation-sweep.py --list               # count the mutants, run nothing
"""
import argparse
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from queue import Queue

ROOT = Path(__file__).resolve().parent.parent
CONTRACT = "recall/Core/Hub/HubProducerContract.swift"
RAW = "recall/Core/Hub/HubRawStream.swift"
# Production file -> the test classes that are supposed to protect it, and the files it needs.
TARGETS = {
    "recall/Core/Hub/HealthSampleLedger.swift":
        (["HealthSampleLedgerTests"], [RAW, CONTRACT, "recall/Core/Storage/SQLiteFile.swift"]),
    RAW: (["HubRawStreamTests", "HubRawEventTests"], [CONTRACT]),
    "recall/Core/Hub/HubDurableOutbox.swift": (["HubDurableOutboxTests"], [CONTRACT]),
    "recall/Core/Telemetry/TelemetryBatchLedger.swift": (["TelemetryBatchLedgerTests"], [CONTRACT]),
    "recall/Core/Audio/RingBuffer.swift": (["RingBufferStreamTests", "RingBufferEdgeTests"], []),
    "recall/Core/Audio/AudioRecoveryPolicy.swift": (["AudioRecoveryPolicyTests"], []),
    "recall/Core/Location/JumpGate.swift": (["JumpGateTests"], []),
    "recall/Core/Location/LocationCadence.swift": (["LocationCadenceTests"], []),
    "recall/Features/Recording/RecordingRetryLadder.swift": (["RecordingRetryLadderTests"], []),
}
STUBS = """import Foundation
@MainActor final class ActivityLogger {
    enum Category { case telemetry, upload, error, state, location, health }
    static let shared = ActivityLogger()
    func log(_ category: Category, _ message: String) {}
}
@MainActor final class HubDeliveryService {
    static let shared = HubDeliveryService()
    func isEnabled(_ route: HubRecallRoute) -> Bool { false }
    func admit(route: HubRecallRoute, observationID: String, occurredAt: Date, timeBasis: String,
               sourcePayloadJSON: Data) async throws -> String { "" }
}
"""
# Test methods that use types which need the app are left out, so they cannot catch a mutant here.
NEEDS_APP = re.compile(r"LocationQueueCoding|LocationSample|Telemetry(Sample|Uploader|Response|CallbackState)\b|HubDeliveryService\.|UsageGapTracker")
# Survivors that were looked at, by what they mean:
#   same      nothing outside the code can tell the difference
#   unjudged  it matters, but a unit test on the Mac cannot show it
#   edge      an exact limit no test pins, because one step more or less does no harm
# (kind, file, words of the original line, words of the mutated line, reason)
ACCEPTED = [
    ("unjudged", "RingBuffer.swift", "lock.lock()", ["_ = 0"], "a race: no unit test can force it"),
    ("same", "RingBuffer.swift", "if count >= capacity", ["count > capacity"], "an exactly full block ends the same on either path"),
    ("same", "RingBuffer.swift", "if count <= spaceToEnd", ["count < space"], "a block that just fits wraps by zero samples"),
    ("same", "RingBuffer.swift", "if startIndex + available <= capacity", ["available < cap"], "a block that just fits wraps by zero samples"),
    ("same", "RingBuffer.swift", "guard wanted > 0", ["wanted >= 0", "_ = 0"], "reading nothing returns nothing without the shortcut"),
    ("same", "RingBuffer.swift", "guard available > 0", ["available >= 0"], "reading nothing returns nothing without the shortcut"),
    ("same", "RingBuffer.swift", "writeIndex = 0", ["_ = 0"], "after a reset the start position is not visible"),
    ("edge", "JumpGate.swift", "guard speed > maxSpeed", ["speed >= maxSpeed"], "a computed speed does not land on the limit"),
    ("same", "HealthSampleLedger.swift", "row: Int64(index) + 1", ["Int64(index) - 1"], "imported row numbers only have to be distinct"),
    ("unjudged", "HubRawStream.swift", "try await HubRawEvent.admit(", ["_ = 0"], "needs the app's delivery service"),
    ("unjudged", "HubRawStream.swift", "HubDeliveryService.shared.isEnabled", ["_ = 0"], "needs the app's delivery service"),
    ("same", "HubRawStream.swift", "flushScheduled = true", ["flushScheduled = false", "_ = 0"], "surplus timers find nothing to send"),
    ("same", "HubRawStream.swift", "noteFailure(route)", ["_ = 0"], "log only"),
    ("same", "HubRawStream.swift", "lastFailureLogged[route]", ["<= 3600", "_ = 0"], "log only"),
    ("same", "TelemetryBatchLedger.swift", "location: true, health: true", ["location: false"], "a Hub-only row carries no positions"),
    ("same", "TelemetryBatchLedger.swift", "$0.createdAt < $1.createdAt", ["$0.createdAt <= $1"], "two batches never share a creation time"),
    ("same", "TelemetryBatchLedger.swift", "delivered.count > 64", ["count >= 64"], "at 64 the surplus is empty"),
    ("same", "TelemetryBatchLedger.swift", "guard !row.requestFilePath.isEmpty", ["_ = 0"], "the file check below refuses it too"),
    ("unjudged", "HubDurableOutbox.swift", "PRAGMA synchronous=FULL", ["_ = 0"], "only a power loss shows it"),
    ("same", "HubDurableOutbox.swift", "PRAGMA temp_store=MEMORY", ["_ = 0"], "speed only"),
    ("unjudged", "HubDurableOutbox.swift", "sqlite3_close(handle)", ["_ = 0"], "a leak after a failed open"),
    ("edge", "HubDurableOutbox.swift", "<= HubProducerContract.maximumEncodedJSONBytes", ["< HubProducer"], "the last byte of the contract's largest body"),
    ("same", "HubDurableOutbox.swift", "externalOriginalBytes <= budget.maxBytes,", ["externalOriginalBytes < budget"], "a row needs room of its own, so the next line refuses it"),
    ("same", "HubDurableOutbox.swift", " bytes <= budget.maxBytes - externalOriginalBytes,", [" bytes < budget", "maxBytes + external"], "the whole sum is checked below; this stops an overflow"),
    ("same", "HubDurableOutbox.swift", "reservations <= budget.maxBytes - ", ["maxBytes + external", "Bytes + bytes,"], "the whole sum is checked below; this stops an overflow"),
    ("same", "HubDurableOutbox.swift", "other <= budget.maxBytes - ", ["other < budget", "maxBytes + external", "Bytes + bytes,"], "the whole sum is checked below; this stops an overflow"),
    ("same", "HubDurableOutbox.swift", "guard version != totalsVersion", ["_ = 0"], "counts again, more slowly"),
    ("same", "HubDurableOutbox.swift", "totalsVersion = version", ["_ = 0"], "counts again, more slowly"),
    ("same", "HubDurableOutbox.swift", "try refreshTotals()", ["_ = 0"], "the totals are counted on the first read instead"),
    ("same", "HubDurableOutbox.swift", "if bytes > 0 { try refreshTotals() }", ["bytes >= 0"], "counts once more, no other effect"),
    ("unjudged", "HubDurableOutbox.swift", "totalsVersion = countedAt", ["_ = 0"], "needs another process to write between two statements"),
    ("same", "HubDurableOutbox.swift", "pendingIndexRequested", ["= false", "_ = 0"], "asks again for an index that exists"),
    ("same", "HubDurableOutbox.swift", "<= 3072", ["< 3072", "encoded.count - (", "_ = 0"], "validated receipts have fixed sizes far below it"),
    ("same", "HubDurableOutbox.swift", "capBytes > 0", ["capBytes >= 0"], "a budget is never zero"),
    ("same", "HubDurableOutbox.swift", "guard count > 0 else { return (nil, nil, 0) }", ["count >= 0", "_ = 0"], "no refusals give the same answer below"),
    ("edge", "HubDurableOutbox.swift", "key.utf8.count <= 256", ["count < 256"], "the last byte of the longest key"),
    ("edge", "HubDurableOutbox.swift", "budget.maxBytes * 7 / 10", ["used > budget"], "one byte of a threshold that is not exact"),
    ("edge", "HubDurableOutbox.swift", "reason.utf8.count <= 64", ["count < 64"], "the last byte of the longest name"),
    ("same", "HubDurableOutbox.swift", "omittingEmptySubsequences: false", ["true"], "no part of an identity is empty"),
    ("same", "HubDurableOutbox.swift", "guard parts.count == 4", ["_ = 0"], "every row of the lane has this form"),
    ("same", "HubDurableOutbox.swift", 'String(repeating: "="', ["(4 + encoded", "_ = 0"], "an encoded UUID needs no padding"),
    ("unjudged", "HubDurableOutbox.swift", "guard code == SQLITE_OK else { throw Failure.storage(code) }", ["_ = 0"], "binding fails only when memory runs out"),
]
KINDS = ("same", "unjudged", "edge")

SWAPS = [
    (r" < ", " <= "), (r" <= ", " < "), (r" > ", " >= "), (r" >= ", " > "),
    (r" == ", " != "), (r" != ", " == "), (r" && ", " || "), (r" \|\| ", " && "),
    (r" \+ ", " - "), (r" - ", " + "), (r" \+= ", " -= "), (r" -= ", " += "),
    (r"\btrue\b", "false"), (r"\bfalse\b", "true"), (r"\bmin\(", "max("), (r"\bmax\(", "min("),
    (r"state!=2", "state=2"), (r"state=2", "state!=2"), (r"<=\?", "<?"), (r"(?<![<>!])=\?(?= AND|\")", "!=?"),
]
STATEMENT = re.compile(r"^(try |await |try await )?[\w.?\[\]]+(\(.*\)|( = | \+= | -= ).*[^{(,])$")
GUARD = re.compile(r"^guard .* else \{ .* \}$")


def tool(*command):
    return subprocess.run(["xcrun", *command], capture_output=True, text=True, check=True).stdout.strip()


TOOLS = {"swiftc": tool("-f", "swiftc"), "xctest": tool("-f", "xctest"),
         "platform": tool("--sdk", "macosx", "--show-sdk-platform-path")}
FLAGS = ["-Onone", "-wmo", "-sdk", tool("--sdk", "macosx", "--show-sdk-path"),
         "-target", f"{os.uname().machine}-apple-macos14"]


def mutants(path):
    lines = (ROOT / path).read_text().split("\n")
    for number, line in enumerate(lines):
        bare = line.strip()
        if not bare or bare.startswith("//"):
            continue
        # Messages and declarations of layout are not behaviour.
        if "Logger.shared.log" in bare or bare.startswith(("import ", "@", "case .", "static let retainedCostSQL")):
            continue
        code = line.split(" // ")[0]
        for pattern, replacement in SWAPS:
            for match in re.finditer(pattern, code):
                yield number, code[:match.start()] + replacement + code[match.end():]
        if (STATEMENT.match(bare) and "return" not in bare) or GUARD.match(bare):
            yield number, re.match(r"\s*", line)[0] + "_ = 0"


def prepare(folder, path):
    """Copy the target with what it needs, build it once unmodified, and build its tests against it."""
    names, needed = TARGETS[path]
    (folder / "app").mkdir(parents=True)
    (folder / "tests").mkdir()
    if needed:
        (folder / "app/Stubs.swift").write_text(STUBS)
    for file in (path, *needed):
        shutil.copy(ROOT / file, folder / "app")
    for name in names:
        text = (ROOT / f"Tests/recallTests/{name}.swift").read_text()
        pieces = re.split(r"(?m)^(?=    (?:@MainActor )?func |    @MainActor$|    ///|    // MARK|    private )", text)
        (folder / f"tests/{name}.swift").write_text(
            "".join(p if not NEEDS_APP.search(p) else "}\n" * p.endswith("\n}\n") for p in pieces))
    binary = folder / "Pure.xctest/Contents/MacOS"
    binary.mkdir(parents=True)
    (binary.parent / "Info.plist").write_text(
        '<plist version="1.0"><dict><key>CFBundleExecutable</key><string>Pure</string></dict></plist>')
    code, output = build_app(folder)
    if code == 0:
        developer = Path(TOOLS["platform"]) / "Developer"
        code, output = run([TOOLS["swiftc"], *FLAGS, "-module-name", "Pure", "-emit-library", "-I", ".",
                            "-F", developer / "Library/Frameworks", "-I", developer / "usr/lib",
                            "-L", developer / "usr/lib", "-L", ".", "-lrecall",
                            *rpath("@loader_path/../../.."), *rpath(developer / "Library/Frameworks"),
                            *rpath(developer / "usr/lib"),
                            "-o", binary / "Pure", *sorted((folder / "tests").glob("*.swift"))], folder, 900)
    if code != 0:
        sys.exit(f"{path}: does not build here\n{output[-3000:]}")


def rpath(place):
    return ["-Xlinker", "-rpath", "-Xlinker", place]


def build_app(folder):
    # A mutant changes one body, never an interface, so the tests are not built again.
    return run([TOOLS["swiftc"], *FLAGS, "-module-name", "recall", "-enable-testing", "-parse-as-library",
                "-emit-library", "-emit-module", "-Xlinker", "-install_name", "-Xlinker", "@rpath/librecall.dylib",
                "-o", "librecall.dylib", *sorted((folder / "app").glob("*.swift"))], folder, 900)


def run(command, folder, limit):
    # A mutant can hang, and the test process is a grandchild: end the whole group.
    process = subprocess.Popen([str(part) for part in command], cwd=folder, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               text=True, errors="replace", start_new_session=True)
    try:
        output, _ = process.communicate(timeout=limit)
        return process.returncode, output
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)
        process.communicate()
        return None, ""


def accepted(path, original, changed):
    """The kind of an accepted survivor, or None."""
    return next((kind for kind, name, before, after, _ in ACCEPTED
                 if path.endswith("/" + name) and before in original and any(words in changed for words in after)), None)


def judge(folder, path, text, limit):
    (folder / "app" / Path(path).name).write_text(text)
    code, output = build_app(folder)
    if code != 0:
        return "invalid" if code and "error:" in output else "broken", output
    code, output = run([TOOLS["xctest"], "Pure.xctest"], folder, limit)
    if code == 0 and not re.search(r"Executed [1-9]\d* tests?", output):
        return "broken", output
    return ("survived" if code == 0 else "killed"), output


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("targets", nargs="*")
    parser.add_argument("-j", "--jobs", type=int, default=3)
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--baseline", action="store_true")
    args = parser.parse_args()
    chosen = [path for path in TARGETS if not args.targets or any(word in path for word in args.targets)]
    sources = {path: (ROOT / path).read_text() for path in chosen}  # edits during the run do not count
    work = [(path, *mutant) for path in chosen for mutant in mutants(path)]
    if args.list:
        for path in chosen:
            print(sum(item[0] == path for item in work), path)
        return 0

    (ROOT / ".local").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=ROOT / ".local", prefix="mutation-") as root, \
            ThreadPoolExecutor(args.jobs) as pool:
        def start(path):
            folder = Path(root) / Path(path).stem
            prepare(folder / "0", path)
            verdict, output = judge(folder / "0", path, sources[path], 300)
            if verdict != "survived":
                sys.exit(f"{path}: the unmodified code does not pass here\n{output[-3000:]}")
            print(path, re.findall(r"Executed .*? failures?", output)[-1], flush=True)
            folders = Queue()
            folders.put(folder / "0")
            for number in range(1, args.jobs):
                folders.put(shutil.copytree(folder / "0", folder / str(number)))
            return folders

        folders = dict(zip(chosen, pool.map(start, chosen)))
        if args.baseline:
            return 0

        def one(item):
            path, number, line = item
            folder = folders[path].get()
            try:
                lines = sources[path].split("\n")
                original, lines[number] = lines[number], line
                verdict, output = judge(folder, path, "\n".join(lines), 120)
            finally:
                folders[path].put(folder)
            if verdict == "survived":
                verdict = accepted(path, original, line) or verdict
            if verdict in ("survived", "broken"):
                print(f"{verdict} {path}:{number + 1}\n    - {original.strip()}\n    + {line.strip()}", flush=True)
                if verdict == "broken":
                    print(output[-600:])
            return path, verdict

        results = list(pool.map(one, work))
    failed = False
    for path in chosen:
        counts = {kind: sum(result == (path, kind) for result in results)
                  for kind in ("killed", "survived", *KINDS, "invalid", "broken")}
        failed |= counts["survived"] + counts["broken"] > 0
        print(path, " ".join(f"{kind}={count}" for kind, count in counts.items()))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
