#!/usr/bin/env python3
"""Test the AppKit line chart with synthetic readings and in-memory preferences."""
from argparse import ArgumentParser
from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
KIT = HERE.parents[1] / "Kit"
charts = (KIT / "plugins/Charts.swift").read_text()
types = (KIT / "types.swift").read_text()
extensions = (KIT / "extensions.swift").read_text()
# Keep the real chart and history query. Substitute a deterministic clock and
# memory-only store for the boot-session cache and user preferences.
source = "\n".join([
    charts[:charts.index("// MARK: - Local boot-session history cache")],
    charts[charts.index("// MARK: - History time axis"):charts.index("public final class NetworkChartData")],
    types[types.index("public struct DoubleValue"):types.index("public enum AppUpdateInterval")],
    types[types.index("public struct Scale:"):types.index("public enum FanValue")],
    "extension String {",
    extensions[extensions.index("    public func widthOfString"):extensions.index("    public func condenseWhitespace")],
    "}\nextension Double {",
    extensions[extensions.index("    func rounded(toPlaces"):extensions.index("    func usageColor")],
    "}\nextension NSView {",
    extensions[extensions.index("    var isDarkMode:"):extensions.index("    func selectView")],
    "}",
    (HERE / "history-control-fixtures.swift").read_text(),
])
parser = ArgumentParser(description=__doc__)
parser.add_argument("--render-to", type=Path, help="Save the light and dark PNG previews to this directory.")
args = parser.parse_args()
with tempfile.TemporaryDirectory(prefix="stats-history-controls-") as directory:
    folder = Path(directory)
    swift = folder / "main.swift"
    tests = folder / "tests"
    swift.write_text(source)
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", str(swift), "-o", str(tests)],
                   check=True, timeout=180)
    output = args.render_to or folder
    output.mkdir(parents=True, exist_ok=True)
    subprocess.run([str(tests), str(output)], check=True, timeout=60)
