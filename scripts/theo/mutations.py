"""Run the unmodified ring XCTest suite against isolated source copies."""
from pathlib import Path
import subprocess
import tempfile

source = Path("recall/Core/Audio/RingBuffer.swift").read_text()
suite = Path("Tests/recallTests/RingBufferStreamTests.swift").read_text()
cases = [
    ("baseline", None, None, None),
    ("lost count", "max(0, oldestHeld - index)", "0", "testASlowReaderIsToldHowMuchWasLost"),
    ("wrong tail", "let offset = count - capacity", "let offset = 0", "testAReaderThatFallsBehindGetsWhatIsLeft"),
    ("stale after reset", "        filled = 0\n", "        filled = capacity\n", "testReset"),
]
survivors = []
with tempfile.TemporaryDirectory(dir=".local") as directory:
    root = Path(directory)
    (root / "Package.swift").write_text("""// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "recall", targets: [
    .target(name: "recall"), .testTarget(name: "RingTests", dependencies: ["recall"])
])
""")
    src = root / "Sources/recall"
    tests = root / "Tests/RingTests"
    src.mkdir(parents=True)
    tests.mkdir(parents=True)
    (tests / "RingBufferStreamTests.swift").write_text(suite)
    for label, old, new, expected in cases:
        if old and source.count(old) != 1:
            raise SystemExit(f"Mutation no longer unique: {label}")
        (src / "RingBuffer.swift").write_text(source.replace(old, new) if old else source)
        run = subprocess.run(["swift", "test"], cwd=root, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, text=True)
        errors = [line for line in run.stdout.splitlines()
                  if "error:" in line and expected and expected in line and "XCTAssert" in line]
        if run.returncode and errors:
            print(label, "killed", errors[0].split(" : ")[-1][:180])
        elif run.returncode or "Executed " not in run.stdout:
            raise SystemExit(run.stdout[-1500:])
        elif old:
            survivors.append(label)
        else:
            print(label, "passed")

if survivors:
    raise SystemExit(f"Survived: {survivors}")
