#!/usr/bin/env python3
"""Check localizations, find unused keys and fill missing keys from English."""
import argparse
import os
from pathlib import Path
import re
import sys


KEY_RE = re.compile(r'^\s*"((?:[^"\\]|\\.)*)"\s*=')
CODE_KEY_RE = re.compile(r'(?:localizedString|NSLocalizedString)\(\s*"((?:[^"\\]|\\.)*)"')
STRING_RE = re.compile(r'"((?:[^"\\]|\\.)*)"')
INTERP_RE = re.compile(r'\\\([^()]*(?:\([^()]*\)[^()]*)*\)')


def unescape(s):
    return s.replace('\\"', '"').replace("\\n", "\n").replace("\\\\", "\\")


def dictionary(lines):
    parsed_lines = {}
    for i, line in enumerate(lines):
        stripped = line.strip()
        if not stripped or stripped.startswith("//"):
            continue
        m = KEY_RE.match(line)
        if not m:
            continue
        rest = line[m.end():]
        start = rest.find('"')
        if start == -1:
            continue
        end = start + 1
        while end < len(rest):
            if rest[end] == "\\":
                end += 2
                continue
            if rest[end] == '"':
                break
            end += 1
        raw = rest[start + 1:end]
        parsed_lines[i] = {
            "key": unescape(m.group(1)),
            "value": unescape(raw),
        }
    return parsed_lines


def key_positions(parsed_lines):
    positions = {}
    for i in sorted(parsed_lines):
        positions.setdefault(parsed_lines[i]["key"], []).append(i)
    return positions


