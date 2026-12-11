#!/usr/bin/env python3
"""Exercise actual production source using synthetic observations and temporary outputs."""
from pathlib import Path
import os, subprocess, tempfile
ROOT=Path(__file__).resolve().parents[2]
charts=(ROOT/'Kit/plugins/Charts.swift').read_text()
policy=charts[charts.index('public struct ChartTemperatureAppearance'):charts.index('// MARK: - Local boot-session history cache')]
fixtures=Path(__file__).with_name('temperature-gradient-fixtures.swift').read_text()
with tempfile.TemporaryDirectory(prefix='stats-temperature-tests-') as directory:
 folder=Path(directory);source=folder/'main.swift';binary=folder/'tests'
 source.write_text('import Cocoa\n'+policy+fixtures)
 subprocess.run(['xcrun','swiftc','-O','-swift-version','5',str(source),'-o',str(binary)],check=True,timeout=180)
 subprocess.run([str(binary),str(folder/'proof.png')],check=True,timeout=90)
