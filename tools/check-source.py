#!/usr/bin/env python3
"""Check source privacy, release metadata and local documentation links."""
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parents[1]


def project_files():
    if (ROOT / ".git").exists():
        files = subprocess.check_output(
            ["git", "ls-files", "--cached", "--others", "--exclude-standard", "-z"], cwd=ROOT
        )
        return {os.fsdecode(name) for name in files.split(b"\0") if name}
    # A GitHub ZIP can be extracted inside an unrelated repository.
    files = set()
    for directory, children, names in os.walk(ROOT):
        children[:] = [d for d in children if d not in {".git", "build", "__pycache__", "xcuserdata"}]
        files.update(str((Path(directory) / name).relative_to(ROOT)) for name in names)
    return files


patterns = {
    "private signing key": rb"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----",
    "GitHub access token": rb"\b(?:gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{40,})",
    "literal user home path": rb"/Users/[A-Za-z0-9._-]+/",
    "unresolved merge conflict": rb"(?m)^(?:<<<<<<< |>>>>>>> )",
}
private_suffixes = (".p12", ".pfx", ".key", ".keychain", ".keychain-db", ".pkg", ".mobileprovision")
files = project_files()
failures = []
for name in sorted(files):
    path = ROOT / name
    if path.is_symlink() or ROOT not in path.resolve().parents:
        failures.append(f"{name}: review symbolic link before sharing")
        continue
    if not path.is_file():
        failures.append(f"{name}: missing file")
        continue
    if name.lower().endswith(private_suffixes) or path.name == ".env" or ".app" in path.suffixes:
        failures.append(f"{name}: private or machine-specific build artifact")
    data = path.read_bytes()
    for description, pattern in patterns.items():
        if re.search(pattern, data):
            failures.append(f"{name}: {description}")
    if path.suffix == ".md":
        for link in re.findall(r'\]\(([^)]+)\)|(?:src|srcset|href)="([^"]+)"', data.decode()):
            url = urlsplit(link[0] or link[1])
            if url.scheme or url.netloc or not url.path:
                continue
            target = (path.parent / unquote(url.path)).resolve()
            if ROOT not in target.parents or not target.exists():
                failures.append(f"{name}: invalid local link {url.path}")

try:
    meta = json.loads((ROOT / "fork.json").read_text())
    version = meta["base_tag"].removeprefix("v")
    project = (ROOT / "Stats.xcodeproj/project.pbxproj").read_text()
    info = plistlib.loads((ROOT / "Stats/Supporting Files/Info.plist").read_bytes())
    if f"MARKETING_VERSION = {version};" not in project:
        failures.append("Xcode marketing version differs from fork.json")
    if not info.get("StatsLocalRepairBuild", "").endswith("-" + version):
        failures.append("Custom updater marker is missing or out of date")
    for key in ("base_commit", "base_tree"):
        if not re.fullmatch("[0-9a-f]{40}", meta[key]):
            failures.append(f"fork.json: invalid {key}")
    if meta["base_tag"] not in (ROOT / "README.md").read_text():
        failures.append("README release link differs from fork.json")
except (OSError, KeyError, ValueError, plistlib.InvalidFileException) as error:
    failures.append(f"Cannot validate release metadata: {error}")

if failures:
    print("\n".join(failures), file=sys.stderr)
    raise SystemExit(1)
print(f"PASS: checked {len(files)} files for common private artifacts, merge conflicts, local links and version consistency.")