class Localization:
    def __init__(self):
        self.path = Path(__file__).resolve().parents[2] / "Stats/Supporting Files"
        self.languages = sorted(p.name for p in self.path.glob("*.lproj") if p.is_dir())

    def en_file(self):
        with open(f"{self.path}/en.lproj/Localizable.strings", "r") as f:
            en_file = f.readlines()
        if not dictionary(en_file):
            sys.exit("English localization is missing or empty.")
        return en_file

    def check(self):
        en_file = self.en_file()
        en_dict = dictionary(en_file)
        en_by_key = {}
        for item in en_dict.values():
            en_by_key[item["key"]] = item["value"]
        en_keys = set(en_by_key)

        total_errors = 0
        for lang in self.languages:
            with open(f"{self.path}/{lang}/Localizable.strings", "r") as f:
                file = f.readlines()
            name = lang.replace(".lproj", "")
            lang_dict = dictionary(file)
            lang_key_positions = key_positions(lang_dict)
            lang_keys = set(lang_key_positions)

            errors = []
            warnings = []

            for k in sorted(en_keys - lang_keys):
                errors.append(f"missing key \"{k}\"")

            for k in sorted(lang_key_positions.items()):
                key, positions = k
                if len(positions) > 1:
                    lines = ", ".join(str(p + 1) for p in positions)
                    errors.append(f"duplicate key \"{key}\" on lines {lines}")

            for k in sorted(lang_keys - en_keys):
                warnings.append(f"extra key \"{k}\" not in en.lproj")

            if not errors and not warnings:
                continue

            total_errors += len(errors)
            print(f"\n=== {name} ===")
            if errors:
                print(f"  {len(errors)} error(s):")
                for e in errors:
                    print(f"    - {e}")
            if warnings:
                print(f"  {len(warnings)} warning(s):")
                for w in warnings:
                    print(f"    - {w}")

        if total_errors:
            sys.exit(f"\nFound {total_errors} error(s) across {len(self.languages)} language(s).")
        print(f"Checked {len(en_keys)} keys across {len(self.languages)} language files.")

    def fix(self):
        en_file = self.en_file()
        en_dict = dictionary(en_file)
        en_by_key = {}
        for item in en_dict.values():
            en_by_key[item["key"]] = item["value"]

        for lang in self.languages:
            lang_path = f"{self.path}/{lang}/Localizable.strings"
            with open(lang_path, "r") as f:
                lines = f.readlines()
            lang_dict = dictionary(lines)
            lang_keys = {item["key"] for item in lang_dict.values()}
            missing = en_by_key.keys() - lang_keys

            if not missing:
                continue

            missing_by_index = {}
            for i, item in en_dict.items():
                if item["key"] in missing:
                    missing_by_index[i] = item["key"]

            new_lines = lines[:]
            for i in sorted(missing_by_index):
                k = missing_by_index[i]
                line = f"\"{self._strings_escape(k)}\" = \"{self._strings_escape(en_by_key[k])}\";\n"
                if i < len(new_lines):
                    new_lines.insert(i, line)
                else:
                    new_lines.append(line)

            with open(lang_path, "w") as f:
                f.write("".join(new_lines))
            print(f"Added {len(missing)} missing key(s) to {lang.replace('.lproj', '')}")

        self.check()

    def scan(self, clean=False, accept=False):
        repo_root = os.path.dirname(os.path.dirname(self.path))
        code_dirs = ["Stats", "Kit", "Modules", "Widgets", "SMC", "LaunchAtLogin"]
        skip_parts = {"build", ".build", "DerivedData", "Pods", "xcloc", "xcarchive"}

        en_keys = set()
        for line in self.en_file():
            m = KEY_RE.match(line)
            if m:
                en_keys.add(unescape(m.group(1)))

        code_keys = {}
        literals = set()
        interp_patterns = []
        for d in code_dirs:
            base = os.path.join(repo_root, d)
            if not os.path.isdir(base):
                continue
            for root, dirs, files in os.walk(base):
                dirs[:] = [x for x in dirs if x not in skip_parts and not x.endswith(".lproj")]
                for name in files:
                    if not name.endswith(".swift"):
                        continue
                    full = os.path.join(root, name)
                    try:
                        with open(full, "r", encoding="utf-8") as f:
                            text = f.read()
                    except (UnicodeDecodeError, OSError):
                        continue
                    for m in STRING_RE.finditer(text):
                        literals.add(unescape(m.group(1)))
                    for m in CODE_KEY_RE.finditer(text):
                        key = unescape(m.group(1))
                        if not key:
                            continue
                        if "\\(" in key:
                            segs = INTERP_RE.split(key)
                            interp_patterns.append(re.compile("^" + ".*".join(re.escape(s) for s in segs) + "$"))
                        else:
                            code_keys.setdefault(key, os.path.relpath(full, repo_root))

        def used(k):
            return k in literals or k in code_keys or any(p.match(k) for p in interp_patterns)

        missing = sorted(k for k in code_keys if k not in en_keys)
        unused = sorted(k for k in en_keys if not used(k))

        print(f"Found {len(code_keys)} localized string(s) in code, {len(en_keys)} key(s) in en.lproj.")

        if missing:
            print(f"\n{len(missing)} string(s) used in code but missing from en.lproj:")
            for k in missing:
                print(f"  \"{k}\"  ({code_keys[k]})")

        if unused:
            print(f"\n{len(unused)} key(s) in en.lproj not found as a string literal anywhere in code (possibly dead):")
            for k in unused:
                print(f"  \"{k}\"")

        if clean and unused:
            self._delete_keys(set(unused), accept=accept)
            return

        if missing or unused:
            sys.exit(f"\nFound {len(missing)} string(s) missing from en.lproj and {len(unused)} unused key(s).")
        print("\nAll localized strings in code are present in en.lproj.")

    def _delete_keys(self, keys, accept=False):
        if not accept:
            answer = input(f"Delete {len(keys)} key(s) from all {len(self.languages)} translation file(s)? [y/N]: ").strip().lower()
            if answer not in ("y", "yes"):
                print("Aborted, nothing deleted.")
                return

        for lang in self.languages:
            lang_path = f"{self.path}/{lang}/Localizable.strings"
            with open(lang_path, "r") as f:
                lines = f.readlines()
            kept = []
            removed = 0
            for line in lines:
                m = KEY_RE.match(line)
                if m and unescape(m.group(1)) in keys:
                    removed += 1
                    continue
                kept.append(line)
            if removed:
                with open(lang_path, "w") as f:
                    f.write("".join(kept))
                print(f"Removed {removed} key(s) from {lang.replace('.lproj', '')}")
        print(f"Deleted {len(keys)} dead key(s) from all translations.")

    def _strings_escape(self, value):
        s = "" if value is None else str(value)
        s = s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")
        return s


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("check", "fix", "scan"), nargs="?", default="check")
    parser.add_argument("--clean", action="store_true", help="offer to remove unused keys during scan")
    parser.add_argument("--accept", action="store_true", help="skip confirmation for scan --clean")
    args = parser.parse_args()
    if args.clean and args.command != "scan":
        parser.error("--clean requires scan")
    if args.accept and not args.clean:
        parser.error("--accept requires scan --clean")
    project = Localization()
    if args.command == "scan":
        project.scan(clean=args.clean, accept=args.accept)
    elif args.command == "fix":
        project.fix()
    else:
        project.check()
