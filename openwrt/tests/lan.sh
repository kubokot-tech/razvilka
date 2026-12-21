# shellcheck shell=sh
# Temporary network fixture loaded by qemu.py in the guest only.
set -eu
ip netns list |grep -q '^client' || ip netns add client
ip link add lanport type veth peer name tv
ip link set tv netns client
ip link set lanport master br-lan up
ip -n client link set lo up
ip -n client link set tv up
ip -n client addr add 192.168.1.111/24 dev tv
ip -n client route add default via 192.168.1.1
ip netns exec client ping -c1 -W1 192.168.1.1 || ip netns exec client ping -c1 -W2 192.168.1.1
touch /tmp/razvilka-qemu
