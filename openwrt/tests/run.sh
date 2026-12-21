#!/bin/sh
# Offline tests. The QEMU lab is separate and needs access to the package feeds.
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/rz-openwrt.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
cp src/razvilka.sh dist/razvilka-setup.sh "$work/"
if [ -f dist/razvilka-openwrt.sh ]; then cp dist/razvilka-openwrt.sh "$work/"; fi
python3 openwrt/build.py
cmp src/razvilka.sh "$work/razvilka.sh"
cmp dist/razvilka-setup.sh "$work/razvilka-setup.sh"
echo 'PASS: OpenWrt build leaves Keenetic CLI and installer unchanged'

# Compare the actual files, independent of gzip implementations on different hosts.
python3 - "$work" <<'PY'
import base64
import io
from pathlib import Path
import sys
import tarfile

def files(installer):
    data = installer.read_bytes()
    head, body = data.split(b"cat <<'__PAYLOAD__'\n")
    encoded, tail = body.split(b"\n__PAYLOAD__\n")
    payload = base64.b64decode(b"".join(encoded.splitlines()), validate=True)
    with tarfile.open(fileobj=io.BytesIO(payload), mode="r:gz") as archive:
        members = {m.name: (m.mode, archive.extractfile(m).read()) for m in archive}
    return head, members, tail

build = files(Path("dist/razvilka-openwrt.sh"))
previous = Path(sys.argv[1], "razvilka-openwrt.sh")
if previous.exists() and files(previous) != build:
    raise SystemExit("dist/razvilka-openwrt.sh was out of date. Review the rebuilt installer.")
cli = build[1]["razvilka.sh"][1]
if b"/tmp/razvilka/.lockf" not in cli or b"@VERSION@" in cli or b"/opt/" in cli:
    raise SystemExit("Incorrect platform paths or version")
for name in ("lock.sh", "www/index.sh"):
    if b"/tmp/razvilka/.lockf" not in build[1][name][1]:
        raise SystemExit(f"Wrong lock in {name}")
Path(sys.argv[1], "cli").write_bytes(cli)
PY
version=$(cat VERSION)-openwrt.1
[ "$(sh dist/razvilka-openwrt.sh --version)" = "Razvilka $version (OpenWrt)" ]
[ "$(sh "$work/cli" --version)" = "Razvilka $version" ]
sh dist/razvilka-openwrt.sh --help | grep -q 'razvilka-openwrt.sh install'
echo 'PASS: assembled CLI, panel, lock and installer use the same platform and version'
sh openwrt/tests/network.sh
sh openwrt/tests/web.sh
