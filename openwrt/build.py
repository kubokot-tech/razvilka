#!/usr/bin/env python3
"""Build a standalone OpenWrt installer without writing to the Keenetic tree."""
import base64
import gzip
import io
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile

PORT = Path(__file__).resolve().parent
ROOT = PORT.parent
SRC = ROOT / "src"
DIST = ROOT / "dist"
MODULES = "core lock ai dns vpn devices lists kill web backup".split()
# Keep caches needed after a reboot (endpoints, country and domain lists) on
# persistent storage. Logs, the shared CLI/CGI lock and route batches live in RAM.
VOLATILE = (
    "state force_state fails kill_active killtest_until last_check tunnel_state "
    ".lockf .lock-skips .vpn-cache.lock .dns-owned batch force.batch kill.batch "
    "kill.guard.batch ai.batch ai.fallback.batch dns.batch dns.fallback.batch "
    "devices.state devices.rules devices.$table.batch devices.$t.batch "
    "devices.$t.fallback.batch"
).split()


def runtime_paths(text):
    for name in VOLATILE:
        text = text.replace("$DIR/" + name, "/tmp/razvilka/" + name)
    return text


def replace_once(text, old, new):
    # Fail the build if a future change in the common source breaks an adapter.
    if text.count(old) != 1:
        raise ValueError(f"OpenWrt adapter needs updating for {old!r}")
    return text.replace(old, new)


def omit(text, start, end=None):
    """Omit a platform-specific section replaced by the OpenWrt modules."""
    i = text.index("\n" + start)
    j = text.index("\n" + end, i + 1) if end else len(text)
    return text[:i] + text[j:]


def module(name):
    text = (SRC / "lib" / f"{name}.sh").read_text()
    if name == "core":
        text = re.sub(r"^export PATH=.*$", "export PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root",
                      text, flags=re.M)
        text = text.replace("/opt/var/log/razvilka.log", "/tmp/razvilka/razvilka.log")
        text = text.replace("/opt/razvilka", "/etc/razvilka")
        text = omit(text, "# Ставится инсталлятором", "RAZVILKA_VERSION=")
        text = omit(text, "                    'Пример для установки из релиза", "            else")
        text = text.replace("из поля Endpoint.' " + chr(92), "из поля Endpoint.' >&2")
        text = replace_once(text, "load_router_config() {", """umask 077
mkdir -p /tmp/razvilka || exit 1
[ ! -L /tmp/razvilka ] && [ "$(ls -nd /tmp/razvilka | awk '{print $3}')" = 0 ] || exit 1
load_static_config() {""")
    elif name == "lock":
        text = replace_once(text, "watchdog)", "watchdog|openwrt-poll|openwrt-arm)")
        text = replace_once(text, "uninstall)", "uninstall|openwrt-cleanup)")
    elif name == "kill":
        text = omit(text, "CAPTIVE_CHAIN=", "kill_on() {")
        text = omit(text, "html_escape()")
    elif name == "backup":
        text = omit(text, "restore_prepare_web() (", "restore_apply() (")
        # OpenWrt does not manage a Keenetic br0 alias or edit DNS via ndmc.
        text = omit(text, '    if [ "$prev_alias" != "$ALIAS_IP" ]',
                    '    if [ -f "$DIR/lighttpd.conf" ] &&')
        text = text.replace("/opt/bin/tar", "tar")
        text = text.replace("/opt/etc/init.d/S81razvilka-web", "/etc/init.d/razvilka-web")
        text = replace_once(text, 'k=="CAPTIVE_STUB"',
                            'k ~ /^(CAPTIVE_STUB|WAN_AUTO|LAN_AUTO|LAN_IP_AUTO)$/')
        text = replace_once(text, r'cmd ~ /^\/opt\/etc\/init\.d\/S[0-9][0-9][A-Za-z0-9_-]+ restart$/ ||', '')
    elif name == "web":
        text = omit(text, "alias_on() {", "TUNNEL_STATE=")
        text, count = re.subn(r"^        ip6tables -C FORWARD .*? [\\]$",
                              lambda _: "        ipv6_block_active " + chr(92), text, flags=re.M)
        if count != 1:
            raise ValueError("Check IPv6 diagnostics in src/lib/web.sh")
    elif name == "main":
        text = replace_once(text, 'touch "$DIR/.service-stopped" && stop_main service',
                            'touch "$DIR/.service-stopped" && stop_main service && openwrt_disarm')
        text = replace_once(text, "    netfilter)", """    openwrt-cleanup) openwrt_cleanup ;;
    openwrt-arm) openwrt_arm ;;
    openwrt-poll) openwrt_poll ;;
    netfilter)""")
    if name in ("lists", "kill"):
        # OpenWrt BusyBox grep -vxF -f EMPTY drops every line.
        original = 'grep -vxF -f "$DIR/direct.resolved" "$DIR/vpn.resolved"'
        if text.count(original) != (2 if name == "lists" else 1):
            raise ValueError(f"Check OpenWrt VPN list handling in {name}")
        text = text.replace(original, "openwrt_vpn_only")
    return runtime_paths(text)


