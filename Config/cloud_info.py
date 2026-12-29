"""Prepare a development Info.plist or verify an archived release.

Debug runs prepare automatically. For a local Release build of Capso Dev, use
-D CAPSO_DEV_PREVIEW and set INFOPLIST_FILE to the output of this build phase:
python3 Config/cloud_info.py App/Resources/Info.plist Config/Cloud.local.plist "$TEMP_DIR/DevInfo.plist"

Without a local origin or the CloudPreviewEnabled preference, development builds
hide Cloud. A regular Release reads only the tracked Info.plist, including in CI.
"""

import plistlib
import re
import sys
from pathlib import Path

PRODUCTION_ORIGIN = "https://api.awesomemacapp.com"
KEYS = ("CapsoCloudURL",)


def prepare(source, local, output):
    info = plistlib.loads(source.read_bytes())
    values = plistlib.loads(local.read_bytes()) if local.exists() else {}
    for key in KEYS:
        info.pop(key, None)
        if isinstance(values.get(key), str) and values[key].strip():
            info[key] = values[key].strip()
    data = plistlib.dumps(info)
    if not output.exists() or output.read_bytes() != data:
        output.write_bytes(data)


def check_settings(value):
    # Check nested settings too. Never include a configuration value in diagnostics.
    if isinstance(value, dict):
        for key, item in value.items():
            name = key.casefold()
            if (name.startswith("capso") or name.endswith("key")
                    or any(word in name for word in ("secret", "token", "password", "credential"))):
                raise SystemExit("Unexpected service configuration in release bundle")
            check_settings(item)
    elif isinstance(value, list):
        for item in value:
            check_settings(item)
    elif isinstance(value, str) and "://" in value:
        raise SystemExit("Unexpected endpoint in release bundle")


def verify(bundle_info):
    info = plistlib.loads(bundle_info.read_bytes())
    if info.pop("CapsoCloudURL", None) != PRODUCTION_ORIGIN:
        raise SystemExit("Missing or incorrect production Cloud origin")

    # Sparkle uses a public verification key and its own update feed.
    source = Path(__file__).resolve().parents[1] / "App/Resources/Info.plist"
    expected = plistlib.loads(source.read_bytes())
    for key in ("SUPublicEDKey", "SUFeedURL"):
        if key in info and info.pop(key) != expected[key]:
            raise SystemExit("Unexpected update configuration in release bundle")
    if "CapsoBuildCommit" in info and not re.fullmatch(r"[0-9a-f]{40}", str(info.pop("CapsoBuildCommit"))):
        raise SystemExit("Unexpected build identifier in release bundle")
    check_settings(info)
    if bundle_info.parent.name == "Contents":
        for path in bundle_info.parent.rglob("*"):
            if (path.name.lower() in ("cloud.local.plist", "cloud.example.plist", ".env", ".dev.vars")
                    or path.suffix.lower() in (".p8", ".p12", ".pem", ".key")):
                raise SystemExit("Development configuration or signing material in release bundle")


if __name__ == "__main__":
    if len(sys.argv) == 2:
        verify(Path(sys.argv[1]))
    else:
        prepare(*map(Path, sys.argv[1:]))
