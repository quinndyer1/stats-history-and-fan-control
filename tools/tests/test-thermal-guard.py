#!/usr/bin/env python3
"""Compile the complete production guard and exercise it with fake boundaries.

No live Apple events, application launches, notification deliveries, fan writes,
power changes, or account access occur. Disk tests use a temporary directory.
"""
from pathlib import Path
import os
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
SOURCE = HERE.parents[1] / "Modules/Sensors/thermalGuard.swift"


def main():
    with tempfile.TemporaryDirectory(prefix="stats-thermal-guard-tests-") as directory:
        temporary = Path(directory)
        main_file = temporary / "main.swift"
        main_file.write_text((HERE / "thermal-guard-fixtures.swift").read_text())
        production = temporary / "thermalGuard.swift"
        production.write_bytes(SOURCE.read_bytes())
        executable = temporary / "guard-tests"
        environment = dict(os.environ)
        subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-module-cache-path", os.environ.get("SWIFT_MODULECACHE_PATH", str(temporary / "cache")),
                        str(production), str(main_file), "-o", str(executable)], env=environment, check=True, timeout=180)
        subprocess.run([str(executable), str(temporary)], env=environment, check=True, timeout=30)


if __name__ == "__main__":
    main()
