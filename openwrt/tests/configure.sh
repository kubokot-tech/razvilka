# shellcheck shell=sh
# Temporary network fixture loaded by qemu.py in the guest only.
: "${server:?run via qemu.py}"
uci set network.peerlink=interface
uci set network.peerlink.device=eth2
uci set network.peerlink.proto=static
uci set network.peerlink.ipaddr=172.31.0.1/24
uci set network.wg0=interface
uci set network.wg0.proto=wireguard
uci set network.wg0.private_key="$(cat /tmp/wgkey)"
uci -q delete network.wg0.addresses || :
uci add_list network.wg0.addresses='10.77.0.2/32'
uci set network.rzpeer=wireguard_wg0
uci set network.rzpeer.public_key="$server"
uci set network.rzpeer.route_allowed_ips=0
uci set network.rzpeer.endpoint_host=172.31.0.2
uci set network.rzpeer.endpoint_port=51820
uci -q delete network.rzpeer.allowed_ips || :
uci add_list network.rzpeer.allowed_ips=0.0.0.0/0
uci set network.wg0.nohostroute=1
for i in wg0 peerlink; do uci -q del_list firewall.@zone[1].network=$i || :; uci add_list firewall.@zone[1].network=$i; done
uci commit network
uci commit firewall
