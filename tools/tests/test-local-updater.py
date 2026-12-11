#!/usr/bin/env python3
"""Exercise actual updater guards with inert network/filesystem boundaries."""
from pathlib import Path
import os,re,subprocess,tempfile

HERE=Path(__file__).resolve().parent
SOURCE=HERE.parents[1]

def block(source,declaration):
    if source.count(declaration) != 1:
        raise RuntimeError('Missing or ambiguous declaration: ' + declaration)
    start=source.index(declaration); opening=source.index('{',start)
    masked=re.sub(r'"(?:\\.|[^"\\])*"|//[^\n]*|/\*.*?\*/',lambda m:' '*len(m.group()),source,flags=re.S)
    depth=0
    for i in range(opening,len(source)):
        depth += (masked[i]=='{')-(masked[i]=='}')
        if depth==0:return source[start:i+1]
    raise RuntimeError(declaration)

def main():
    updater=(SOURCE/'Kit/plugins/Updater.swift').read_text()
    # Use the same parser and comparison logic as a real release check.
    whitespace = block((SOURCE / 'Kit/extensions.swift').read_text(), 'public func condenseWhitespace()')
    comparator = block((SOURCE / 'Kit/helpers.swift').read_text(), 'public func isNewestVersion(')
    updater += '\nextension String {\n' + whitespace + '\n}\n' + comparator + '\n'
    # Preserve the entire actual Updater, including guard and vendor branches.
    # Only external boundaries are replaced; no real download or install occurs.
    updater=updater.replace('Bundle.main','TestBundle.main')
    updater=updater.replace('URLSession.shared.downloadTask','Probe.downloadTask')
    updater=updater.replace('FileManager.default.fileExists(atPath: dmg)','Probe.fileExists(dmg)')
    reachability=block(updater,'private func isConnectedToNetwork() -> Bool')
    updater=updater.replace(reachability,'private func isConnectedToNetwork() -> Bool { Probe.networkChecks += 1; return false }')
    updater=updater.replace('NSAlert()','TestAlert()')
    app=(SOURCE/'Stats/helpers.swift').read_text()
    callback=(SOURCE/'Stats/AppDelegate.swift').read_text()
    methods=block(app,'internal func checkForNewVersion(silent: Bool = false)')+'\n'+block(callback,'func userNotificationCenter(_ center: UNUserNotificationCenter,')
    methods=methods.replace('UNNotificationResponse','TestResponse').replace('UNUserNotificationCenter,','TestNotificationCenter,')
    fixture=(HERE/'local-updater-fixtures.swift').read_text().replace('// PRODUCTION_APP_METHODS',methods)
    with tempfile.TemporaryDirectory(prefix='stats-updater-policy-') as d:
        folder=Path(d); production=folder/'Updater.swift';production.write_text(updater)
        main=folder/'main.swift';main.write_text(fixture)
        env=dict(os.environ)
        for local in [False,True]:
            exe=folder/('local-flag' if local else 'runtime-marker')
            args=['xcrun','swiftc','-swift-version','5','-module-cache-path',os.environ.get('SWIFT_MODULECACHE_PATH',str(folder/'cache'))]
            if local:args+=['-D','STATS_LOCAL_ADMIN_HELPER']
            subprocess.run(args+[str(production),str(main),'-o',str(exe)],check=True,env=env,timeout=120)
            subprocess.run([str(exe)],check=True,env=env,timeout=20)

if __name__=='__main__':main()
