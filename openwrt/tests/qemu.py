#!/usr/bin/env python3
"""Exercise the actual installer in two disposable OpenWrt guests. No TAP or sudo."""
import base64
import concurrent.futures
import contextlib
import gzip
import hashlib
import io
from pathlib import Path
import secrets
import shlex
import shutil
import socket
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request

TESTS = Path(__file__).resolve().parent
PORT = TESTS.parent
INSTALLER = PORT.parent / "dist/razvilka-openwrt.sh"
IMAGE = "openwrt-25.12.7-x86-64-generic-ext4-combined.img.gz"
URL = "https://downloads.openwrt.org/releases/25.12.7/targets/x86/64/" + IMAGE
SHA256 = "968ef1e1c9aaa312048a13f175c9fe98de758b304fffa08cb9e61e182fca4821"
LOCAL = "127.0.0.1"


def wait_for(check, seconds=100):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if check():
            return
        time.sleep(2)
    raise RuntimeError(f"Guest did not become ready after {seconds}s")


def ports(count, socktype):
    with contextlib.ExitStack() as stack:
        sockets = [stack.enter_context(socket.socket(socket.AF_INET, socktype)) for _ in range(count)]
        for sock in sockets:
            sock.bind((LOCAL, 0))
        return [s.getsockname()[1] for s in sockets]


class Guest:
    def __init__(self, path, index, tcp, udp):
        self.dir = path
        self.serial = path / f"console{index}"
        self.port = tcp[index]
        lan = (f"user,id=lan,net=192.168.1.0/24,host=192.168.1.2,dns=192.168.1.3,"
               f"dhcpstart=192.168.1.15,hostfwd=tcp:{LOCAL}:{self.port}-192.168.1.1:22")
        if index == 0:
            lan += f",hostfwd=tcp:{LOCAL}:{tcp[2]}-192.168.1.1:98"
        link = f"socket,id=link,udp={LOCAL}:{udp[1-index]},localaddr={LOCAL}:{udp[index]}"
        self.args = [
            "qemu-system-x86_64", "-accel", "tcg", "-cpu", "max", "-m", "512", "-smp", "2",
            "-display", "none", "-monitor", "none", "-serial", f"unix:{self.serial},server=on,wait=off",
            "-drive", f"file={path}/disk.img,format=raw,if=virtio,snapshot=on",
            "-netdev", lan, "-device", "virtio-net-pci,netdev=lan",
            "-netdev", "user,id=wan", "-device", "virtio-net-pci,netdev=wan",
            "-netdev", link, "-device", f"virtio-net-pci,netdev=link,mac=52:54:00:fe:ab:0{index}",
        ]

    def __enter__(self):
        self.proc = subprocess.Popen(self.args, stdin=subprocess.DEVNULL)
        return self

    def __exit__(self, *exc):
        self.proc.terminate()
        try:
            self.proc.wait(timeout=8)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()

    def run(self, cmd, data=None, quiet=False, check=True, timeout=420):
        if self.proc.poll() is not None:
            raise RuntimeError("QEMU exited early")
        return subprocess.run([
            "ssh", "-F", "/dev/null", "-T", "-o", "ConnectTimeout=4", "-o", "BatchMode=yes",
            "-o", "IdentitiesOnly=yes", "-o", "StrictHostKeyChecking=accept-new",
            "-o", f"UserKnownHostsFile={self.dir}/known_hosts", "-o", "LogLevel=ERROR",
            "-i", self.dir / "id", "-p", str(self.port), "root@" + LOCAL, cmd
        ], input=data, capture_output=quiet, check=check, timeout=timeout)

    def ready(self):
        return self.run("ip route | grep -q '^default via .* dev eth1'", quiet=True, check=False).returncode == 0

    def prepare(self, extra=""):
        def ssh_banner():
            try:
                with socket.create_connection((LOCAL, self.port), timeout=2) as sock:
                    return sock.recv(32).startswith(b"SSH-")
            except OSError:
                return False
        wait_for(ssh_banner)
        key = (self.dir / "id.pub").read_text().strip()
        with socket.socket(socket.AF_UNIX) as conn:
            conn.connect(str(self.serial))
            conn.sendall(b"\r")
            time.sleep(1)
            cmd = f"mkdir -p /etc/dropbear; echo '{key}' >/etc/dropbear/authorized_keys; chmod 600 /etc/dropbear/authorized_keys"
            conn.sendall(cmd.encode() + b"\r")
            time.sleep(1)
        wait_for(self.ready)
        self.run("apk update >/tmp/apk.log 2>&1 && apk add ip-full kmod-wireguard wireguard-tools "
                 + extra + " >>/tmp/apk.log 2>&1 || { tail /tmp/apk.log; exit 1; }")
        return self.run("umask 077; wg genkey | tee /tmp/wgkey | wg pubkey", quiet=True).stdout.decode().strip()

    def reboot(self):
        self.run("sync; reboot", check=False)
        wait_for(lambda: not self.ready(), seconds=40)
        wait_for(self.ready)


