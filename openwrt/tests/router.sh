#!/bin/sh
# Runs only in the throwaway guest created by qemu.py.
set -eu
[ -f /tmp/razvilka-qemu ] && [ -d /sys/class/net/lanport ] || exit 2
export LOCK_WAIT=60
cd /etc/razvilka
client=192.168.1.111
target=203.0.113.12
ru=77.88.55.242
route() { ip -4 route get "$1" from "$client" iif br-lan; }
via() {
    line=$(route "$1") || return 1
    printf '%s\n' "$line" | grep -F " dev $2 " | grep -F " table $3 "
}
blocked() {
    if result=$(ip -4 route get "$@" 2>&1); then echo "Unexpected route $result" >&2; return 1; fi
    echo "$result" | grep -qi 'permission denied'
}
client_ping() { ip netns exec client ping -c1 -W2 "$target" >/dev/null 2>&1; }
wait_until() {
    left=45
    until "$@"; do
        left=$((left - 1))
        if [ "$left" = 0 ]; then tail -12 /tmp/razvilka/razvilka.log; return 1; fi
        sleep 1
    done
}
live() { [ ! -f /tmp/razvilka/kill_active ] && via "$target" wg0 1022 && client_ping; }
wait_until live
via "$ru" eth1 1022
ip route get 1.1.1.1 | grep 'dev wg0 table 1009'
echo 'PASS: LAN client over WireGuard, RU over WAN, protected DNS'
/etc/init.d/firewall reload
nft list table inet razvilka | grep -q ' drop'
# Counters on both sides of the Razvilka forward hook. The second hook
# drops any surviving probe so test traffic never leaves the guest.
ip -6 addr add 2001:db8:10::1/64 dev br-lan nodad
ip -6 addr add 2001:db8:20::1/64 dev eth2 nodad
ip -n client -6 addr add 2001:db8:10::2/64 dev tv nodad
ip -n client -6 route add 2001:db8:20::/64 via 2001:db8:10::1 dev tv
nft -f - <<'RULES'
table inet test6 {
    chain before {
        type filter hook forward priority -20; policy accept;
        iifname "br-lan" ip6 daddr 2001:db8:20::55 counter
    }
    chain after {
        type filter hook forward priority -1; policy accept;
        iifname "br-lan" ip6 daddr 2001:db8:20::55 counter drop
    }
}
RULES
probe6() {
    ip netns exec client curl -g -6 --noproxy '*' -m 2 'http://[2001:db8:20::55]/' 2>/dev/null || :
}
probe6
nft list table inet test6 | grep 'counter packets 0 bytes 0 drop'
nft list table inet test6 | grep -qE 'counter packets [1-9]'
razvilka ipv6-block off
if nft list table inet razvilka 2>/dev/null; then exit 1; fi
probe6
nft list table inet test6 | grep -E 'counter packets [1-9].* drop'
razvilka ipv6-block on
nft list table inet razvilka | grep -q ' drop'
nft delete table inet test6
echo 'PASS: independent IPv6 filtering survives firewall reload'
echo "$target" >lists/vpn.list
razvilka lists
via "$target" wg0 1020
echo 'PASS: VPN overrides work with an empty direct list'
razvilka device-set "$client" vpn-list primary TV
via "$target" wg0 1037
via 8.8.8.8 eth1 1037
client_ping
echo 'PASS: TV uses VPN only for the selected address'
razvilka device-del "$client"
: >lists/vpn.list
razvilka lists
razvilka ai-on
claude=$(awk -F'|' '$1=="claude.ai" {print $2; exit}' ai.dns.map)
[ -n "$claude" ]
via "$claude" wg0 1019
echo 'PASS: resolved Claude destination has a separate route'
nft -f - <<RULES
table inet vm_count {
    chain outbound {
        type filter hook postrouting priority 90; policy accept;
        oifname "eth1" ip daddr { $target, $claude, 1.1.1.1, 9.9.9.9 } counter
    }
}
RULES
ifdown wg0
wait_until test ! -e /sys/class/net/wg0
if client_ping; then exit 1; fi
wait_until test -s /tmp/razvilka/kill_active
blocked "$target" from "$client" iif br-lan
blocked "$claude" from "$client" iif br-lan
blocked 1.1.1.1
blocked 9.9.9.9
via "$ru" eth1 1022
ip netns exec client ping -c1 -W1 "$claude" >/dev/null 2>&1 && exit 1
ping -c1 -W1 1.1.1.1 >/dev/null 2>&1 && exit 1
ping -c1 -W1 9.9.9.9 >/dev/null 2>&1 && exit 1
nft list table inet vm_count | grep 'counter packets 0 bytes 0'
nft delete table inet vm_count
echo 'PASS: zero WAN packets to guarded destinations during VPN outage'
ifup wg0
wait_until live
via "$claude" wg0 1019
ip route get 9.9.9.9 | grep 'dev wg0 table 1009'
echo 'PASS: automatic recovery after netifd ifup'
