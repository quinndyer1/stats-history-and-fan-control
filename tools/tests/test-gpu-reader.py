#!/usr/bin/env python3
"""Run the production GPU parser against synthetic IOKit reports."""
from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
GPU = HERE.parents[1] / "Modules/GPU"
models = (GPU / "main.swift").read_text()
reader = (GPU / "reader.swift").read_text()
source = "\n".join([
    "import Foundation",
    models[models.index("public typealias GPU_type"):models.index("public class GPU: Module")],
    reader[reader.index("public struct device"):reader.index("private func maxANEPower")],
    reader[reader.index("internal class InfoReader:"):reader.index("    // MARK: - FPS")],
    "}",
    (HERE / "gpu-reader-fixtures.swift").read_text(),
])
with tempfile.TemporaryDirectory(prefix="stats-gpu-reader-") as directory:
    folder = Path(directory)
    swift = folder / "main.swift"
    tests = folder / "tests"
    swift.write_text(source)
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", str(swift), "-o", str(tests)],
                   check=True, timeout=180)
    subprocess.run([str(tests)], check=True, timeout=60)