def check_panel(port, password, filename):
    auth = base64.b64encode(f"admin:{password}".encode()).decode()

    def request(path, status, authenticated=False):
        headers = {"Authorization": "Basic " + auth} if authenticated else {}
        req = urllib.request.Request(f"http://{LOCAL}:{port}/" + path, headers=headers)
        try:
            with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(req, timeout=30) as resp:
                code, body = resp.status, resp.read()
        except urllib.error.HTTPError as error:
            code, body = error.code, b""
        if status != code:
            raise RuntimeError(f"Expected {status} from /{path}, got {code}")
        return body

    request("status", 200)
    for path in ("admin", "backup", "log/download", "index.sh", "backup.sh", "log.sh"):
        request(path, 401)
    if b"-openwrt." not in request("admin", 200, True) or not request("log/download", 200, True):
        raise RuntimeError("Missing version or empty log")
    archive = request("backup?f=" + filename, 200, True)
    with tarfile.open(fileobj=io.BytesIO(archive), mode="r:gz") as backup:
        backup.getmember("razvilka.conf")
    print("PASS: web status, authentication, log and backup downloads", flush=True)


def exercise(router, peer, web_port):
    print("Installing WireGuard on both guests...", flush=True)
    with concurrent.futures.ThreadPoolExecutor(2) as executor:
        a = executor.submit(router.prepare, "kmod-veth")
        b = executor.submit(peer.prepare)
        client_key, server_key = a.result(), b.result()
    peer.run("set -e; client=" + shlex.quote(client_key) + "; " + (TESTS / "peer.sh").read_text())
    router.run("set -e; server=" + shlex.quote(server_key) + "; " + (TESTS / "configure.sh").read_text())
    router.reboot()
    router.run("ping -I wg0 -c2 -W3 1.1.1.1")
    router.run("cat >/tmp/setup", data=INSTALLER.read_bytes())
    password = secrets.token_hex(12)
    router.run("sh /tmp/setup --yes --vpn-if wg0 --failmode kill --web-pass " + password)
    router.run("sh /tmp/setup --yes --offline --country-file /etc/razvilka/ru.cidr")
    backup = router.run("razvilka backup", quiet=True).stdout.decode().strip()
    check_panel(web_port, password, Path(backup).name)
    router.run("sh -es", data=(TESTS / "lan.sh").read_bytes())
    router.run("sh -es", data=(TESTS / "router.sh").read_bytes())
    router.run("cat >/etc/razvilka-test-lan", data=(TESTS / "lan.sh").read_bytes())
    router.run("cat >/etc/init.d/zz-razvilka-probe && chmod +x /etc/init.d/zz-razvilka-probe && "
               "/etc/init.d/zz-razvilka-probe enable && uci set network.wg0.auto=0 && uci commit network",
               data=(TESTS / "boot-probe").read_bytes())
    router.reboot()
    wait_for(lambda: router.run("test -e /tmp/probe-finished && test ! -e /tmp/razvilka/boot",
                                quiet=True, check=False).returncode == 0)
    router.run("set -e; test -s /tmp/armed-at-boot; test ! -e /sys/class/net/wg0; "
               "nft list table inet test_boot | grep -E 'iifname .*counter packets [1-9]'; "
               "nft list table inet test_boot | grep 'oifname .*counter packets 0 bytes 0 drop'; "
               "ip route get 203.0.113.12 from 192.168.1.111 iif br-lan 2>&1 | grep -i 'permission denied'; "
               "ip route get 1.1.1.1 2>&1 | grep -i 'permission denied'; "
               "ip route get 77.88.55.242 from 192.168.1.111 iif br-lan | grep 'dev eth1 table 1022'; "
               "/etc/init.d/zz-razvilka-probe disable; uci delete network.wg0.auto; uci commit network")
    print("PASS: cold start without VPN blocks protected packets before netifd is ready", flush=True)
    router.reboot()
    wait_for(lambda: router.run("ip route show table 1022 default | grep -q '^default dev wg0' && "
                                "ip rule show | grep -q '^30017:' && nft list table inet razvilka && "
                                "test ! -e /tmp/razvilka/boot && /etc/init.d/razvilka-web running",
                                quiet=True, check=False).returncode == 0)
    print("PASS: routes, AI, IPv6 and panel return after reboot", flush=True)
    router.run("cat >/tmp/setup", data=INSTALLER.read_bytes())
    router.run("sh /tmp/setup uninstall --yes --purge && ! ip rule | grep '^300[12][0-9]:' && "
               "! nft list tables | grep 'inet razvilka' && test ! -e /usr/bin/razvilka && "
               "test ! -e /etc/razvilka && ping -I wg0 -c1 -W3 1.1.1.1")
    print("PASS: uninstall removes policy rules and leaves WireGuard working", flush=True)


def main():
    subprocess.run([sys.executable, PORT / "build.py"], check=True)
    with tempfile.TemporaryDirectory(prefix="rz-vm-", dir="/tmp") as work:
        path = Path(work)
        if len(sys.argv) > 1:
            image = Path(sys.argv[1])
        else:
            image = path / IMAGE
            urllib.request.urlretrieve(URL, image)
        if hashlib.sha256(image.read_bytes()).hexdigest() != SHA256:
            raise ValueError(f"Expected the official {IMAGE}")
        with gzip.open(image) as archive, (path / "disk.img").open("wb") as disk:
            shutil.copyfileobj(archive, disk)
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "qemu", "-f", path / "id"], check=True)
        tcp, udp = ports(3, socket.SOCK_STREAM), ports(2, socket.SOCK_DGRAM)
        with Guest(path, 0, tcp, udp) as router, Guest(path, 1, tcp, udp) as peer:
            exercise(router, peer, tcp[2])


if __name__ == "__main__":
    main()
