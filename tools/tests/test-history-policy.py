#!/usr/bin/env python3
"""Exercise range, cache and temperature-baseline policy against synthetic observations."""
from pathlib import Path
import subprocess, tempfile
ROOT=Path(__file__).resolve().parents[2]
charts=(ROOT/'Kit/plugins/Charts.swift').read_text()
policy=charts.split('// MARK: - Timestamped chart history policy',1)[1].split('// MARK: - History range control',1)[0]
fixtures=Path(__file__).with_name('history-policy-fixtures.swift').read_text()
with tempfile.TemporaryDirectory(prefix='stats-history-policy-') as directory:
 folder=Path(directory);source=folder/'main.swift';binary=folder/'tests'
 source.write_text('import Cocoa\nimport Darwin\nimport Compression\n'+policy+fixtures)
 subprocess.run(['xcrun','swiftc','-swift-version','5',str(source),'-o',str(binary)],check=True,timeout=180)
 subprocess.run([str(binary)],check=True,timeout=90)
