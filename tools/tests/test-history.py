#!/usr/bin/env python3
"""Exercise actual production source using synthetic observations and temporary outputs."""
from pathlib import Path
import os, subprocess, tempfile
ROOT=Path(__file__).resolve().parents[2]
charts=(ROOT/'Kit/plugins/Charts.swift').read_text()
policy=charts.split('// MARK: - Timestamped chart history policy',1)[1].split('// MARK: - History range control',1)[0]
geometry='internal enum ChartHistoryCurve'+charts.split('internal enum ChartHistoryCurve',1)[1].split('public class ChartView:',1)[0]
fixtures=Path(__file__).with_name('history-fixtures.swift').read_text()
with tempfile.TemporaryDirectory(prefix='stats-history-tests-') as directory:
 folder=Path(directory);source=folder/'main.swift';binary=folder/'tests'
 source.write_text('import Cocoa\nimport Darwin\nimport Compression\n'+policy+geometry+fixtures)
 subprocess.run(['xcrun','swiftc','-O','-swift-version','5',str(source),'-o',str(binary)],check=True,timeout=180)
 subprocess.run([str(binary),str(folder/'checkpoint.json')],check=True,timeout=90)
