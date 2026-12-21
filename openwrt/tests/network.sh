#!/bin/sh
# Офлайн-тесты платформенного слоя. Устройства, nft и часы подменены.
# shellcheck disable=SC2034,SC1090,SC1091
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/rz-openwrt-network.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
DIR=$work
. ./src/lib/devices.sh
. ./openwrt/network.sh
. ./openwrt/init/razvilka
RUNTIME=$work
NFT_STATE=$work/nft6
log() { echo "$*" >> "$work/log"; }

: > "$DIR/direct.resolved"
printf '192.0.2.1\n192.0.2.10\n' > "$DIR/vpn.resolved"
openwrt_vpn_only > "$work/addresses"
cmp "$work/addresses" "$DIR/vpn.resolved"
echo 192.0.2.1 > "$DIR/direct.resolved"
[ "$(openwrt_vpn_only)" = 192.0.2.10 ]
echo 'PASS: empty direct list and exact VPN overrides in BusyBox'

load_static_config() {
    WAN_AUTO=$auto LAN_AUTO=$auto LAN_IP_AUTO=$auto
    VPN_IF=wg0 VPN2_IF=wg1 ISP_IF=eth1 LAN_IF=br-old LAN_IP=192.168.10.1
    CAPTIVE_STUB=1
}
ubus() {
    case "$*" in
        '-t 2 call network.interface.wan status') echo "$wan" ;;
        '-t 2 call network.interface.lan status') echo "$lan" ;;
        *) return 1 ;;
    esac
}
jsonfilter() {
    case "$1" in
        -e) cat ;;
        -s)
            case "$4" in
                '@.l3_device') echo "${2% *}" ;;
                '@["ipv4-address"][0].address') echo "${2#* }" ;;
                *) return 1 ;;
            esac ;;
        *) return 1 ;;
    esac
}
auto=1 wan=pppoe-wan lan='br-lan 192.168.1.1'
load_router_config
[ "$ISP_IF $LAN_IF $LAN_IP $CAPTIVE_STUB" = 'pppoe-wan br-lan 192.168.1.1 0' ]
wan=wg0 lan='eth1 0.0.0.0'
load_router_config
[ "$ISP_IF $LAN_IF $LAN_IP" = 'eth1 br-old 192.168.10.1' ]
wan='' lan=''
load_router_config
[ "$ISP_IF $LAN_IF $LAN_IP" = 'eth1 br-old 192.168.10.1' ]
auto=0 wan=eth2 lan='br-lan 192.168.1.1'
load_router_config
[ "$ISP_IF $LAN_IF $LAN_IP" = 'eth1 br-old 192.168.10.1' ]
echo 'PASS: dynamic netifd interfaces, unavailable network and explicit overrides'

nft() {
    case "$*" in
        '-s list table inet razvilka') cat "$work/table" ;;
        'list tables') echo 'table inet fw4' ;;
        '-f -')
            cat > "$work/transaction"
            [ ! -f "$work/fail" ] || return 1
            if [ -f "$work/table" ]; then
                grep -qx 'delete table inet razvilka' "$work/transaction" || return 1
            fi
            grep -q '^create table inet razvilka ' "$work/transaction" || return 1
            grep -q 'type filter hook forward priority -5; policy accept;' "$work/transaction" || return 1
            grep -Fq "iifname \"$LAN_IF\" ip6 daddr != { fe80::/10, fc00::/7, ff00::/8 } meta l4proto != ipv6-icmp drop" "$work/transaction" || return 1
            cat > "$work/table" <<EOF
table inet razvilka {
    comment "razvilka-ipv6-v1"
    chain forward_lan {
        type filter hook forward priority filter - 5; policy accept;
        iifname "$LAN_IF" ip6 daddr != { fc00::/7, fe80::/10, ff00::/8 } meta l4proto != ipv6-icmp drop
    }
}
EOF
            ;;
        'delete table inet razvilka') rm "$work/table" ;;
        *) return 1 ;;
    esac
}
touch "$IPV6_BLOCK_FILE"
ipv6_block_on
ipv6_block_active
rm "$work/transaction"
ipv6_block_on
[ ! -f "$work/transaction" ]
echo 'corrupt' >> "$work/table"
if ipv6_block_active; then exit 1; fi
ipv6_block_on
ipv6_block_active
LAN_IF=br-lan
touch "$work/fail"
if ipv6_block_on; then exit 1; fi
grep -Fq '"br-old"' "$work/table"
rm "$work/fail"
ipv6_block_on
ipv6_block_active
if (LAN_IF='br+";'; ipv6_block_on); then exit 1; fi
ipv6_block_off
ipv6_block_off
echo 'table inet razvilka { }' > "$work/table"
if ipv6_block_on || ipv6_block_off; then exit 1; fi
grep -Fqx 'table inet razvilka { }' "$work/table"
echo 'PASS: nftables LAN, idempotency, repair, atomic failure, ownership and cleanup'

