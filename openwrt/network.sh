# shellcheck shell=sh
# shellcheck disable=SC2034 # Эти настройки читает общее ядро маршрутизации.
# Платформенный слой OpenWrt. Статические значения из установщика нужны и
# до запуска netifd. После переподключения PPPoE l3_device может измениться.
load_router_config() {
    WAN_AUTO=0 LAN_AUTO=0 LAN_IP_AUTO=0
    load_static_config || return 1
    CAPTIVE_STUB=0
    if [ "$WAN_AUTO" = 1 ]; then
        wan_dev=$(ubus -t 2 call network.interface.wan status 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null)
        if openwrt_device "$wan_dev" && [ "$wan_dev" != "$VPN_IF" ] &&
            [ "$wan_dev" != "$VPN2_IF" ] && [ "$wan_dev" != "$LAN_IF" ]; then
            ISP_IF=$wan_dev
        fi
    fi
    if [ "$LAN_AUTO" = 1 ] || [ "$LAN_IP_AUTO" = 1 ]; then
        lan_status=$(ubus -t 2 call network.interface.lan status 2>/dev/null)
        if [ "$LAN_AUTO" = 1 ]; then
            lan_dev=$(jsonfilter -s "$lan_status" -e '@.l3_device' 2>/dev/null)
            if openwrt_device "$lan_dev" && [ "$lan_dev" != "$ISP_IF" ] &&
                [ "$lan_dev" != "$VPN_IF" ] && [ "$lan_dev" != "$VPN2_IF" ]; then LAN_IF=$lan_dev; fi
        fi
        if [ "$LAN_IP_AUTO" = 1 ]; then
            lan_addr=$(jsonfilter -s "$lan_status" -e '@["ipv4-address"][0].address' 2>/dev/null)
            if valid_ipv4 "$lan_addr" && [ "$lan_addr" != 0.0.0.0 ]; then LAN_IP=$lan_addr; fi
        fi
    fi
    return 0
}

openwrt_device() {
    case "$1" in ''|*[!a-zA-Z0-9_.-]*|[-.]*|lo) return 1 ;; esac
    [ "${#1}" -le 15 ]
}

# BusyBox grep -v -f с пустым файлом образцов отбрасывает весь список VPN.
# Сравнение по имени файла работает и при пустом списке прямых адресов.
openwrt_vpn_only() {
    awk 'FILENAME == ARGV[1] {direct[$0]=1; next} !($0 in direct)' \
        "$DIR/direct.resolved" "$DIR/vpn.resolved"
}

# На OpenWrt не перехватываем HTTP и не создаём ipset/iptables.
legacy_kill_off() { :; }
captive_on() { :; }
captive_off() { :; }

# Отдельная таблица переживает fw4 reload. Сравниваем весь вывод nft
# с результатом успешной установки на этом же ядре, включая имя LAN.
RUNTIME=/tmp/razvilka
IPV6_BLOCK_FILE=$DIR/ipv6_block
NFT_STATE=$RUNTIME/nft6

# netifd очищает ip rule при первом запуске. Пока WAN поднимается, закрываем
# внешнюю пересылку из LAN и защищённые DNS самого роутера отдельной таблицей.
# Вход в LuCI/SSH и исходящие пакеты к серверу WireGuard остаются доступны.
openwrt_arm() (
    openwrt_device "$LAN_IF" && openwrt_device "$VPN_IF" || exit 1
    protect_lan=
    if { scheme_running && [ "$(failmode)" != direct ]; } || ai_is_on || [ -s "$DEVICES_FILE" ]; then
        protect_lan="add rule inet razvilka_boot lan iifname \"$LAN_IF\" ip daddr != { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 224.0.0.0/4, 255.255.255.255 } counter drop"
    fi
    protect_dns=
    if dns_is_on; then
        protect_dns="add rule inet razvilka_boot router oifname != \"$VPN_IF\" ip daddr { 1.1.1.1, 9.9.9.9 } counter drop"
    fi
    if [ -n "$protect_lan$protect_dns" ] && [ ! -e "$RUNTIME/boot" ]; then
        nft -f - <<EOF || exit 1
create table inet razvilka_boot { comment "razvilka-boot-v1"; }
add chain inet razvilka_boot lan { type filter hook forward priority -10; policy accept; }
add chain inet razvilka_boot router { type filter hook output priority -10; policy accept; }
$protect_lan
$protect_dns
EOF
        touch "$RUNTIME/boot" || exit 1
        log 'До проверки маршрутов действует временная защита при запуске'
    fi
    ipv6_block_on
)

openwrt_disarm() (
    [ -e "$RUNTIME/boot" ] || exit 0
    if table=$(nft -s list table inet razvilka_boot 2>/dev/null); then
        printf '%s\n' "$table" | awk 'NF && ++n==2 && $1=="comment" && $2=="\"razvilka-boot-v1\"" {own=1} END {exit !own}' || exit 1
        nft delete table inet razvilka_boot || exit 1
    else
        tables=$(nft list tables) || exit 1
        if printf '%s\n' "$tables" | grep -qx 'table inet razvilka_boot'; then exit 1; fi
    fi
    rm -f "$RUNTIME/boot"
    log 'Временная защита при запуске снята'
)

openwrt_ready() {
    if scheme_running && [ "$(failmode)" != direct ]; then
        rule_is_on && table_routes "$TABLE" | grep -q '^prohibit default' || return 1
    fi
    if dns_is_on; then dns_ok || return 1; fi
    if ai_is_on; then ai_ok || return 1; fi
    if [ -s "$DEVICES_FILE" ]; then devices_ok || return 1; fi
    if [ -e "$IPV6_BLOCK_FILE" ]; then ipv6_block_active || return 1; fi
    return 0
}

