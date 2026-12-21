#!/bin/sh
# Проверяем именно собранную панель и переиспользуем сценарии Keenetic.
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/razvilka-openwrt-web.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/src/lib" "$work/tests"
cp -R src/www "$work/src/"
cp src/lib/journal.awk src/lib/lock.sh "$work/src/lib/"
cp tests/cgi.sh tests/panel-browser.sh "$work/tests/"
sh openwrt/web-build.sh "$work/src"
if grep -nE '/opt/|Keenetic|Netcraze' "$work/src/www"/*.sh; then exit 1; fi
grep -q 'на роутерах с OpenWrt' "$work/src/www/index.sh"
grep -q '/tmp/razvilka/razvilka.log' "$work/src/www/log.sh"
sh -n openwrt/init/razvilka-web

# Фикстура LAN без доступа к интерфейсам машины, на которой идёт сборка.
. ./src/lib/devices.sh
. ./openwrt/web.sh
LAN_IF=br-lan
ISP_IF=eth1
LAN_IP=192.168.10.1
WEB_PORT=9098
ip() {
    case "$*" in
        '-4 addr show dev br-lan') echo '    inet 192.168.10.1/24 scope global br-lan' ;;
        '-4 neigh show dev br-lan') echo '192.168.10.8 lladdr 02:00:00:00:00:08 REACHABLE' ;;
        *) return 1 ;;
    esac
}
web_render openwrt/lighttpd.conf.in > "$work/lighttpd.conf"
grep -Fxq 'server.bind = "192.168.10.1"' "$work/lighttpd.conf"
grep -Fxq 'server.port = 9098' "$work/lighttpd.conf"
if grep -Eq '(@[A-Z_]+@|/opt/|\$SERVER\["socket"\])' "$work/lighttpd.conf"; then exit 1; fi
if (LAN_IP=0.0.0.0; web_render openwrt/lighttpd.conf.in) ||
    (LAN_IP=192.168.10.2; web_render openwrt/lighttpd.conf.in) ||
    (WEB_PORT=65536; web_render openwrt/lighttpd.conf.in); then exit 1; fi
neighbors | grep -Fq '192.168.10.8|02:00:00:00:00:08|'
echo 'PASS: OpenWrt panel uses its own LAN address, port and neighbors'

DIR=$work
mkdir -p "$work/new"
cp openwrt/lighttpd.conf.in "$DIR/"
RZ_TEST_LIGHTTPD=check_web_config
check_web_config() {
    [ "$1 $2" = '-tt -f' ] && cmp "$work/lighttpd.conf" "$3"
}
load_router_config() {
    LAN_IF=$saved_lan
    HOSTNAME_LAN=
    ALIAS_IP=${saved_alias:-}
    CAPTIVE_STUB=0
}
saved_lan=br-lan
restore_prepare_web "$work"
if (saved_lan=eth1; restore_prepare_web "$work") ||
    (saved_alias=192.168.10.3; restore_prepare_web "$work"); then exit 1; fi
echo 'PASS: restoring settings cannot move the panel to WAN or enable an alias'
bash "$work/tests/cgi.sh"