DEVICES_FILE=$work/devices.conf
DEV_PRIO=30016 DEV_DIRECT_TABLE=1030 DEV_LIST2_TABLE=1038
FAILS=$work/fails AI_RESOLVED=$work/ai.resolved
echo '192.168.1.11|direct|primary|Phone' > "$DEVICES_FILE"
echo '192.168.1.12|vpn-list|secondary|TV' >> "$DEVICES_FILE"
echo '160.79.104.0/23' > "$AI_RESOLVED"
record() { echo "$*" >> "$work/calls"; }
ip() { return 1; }
isp_nexthop() { echo "$route"; }
scheme_running() { return 0; }
failmode() { echo "$mode"; }
kill_on() { record kill; }
mark_tunnel() { record "mark $1"; }
ipv6_block_on() { record ipv6; }
dns_apply() { record dns; }
ai_apply() { record ai; }
priority_available() { return 0; }
table_routes() { :; }
device_repair_table() { record "protect $1"; }
rule_ensure() { record "rule $*"; }
watchdog() { record watchdog; }
route='' mode=kill
openwrt_poll
[ ! -f "$work/calls" ]
touch "$RUNTIME/active"
openwrt_poll
[ "$(cat "$work/calls")" = 'kill
mark 0
ipv6
dns
ai
protect 1030
rule 30016 1030 from 192.168.1.11
protect 1038
rule 30016 1038 from 192.168.1.12' ]
route='dev ppp0'
: > "$work/calls"
openwrt_poll
[ "$(cat "$work/calls")" = 'kill
mark 0
watchdog' ]
mode=direct
: > "$work/calls"
openwrt_poll
[ "$(cat "$work/calls")" = 'mark 0
watchdog' ]
[ "$(cat "$FAILS")" = 1 ]
echo 'PASS: early boot, no WAN, policies per client, immediate VPN interface removal'

(
    # netifd can remove all early ip rules without touching the route tables.
    # The temporary firewall must stay in place until every rule is back.
    mode='kill'
    TABLE=1022 VPN_IF=wg0 LAN_IF=br-lan
    nft() {
        case "$*" in
            '-f -') cat > "$work/arm" ;;
            '-s list table inet razvilka_boot') cat "$work/current" ;;
            'delete table inet razvilka_boot') rm "$work/current" ;;
            *) return 1 ;;
        esac
    }
    dns_is_on() { return 0; }
    ai_is_on() { return 0; }
    rule_is_on() { [ "$missing" != main ]; }
    table_routes() { echo 'prohibit default metric 100'; }
    dns_ok() { [ "$missing" != dns ]; }
    ai_ok() { [ "$missing" != ai ]; }
    devices_ok() { [ "$missing" != device ]; }
    ipv6_block_active() { [ "$missing" != ipv6 ]; }
    touch "$IPV6_BLOCK_FILE"
    openwrt_arm
    grep -Fq 'iifname "br-lan"' "$work/arm"
    grep -Fq 'oifname != "wg0"' "$work/arm"
    printf 'table inet razvilka_boot {\n comment "other-owner"\n}\n' > "$work/current"
    if openwrt_disarm; then exit 1; fi
    [ -s "$work/current" ]
    printf 'table inet razvilka_boot {\n comment "razvilka-boot-v1"\n}\n' > "$work/current"
    for missing in main dns ai device ipv6; do
        if openwrt_poll; then exit 1; fi
        [ -e "$RUNTIME/boot" ] && [ -s "$work/current" ] || exit 1
    done
    missing=none
    openwrt_poll
    [ ! -e "$RUNTIME/boot" ] && [ ! -e "$work/current" ]
)
echo 'PASS: temporary boot guard survives incomplete policy setup and respects ownership'

sed "s|/tmp/razvilka/|\"\$RUNTIME\"/|g" openwrt/hotplug/90-razvilka > "$work/hotplug"
for ACTION in ifdown ifupdate ifup; do
    . "$work/hotplug"
    [ -f "$RUNTIME/pending" ]
    rm "$RUNTIME/pending"
done
ACTION=iflink
. "$work/hotplug"
[ ! -f "$RUNTIME/pending" ]
reload_service
CLI=record_cli
record_cli() {
    record "$now $1"
    if [ "$now" = 0 ]; then return 2; fi
}
read_uptime() { :; }
date() {
    if [ "$1" = -r ]; then echo 100; else echo 100000; fi
}
sleep() {
    case "$now" in
        0) now=5 ;;
        5) now=65 ;;
        65) now=300 ;;
        300) now=302 ;;
        302) now=3600 ;;
        3600) now=3602 ;;
        *) rm -f "$RUNTIME/active" ;;
    esac
}
: > "$work/calls"
now=0
worker
[ "$(cat "$work/calls")" = '0 openwrt-poll
5 openwrt-poll
65 openwrt-poll
300 openwrt-poll
302 update
3600 openwrt-poll
3602 lists' ]
RZ_UPGRADE=1 service_stopped
[ "$(tail -1 "$work/calls")" = '3602 lists' ]
RZ_UPGRADE=0 service_stopped
[ "$(tail -1 "$work/calls")" = '3602 service-stop' ]
echo 'PASS: hotplug, watchdog, lock contention, update scheduler and upgrade'
