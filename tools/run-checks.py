#!/usr/bin/env python3
"""Run isolated source checks without starting Stats or writing to fan hardware."""
import argparse
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
suites = {
    "fan-speed": ROOT / "Kit/scripts/run-fan-speed-tests.py",
    "fan-failure": ROOT / "Kit/scripts/run-fan-failure-tests.py",
}
for path in sorted((ROOT / "tools/tests").glob("test-*.py")):
    name = path.stem[len("test-"):]
    if name in suites:
        raise SystemExit(f"Duplicate suite {name} in {path}")
    suites[name] = path
if len(suites) == 2:
    raise SystemExit("No tests found in tools/tests. Check that the repository is complete.")

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--list", action="store_true", help="show available suites and exit")
parser.add_argument("suites", nargs="*", metavar="SUITE", help="run named suites only (default all)")
args = parser.parse_args()
if args.list:
    print("\n".join(suites))
    sys.exit()
unknown = set(args.suites) - set(suites)
if unknown:
    parser.error(f"Unknown suite(s) {', '.join(sorted(unknown))}. Use --list to see the available names.")
if sys.platform != "darwin":
    parser.error("The checks require macOS and Apple developer tools.")
try:
    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
except (OSError, subprocess.CalledProcessError):
    parser.error("Cannot find the macOS SDK. Check xcode-select -p or install tools with xcode-select --install.")

selected = args.suites or list(suites)
with tempfile.TemporaryDirectory(prefix="stats-checks-") as scratch:
    env = dict(os.environ, SDKROOT=sdk, TMPDIR=scratch, PYTHONDONTWRITEBYTECODE="1",
               SWIFT_MODULECACHE_PATH=str(Path(scratch) / "cache"))
    for index, name in enumerate(selected, start=1):
        path = suites[name]
        print(f"[{index}/{len(selected)}] Checking {path.relative_to(ROOT)}", flush=True)
        result = subprocess.run([sys.executable, str(path)], env=env, cwd=ROOT)
        if result.returncode:
            raise SystemExit(f"FAILED {name}. Rerun with python3 tools/run-checks.py {name}")
print(f"PASS: {len(selected)} regression suite(s). No app was installed or fan hardware changed.")
