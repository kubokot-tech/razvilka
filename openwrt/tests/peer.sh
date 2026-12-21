# shellcheck shell=sh
# Temporary network fixture loaded by qemu.py in the guest only.
: "${client:?run via qemu.py}"
ip link set eth2 up
ip addr replace 172.31.0.2/24 dev eth2
ip link del peer0 2>/dev/null || :
ip link add peer0 type wireguard
wg set peer0 private-key /tmp/wgkey listen-port 51820 peer "$client" allowed-ips 10.77.0.2/32
ip addr add 10.77.0.1/24 dev peer0
ip link set peer0 up
for ip in 1.1.1.1 8.8.8.8 9.9.9.9 203.0.113.12; do ip addr replace "$ip/32" dev lo; done
/etc/init.d/firewall stop
nft add table ip lab
nft "add chain ip lab postrouting { type nat hook postrouting priority srcnat; }"
nft add rule ip lab postrouting oifname eth1 masquerade