def stage(dest, version):
    modules = [module(name) for name in MODULES]
    modules += [(PORT / name).read_text() for name in ("network.sh", "web.sh")]
    modules.append(module("main"))
    cli = replace_once("\n".join(modules), "@VERSION@", version)
    if re.search(r"^\s*[^#\s].*(?:/opt/|\bndmc\b|\bip6?tables\b)", cli, re.M):
        raise ValueError("Unexpected firmware-specific command in OpenWrt CLI")
    (dest / "razvilka.sh").write_text(cli)
    (dest / "lock.sh").write_text(module("lock"))
    shutil.copyfile(SRC / "lib/journal.awk", dest / "journal.awk")
    for name in ("lighttpd.conf.in", "init/razvilka", "init/razvilka-web", "hotplug/90-razvilka"):
        (dest / name).parent.mkdir(exist_ok=True)
        shutil.copyfile(PORT / name, dest / name)
    www = dest / "www"
    www.mkdir()
    for path in (SRC / "www").iterdir():
        if path.suffix in (".sh", ".svg", ".css"):
            shutil.copyfile(path, www / path.name)
    subprocess.run(["sh", PORT / "web-build.sh", dest], check=True)
    index = www / "index.sh"
    index.write_text(runtime_paths(index.read_text()))


def payload(dest):
    # Reproducible tar and gzip, independent of host user, mtimes and file modes.
    data = io.BytesIO()
    with tarfile.open(fileobj=data, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        for path in sorted(dest.rglob("*")):
            if not path.is_file():
                continue
            info = tarfile.TarInfo(path.relative_to(dest).as_posix())
            info.size = path.stat().st_size
            if path.suffix == ".sh" or path.parent.name in ("init", "hotplug"):
                subprocess.run(["sh", "-n", path], check=True)
                info.mode = 0o755
            with path.open("rb") as src:
                tar.addfile(info, src)
    compressed = io.BytesIO()
    with gzip.GzipFile(fileobj=compressed, mode="wb", mtime=0) as gz:
        gz.write(data.getvalue())
    return base64.encodebytes(compressed.getvalue()).decode("ascii")


def build():
    version = (ROOT / "VERSION").read_text().strip()
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("Expected stable X.Y.Z base version")
    version += "-openwrt.1"
    DIST.mkdir(exist_ok=True)
    target = DIST / "razvilka-openwrt.sh"
    with tempfile.TemporaryDirectory(dir=DIST) as work:
        dest = Path(work) / "stage"
        dest.mkdir()
        stage(dest, version)
        template = (PORT / "setup.sh").read_text()
        installer = replace_once(template, "@VERSION@", version)
        installer = replace_once(installer, "@PAYLOAD@", "payload() { cat <<'__PAYLOAD__'\n"
                                 + payload(dest) + "__PAYLOAD__\n}")
        output = Path(work) / "installer"
        output.write_text(installer)
        subprocess.run(["sh", "-n", output], check=True)
        output.chmod(0o755)
        os.replace(output, target)
    print(f"{target.relative_to(ROOT)}  {version}  {target.stat().st_size} bytes")


if __name__ == "__main__":
    build()
