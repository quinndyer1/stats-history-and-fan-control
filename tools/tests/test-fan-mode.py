#!/usr/bin/env python3
"""Exercise and optionally render the real AppKit mode buttons without hardware."""
from argparse import ArgumentParser
from pathlib import Path
import subprocess
import tempfile

parser = ArgumentParser(description=__doc__)
parser.add_argument("--render-to", type=Path, help="Save light and dark PNG previews to this directory.")
args = parser.parse_args()
here = Path(__file__).resolve().parent
source = (here.parents[1] / "Modules/Sensors/popup.swift").read_text()
buttons = source[source.index("private final class FanModeButton:"):source.rindex("\n#endif")]
prelude = """
import Cocoa
func localizedString(_ value: String) -> String { value }
enum FanMode {
    case automatic, forced
    var isAutomatic: Bool { self == .automatic }
}
"""
fixtures = (here / "fan-mode-fixtures.swift").read_text()
with tempfile.TemporaryDirectory(prefix="stats-mode-tests-") as directory:
    folder = Path(directory)
    swift = folder / "main.swift"
    binary = folder / "tests"
    swift.write_text(prelude + buttons + "\n" + fixtures)
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", str(swift), "-o", str(binary)],
                   check=True, timeout=180)
    output = args.render_to or folder
    output.mkdir(parents=True, exist_ok=True)
    subprocess.run([str(binary), str(output)], check=True, timeout=60)
