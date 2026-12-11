#!/usr/bin/env python3
"""Compile Stats with Apple's developer tools without installing or starting it."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys

FRAMEWORKS = ("Kit", "Sensors", "RAM", "Net", "GPU", "CPU", "Battery",
              "Bluetooth", "Disk", "Clock", "Remote")
DEFAULT_TARGETS = FRAMEWORKS + ("Stats", "SMC", "Helper", "LaunchAtLogin")

parser = argparse.ArgumentParser(
    description=__doc__,
    epilog="STATS_SOURCE selects the checkout. STATS_BUILD_DIR selects the output "
           "directory (default build/local). STATS_LOCAL_ADMIN_HELPER uses 1 for "
           "the local helper (default) or 0 for the upstream helper.",
)
parser.add_argument("--plan", action="store_true",
                    help="check the SDK, project and input files without compiling")
parser.add_argument("--app", action="store_true",
                    help="assemble and locally sign the Stats History monitoring app")
parser.add_argument("targets", nargs="*", metavar="TARGET",
                    help="build specific targets and required frameworks. "
                         "Defaults to all 15 targets: " + ", ".join(DEFAULT_TARGETS))
options = parser.parse_args()
if options.app and options.targets:
    parser.error("--app selects its own targets. Omit individual target names.")
if sys.platform != "darwin":
    parser.error("This build requires macOS and Apple developer tools.")
unknown = set(options.targets) - set(DEFAULT_TARGETS) - {"WidgetsExtension"}
if unknown:
    parser.error("Unknown target(s) " + ", ".join(sorted(unknown)) + ". Use --help to see targets.")

mode = "1" if options.app else os.environ.get("STATS_LOCAL_ADMIN_HELPER", "1")
if mode not in ("0", "1"):
    parser.error("STATS_LOCAL_ADMIN_HELPER must be 1 (local) or 0 (upstream).")
SWIFT_FLAGS = ["-D", "STATS_LOCAL_ADMIN_HELPER"] if mode == "1" else []
if options.app:
    SWIFT_FLAGS += ["-D", "STATS_HISTORY_ONLY"]

SRC = Path(os.environ.get("STATS_SOURCE") or Path(__file__).resolve().parents[2]).expanduser().resolve()
OUT = Path(os.environ.get("STATS_BUILD_DIR") or SRC / "build/local").expanduser().resolve()
if options.app:
    destination = Path(os.environ.get("STATS_BUILD_DIR") or SRC / "build").expanduser().resolve()
    OUT = destination / "history-build"
    options.targets = ["Stats"]
    if OUT.is_symlink() or (OUT / "Frameworks").is_symlink():
        parser.error("Use a fresh output directory without symbolic links for history-build or Frameworks.")
FW = OUT / "Frameworks"
if OUT == SRC or OUT in SRC.parents or any(p.suffix.lower() == ".app" for p in (OUT, *OUT.parents)):
    parser.error("Choose a separate STATS_BUILD_DIR outside any app bundle.")
project = SRC / "Stats.xcodeproj/project.pbxproj"
if not project.is_file():
    parser.error(f"Missing {project}. Check STATS_SOURCE or clone the complete repository.")
if options.app:
    for path in ("Kit/plugins/Store.swift", "Kit/helpers.swift", "SMC/smc.swift",
                 "Modules/Sensors/main.swift", "Stats/AppDelegate.swift"):
        if "STATS_HISTORY_ONLY" not in (SRC / path).read_text():
            parser.error(f"{path} lacks the monitoring build option. Check STATS_SOURCE.")
try:
    SDK = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
except (OSError, subprocess.CalledProcessError):
    parser.error("Cannot find the macOS SDK. Check xcode-select -p or install tools with xcode-select --install.")
os.environ["SDKROOT"] = SDK
ARCH = os.uname().machine
TARGET = f"{ARCH}-apple-macos12.0"

try:
    spec = json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", str(project)]))
except (subprocess.CalledProcessError, ValueError):
    parser.error(f"Cannot read {project}. Check for unresolved merge conflicts.")
objects = spec["objects"]
targets = {v["name"]: v for v in objects.values() if v.get("isa") == "PBXNativeTarget"}
paths = {}


def visit(key, parent=SRC):
    entry = objects[key]
    base = SRC if entry.get("sourceTree") == "SOURCE_ROOT" else parent
    paths[key] = base / entry.get("path", "")
    for child in entry.get("children", []):
        visit(child, paths[key])


def sources(name):
    files = []
    for phase in targets[name]["buildPhases"]:
        group = objects[phase]
        if group["isa"] != "PBXSourcesBuildPhase":
            continue
        for item in group["files"]:
            ref = objects[item]["fileRef"]
            path = paths[ref] if ref in paths else SRC / objects[ref]["path"]
            if not path.is_file():
                parser.error(f"Missing source for {name}: {path}")
            # Swift 5 embeds the source argument verbatim in #file literals.
            # Pass project-relative inputs to keep local paths out of the app.
            files.append(path.relative_to(SRC))
    if not files:
        parser.error(f"No sources found for {name} in {project}.")
    return files


# Build dependencies in the same invocation, even for a single requested target.
# This avoids linking stale modules compiled under another helper configuration.
plan = {}


def schedule(name):
    if name in plan:
        return
    if name not in targets:
        parser.error(f"Missing target {name} in {project}.")
    for dep in targets[name]["dependencies"]:
        dependency = objects[objects[dep]["target"]]
        if dependency["productType"] == "com.apple.product-type.framework":
            schedule(dependency["name"])
    plan[name] = sources(name)


def run(args, name):
    print("Building", name, flush=True)
    logfile = OUT / (name + ".log")
    with logfile.open("w") as log:
        print(shlex.join(map(str, args)), file=log, flush=True)
        result = subprocess.run(args, cwd=SRC, stdout=log, stderr=subprocess.STDOUT)
    if result.returncode:
        print(logfile.read_text(errors="replace")[-18000:], file=sys.stderr)
        raise SystemExit(f"{name} failed. Full log at {logfile}")


def swiftc(name, output):
    target = f"{ARCH}-apple-macos14.0" if name == "WidgetsExtension" else TARGET
    return ["xcrun", "swiftc", "-swift-version", "5", "-sdk", SDK, "-target", target,
            "-O", "-whole-module-optimization", "-module-name", name,
            "-module-cache-path", OUT / "module-cache", "-F", FW, "-o", output,
            "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]


def framework(name):
    bundle = FW / (name + ".framework")
    version = bundle / "Versions/A"
    modules = version / "Modules"
    moddir = modules / (name + ".swiftmodule")
    moddir.mkdir(parents=True, exist_ok=True)
    for link, dest in [("Versions/Current", "A"), (name, "Versions/Current/" + name),
                       ("Modules", "Versions/Current/Modules"), ("Headers", "Versions/Current/Headers")]:
        path = bundle / link
        if path.is_symlink() and os.readlink(path) == dest:
            continue
        if path.exists() or path.is_symlink():
            raise SystemExit(f"Unexpected framework link at {path}. Choose a fresh STATS_BUILD_DIR.")
        path.symlink_to(dest)

    inputs = []
    for path in plan[name]:
        if path.suffix == ".swift":
            inputs.append(path)
            continue
        obj = OUT / f"{name}-{path.stem}.o"
        args = ["xcrun", "clang++" if name == "Kit" else "clang", "-fobjc-arc",
                "-fmodules", "-isysroot", SDK, "-target", TARGET, "-c", "-o", obj]
        if name == "Kit":
            args += ["-x", "objective-c++", "-std=gnu++14", "-I", SRC / "Kit/lldb/include"]
        run(args + [path], obj.stem)
        inputs.append(obj)

    args = swiftc(name, version / name)
    args += ["-parse-as-library", "-emit-library", "-emit-module", "-emit-module-path",
             moddir / (ARCH + "-apple-macos.swiftmodule"),
             "-Xlinker", "-install_name", "-Xlinker", f"@rpath/{name}.framework/Versions/A/{name}",
             "-Xlinker", "-compatibility_version", "-Xlinker", "1",
             "-Xlinker", "-current_version", "-Xlinker", "1",
             "-Xlinker", "-rpath", "-Xlinker", "@loader_path/Frameworks"]
    if name == "Kit":
        headers = version / "Headers"
        headers.mkdir(exist_ok=True)
        shutil.copy2(SRC / "Kit/Supporting Files/Kit.h", headers / "Kit.h")
        shutil.copy2(SRC / "Kit/lldb/lldb.h", headers / "lldb.h")
        (modules / "module.modulemap").write_text(
            'framework module Kit { umbrella header "Kit.h" export * module * { export * } }\n')
        args += ["-import-underlying-module", "-I", SRC / "Kit/lldb/include",
                 "-L", SRC / "Kit/lldb", "-lleveldb", "-lc++"]
    else:
        args += ["-framework", "Kit"]
        bridge = {"CPU": "bridge.h", "GPU": "bridge.h", "Sensors": "bridge.h", "Disk": "header.h"}
        if name in bridge:
            args += ["-import-objc-header", SRC / "Modules" / name / bridge[name]]
        if name in ("CPU", "GPU", "Sensors"):
            args += ["-lIOReport"]
    run(args + SWIFT_FLAGS + inputs, name)


def executable(name):
    args = swiftc(name, OUT / name)
    if name in ("Stats", "WidgetsExtension"):
        args += ["-parse-as-library"]
        linked = FRAMEWORKS if name == "Stats" else ("CPU", "GPU", "RAM", "Disk", "Net")
        for module in linked:
            args += ["-framework", module]
    if name == "WidgetsExtension":
        args += ["-application-extension", "-Xlinker", "-rpath", "-Xlinker",
                 "@executable_path/../../../../Frameworks"]
    if name == "SMC":
        args += ["-framework", "IOKit"]
    if name == "Helper":
        for section, plist in [("__info_plist", "Info.plist"), ("__launchd_plist", "Launchd.plist")]:
            args += ["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker",
                     section, "-Xlinker", SRC / "SMC/Helper" / plist]
    run(args + SWIFT_FLAGS + plan[name], name)


visit(objects[spec["rootObject"]]["mainGroup"])
for name in options.targets or DEFAULT_TARGETS:
    schedule(name)
variant = "Stats History (monitoring only)" if options.app else f"STATS_LOCAL_ADMIN_HELPER={mode}"
print(f"SDK {SDK}\nTarget {TARGET}, {variant}\nOutput {OUT}")
print(f"{len(plan)} targets: {', '.join(plan)}", flush=True)
if not options.plan:
    FW.mkdir(parents=True, exist_ok=True)
    if options.app:
        # Each monitoring framework depends only on Kit. Limit simultaneous
        # compilers on low-memory Macs and wait for every module before linking.
        framework("Kit")
        with ThreadPoolExecutor(max_workers=min(3, os.cpu_count() or 1)) as pool:
            list(pool.map(framework, FRAMEWORKS[1:]))
        executable("Stats")
        from app import assemble
        assemble(SRC, OUT, destination, FRAMEWORKS, objects, targets)
    else:
        for name in plan:
            if targets[name]["productType"] == "com.apple.product-type.framework":
                framework(name)
            else:
                executable(name)
        print(f"Built {len(plan)} targets in {OUT}. No app or helper was installed.")
