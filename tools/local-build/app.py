"""Assemble a local monitoring app from this checkout's compiled targets and artwork."""
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile

NAME = "Stats History"
IDENTIFIER = "com.quinndyer.stats-history"
TOOLS = Path(__file__).resolve().parent


def sign(bundle):
    result = subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", bundle],
                            capture_output=True, text=True)
    if result.returncode:
        raise SystemExit(f"Could not sign {bundle.name}. {result.stderr.strip()}")


def copy_executable(source, output):
    # Exclude extended attributes from the original build or a downloaded checkout.
    shutil.copyfile(source, output)
    output.chmod(0o755)


def add_framework(name, src, build, frameworks, version):
    bundle = frameworks / (name + ".framework")
    target = bundle / "Versions/A"
    resources = target / "Resources"
    resources.mkdir(parents=True)
    copy_executable(build / "Frameworks" / bundle.name / "Versions/A" / name, target / name)
    (bundle / "Versions/Current").symlink_to("A")
    (bundle / "Resources").symlink_to("Versions/Current/Resources")
    (bundle / name).symlink_to("Versions/Current/" + name)
    if name != "Kit":
        # Module.init loads its own bundle's config, including for Clock and Remote.
        shutil.copyfile(src / "Modules" / name / "config.plist", resources / "config.plist")
    info = {
        "CFBundleIdentifier": f"{IDENTIFIER}.{name}",
        "CFBundleName": name, "CFBundleExecutable": name, "CFBundlePackageType": "FMWK",
        "CFBundleInfoDictionaryVersion": "6.0", "CFBundleDevelopmentRegion": "en",
        "CFBundleShortVersionString": version, "CFBundleVersion": "1",
    }
    (resources / "Info.plist").write_bytes(plistlib.dumps(info))
    sign(bundle)


def add_resources(src, resources, work):
    assets = src / "Stats/Supporting Files"
    resources.mkdir()
    for folder in assets.glob("*.lproj"):
        target = resources / folder.name
        target.mkdir()
        shutil.copyfile(folder / "Localizable.strings", target / "Localizable.strings")

    # CLT has no actool. Use AppKit's loose-resource naming rules. The catalog
    # name can be different from the PNG filename, e.g. macbookAir4thGen.
    for imageset in (assets / "Assets.xcassets").rglob("*.imageset"):
        images = json.loads((imageset / "Contents.json").read_text())["images"]
        for image in images:
            if "filename" not in image:
                continue
            source = imageset / image["filename"]
            scale = image.get("scale", "1x")
            suffix = "" if scale == "1x" else "@" + scale
            shutil.copyfile(source, resources / (imageset.stem + suffix + source.suffix))

    icons = work / "icons"
    subprocess.run(["xcrun", "--sdk", "macosx", "swift", TOOLS / "icons.swift",
                    assets / "Stats.icon/Assets", icons], check=True)
    subprocess.run(["/usr/bin/iconutil", "-c", "icns", "-o", resources / "AppIcon.icns",
                    icons / "AppIcon.iconset"], check=True)
    for image in icons.glob("*.png"):
        shutil.copyfile(image, resources / image.name)
    shutil.copyfile(src / "LICENSE", resources / "LICENSE.txt")
    shutil.copyfile(src / "Kit/lldb/LICENSE.txt", resources / "LevelDB-LICENSE.txt")
    shutil.copyfile(src / "Kit/lldb/Snappy-LICENSE.txt", resources / "Snappy-LICENSE.txt")


def assemble(src, build, destination, frameworks, objects, targets):
    final = destination / (NAME + ".app")
    if final.is_symlink():
        raise SystemExit(f"Refusing to replace a symlink at {final}.")
    if final.exists():
        previous = final / "Contents/Info.plist"
        if not previous.is_file() or plistlib.loads(previous.read_bytes()).get("CFBundleIdentifier") != IDENTIFIER:
            raise SystemExit(f"Move the unrelated item at {final} before building.")

    configurations = objects[targets["Stats"]["buildConfigurationList"]]["buildConfigurations"]
    settings = next(objects[key]["buildSettings"] for key in configurations if objects[key]["name"] == "Release")
    version = settings["MARKETING_VERSION"]
    info = plistlib.loads((src / "Stats/Supporting Files/Info.plist").read_bytes())
    info.pop("SMPrivilegedExecutables", None)
    info.pop("TeamId", None)
    info.update({
        "CFBundleDisplayName": NAME, "CFBundleName": NAME, "CFBundleExecutable": NAME,
        "CFBundleIdentifier": IDENTIFIER, "CFBundleShortVersionString": version,
        "CFBundleDevelopmentRegion": "en", "CFBundleIconFile": "AppIcon.icns",
        "LSMinimumSystemVersion": settings["MACOSX_DEPLOYMENT_TARGET"],
        "NSAppleEventsUsageDescription": "Open a selected date in Calendar.",
    })
    with tempfile.TemporaryDirectory(prefix="assemble-", dir=destination) as temp:
        work = Path(temp)
        app = work / final.name
        contents = app / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        (contents / "Info.plist").write_bytes(plistlib.dumps(info))
        copy_executable(build / "Stats", contents / "MacOS" / NAME)
        for name in frameworks:
            add_framework(name, src, build, contents / "Frameworks", version)
        add_resources(src, contents / "Resources", work)
        sign(app)
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--deep", app], check=True)
        # Only replace a prior local build once the complete new bundle verifies.
        if final.exists():
            final.rename(work / "previous.app")
        try:
            app.rename(final)
        except OSError:
            if (work / "previous.app").exists():
                (work / "previous.app").rename(final)
            raise
    print(f"Built and verified {final}")
