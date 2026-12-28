"""Check the processed plists, not the variables in XcodeGen's input."""

import plistlib
import re
import sys
from pathlib import Path


archive, build = sys.argv[1:]
project = Path(__file__).resolve().parents[1] / "project.yml"
version = re.search(r'^\s*MARKETING_VERSION:\s*"([0-9.]+)"\s*$', project.read_text(), re.M)
if not version:
    sys.exit("Missing marketing version in project.yml")
expected = (version[1], build)
apps = list((Path(archive) / "Products/Applications").glob("*.app"))
if len(apps) != 1:
    sys.exit(f"Expected one archived app, found {len(apps)}")
app = apps[0]
extensions = list((app / "PlugIns").glob("*.appex"))
if len(extensions) != 3:
    sys.exit(f"Expected three app extensions, found {len(extensions)}")
for bundle in [app, *extensions]:
    with (bundle / "Info.plist").open("rb") as file:
        info = plistlib.load(file)
    actual = (info.get("CFBundleShortVersionString"), info.get("CFBundleVersion"))
    if actual != expected:
        sys.exit(f"{bundle.name}: archived version and build {actual}, expected {expected}")
    print(f"{bundle.name}: {actual[0]} ({actual[1]})")