ipv6_table() {
    nft -s list table inet razvilka 2>/dev/null
}

ipv6_owned() {
    printf '%s\n' "$1" | awk 'NF && ++n==2 && $1=="comment" && $2=="\"razvilka-ipv6-v1\"" {own=1} END {exit !own}'
}

ipv6_block_active() (
    [ -s "$NFT_STATE" ] || exit 1
    rules=$(ipv6_table) && ipv6_owned "$rules" || exit 1
    [ "$(cat "$NFT_STATE")" = "$(printf '%s\n%s' "$LAN_IF" "$rules")" ]
)

# Удалять можно только нашу таблицу. Ошибку чтения nft не принимаем за
# отсутствие таблицы, чтобы при удалении не оставить активную блокировку.
ipv6_prepare() {
    delete_table=
    if current=$(ipv6_table); then
        ipv6_owned "$current" || { log 'IPv6: таблица inet razvilka занята чужими правилами'; return 1; }
        delete_table='delete table inet razvilka'
    else
        tables=$(nft list tables) || return 1
        if printf '%s\n' "$tables" | grep -qx 'table inet razvilka'; then return 1; fi
    fi
}

ipv6_block_on() (
    if [ ! -f "$IPV6_BLOCK_FILE" ]; then
        [ ! -e "$NFT_STATE" ] || ipv6_block_off
        exit $?
    fi
    openwrt_device "$LAN_IF" || { log 'IPv6: недопустимое имя интерфейса LAN'; exit 1; }
    ipv6_block_active && exit 0
    ipv6_prepare || exit 1
    # Одна транзакция. При ошибке парсера или ядра остаётся прежняя таблица.
    nft -f - <<EOF || { log 'IPv6: не удалось применить правила nftables'; exit 1; }
$delete_table
create table inet razvilka { comment "razvilka-ipv6-v1"; }
add chain inet razvilka forward_lan { type filter hook forward priority -5; policy accept; }
add rule inet razvilka forward_lan iifname "$LAN_IF" ip6 daddr != { fe80::/10, fc00::/7, ff00::/8 } meta l4proto != ipv6-icmp drop
EOF
    rules=$(ipv6_table) && ipv6_owned "$rules" || exit 1
    printf '%s\n' "$rules" | grep -F "iifname \"$LAN_IF\"" | grep -q ' drop$' || exit 1
    printf '%s\n%s\n' "$LAN_IF" "$rules" > "$NFT_STATE.new" && mv "$NFT_STATE.new" "$NFT_STATE"
)

ipv6_block_off() (
    ipv6_prepare || exit 1
    if [ -n "$delete_table" ]; then nft delete table inet razvilka || exit 1; fi
    rm -f "$NFT_STATE"
)

# Первая загрузка без WAN. Защита устройств должна появиться до первого
# публичного маршрута, даже когда в списке есть устройство «напрямую».
openwrt_guard_devices() (
    [ -s "$DEVICES_FILE" ] || exit 0
    devices_validate && priority_available "$DEV_PRIO" "$DEV_DIRECT_TABLE" || exit 1
    rm -f "$RUNTIME/devices.state"
    device_entries | while IFS='|' read -r ipn policy vpn name; do
        device_table=$(device_table_for "$policy" "$vpn") || exit 1
        if ! table_routes "$device_table" | grep -q '^prohibit default'; then
            device_repair_table "$device_table" '' || exit 1
        fi
        rule_ensure "$DEV_PRIO" "$device_table" "from $ipn" || exit 1
    done
)

openwrt_poll() {
    [ -f "$RUNTIME/active" ] || return 0
    poll_rc=0
    poll_wan=$(isp_nexthop)
    if scheme_running && { [ -z "$poll_wan" ] || ! ip link show "$VPN_IF" >/dev/null 2>&1; }; then
        # Удаление интерфейса — достоверный сигнал. Второй неудачный
        # ping нужен только при сбое связи на существующем интерфейсе.
        echo 1 > "$FAILS"
        if [ "$(failmode)" != direct ]; then kill_on || poll_rc=1; fi
        mark_tunnel 0
    fi
    if [ -z "$poll_wan" ]; then
        ipv6_block_on || poll_rc=1
        dns_apply || poll_rc=1
        if [ -s "$AI_RESOLVED" ]; then ai_apply || poll_rc=1; fi
        openwrt_guard_devices || poll_rc=1
    else
        watchdog || poll_rc=1
        if [ -e "$RUNTIME/boot" ]; then
            openwrt_ready && openwrt_disarm || poll_rc=1
        fi
    fi
    return "$poll_rc"
}

# Удаление и откат не должны менять запомненный выбор пользователя.
# Обычный stop намеренно сохраняет независимую защиту DNS, AI и устройств.
openwrt_cleanup() {
    cleanup_rc=0
    kill_off stop || cleanup_rc=1
    rule_off || cleanup_rc=1
    guard_off || cleanup_rc=1
    flush_table "$TABLE" || cleanup_rc=1
    force_off || cleanup_rc=1
    device_clear || cleanup_rc=1
    ai_off || cleanup_rc=1
    dns_off || cleanup_rc=1
    ipv6_block_off || cleanup_rc=1
    openwrt_disarm || cleanup_rc=1
    rm -f "$TEST_UNTIL" "$STATE" "$FORCE_STATE"
    return "$cleanup_rc"
}
