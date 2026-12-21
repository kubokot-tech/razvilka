# shellcheck shell=sh
# Для OpenWrt достаточно отдельного порта панели. Не меняем адреса на мосту
# и не перехватываем HTTP при сбое VPN. Контакт отображается на /status.
alias_on() { :; }
alias_off() { :; }
make_stub() { :; }

neighbors() {
    # Список подключённых устройств ограничен выбранной LAN. Имя из dnsmasq
    # подставляем только при совпадении и адреса, и MAC, без записи на flash.
    ip -4 neigh show dev "$LAN_IF" 2>/dev/null | awk -v lan="$LAN_IP" '
        BEGIN {
            while ((getline < "/tmp/dhcp.leases") > 0) {
                if ($4 == "*") continue
                gsub(/[|[:cntrl:]]/, "", $4)
                name[$3,tolower($2)] = substr($4,1,80)
            }
            close("/tmp/dhcp.leases")
        }
        $1 != lan && $2 == "lladdr" && $3 ~ /^[[:xdigit:]:]+$/ && length($3)==17 && $NF != "FAILED" {
            print $1 "|" $3 "|" name[$1,tolower($3)] "|" $NF
            if (++count == 100) exit
        }
    '
}

# Проверяем адрес и при запуске, и при восстановлении из архива. Не даём
# старой конфигурации открыть панель на адресе другого интерфейса.
web_render() {
    valid_ipv4 "$LAN_IP" && [ "$LAN_IP" != 0.0.0.0 ] || return 1
    [ "$LAN_IF" != "$ISP_IF" ] || return 1
    case "$WEB_PORT" in ''|0*|*[!0-9]*) return 1 ;; esac
    [ "$WEB_PORT" -gt 0 ] && [ "$WEB_PORT" -le 65535 ] || return 1
    ip -4 addr show dev "$LAN_IF" | awk -v ip="$LAN_IP" '
        $1=="inet" {split($2,a,"/"); if (a[1]==ip) found=1}
        END {exit !found}
    ' || return 1
    sed -e "s/@LAN_IP@/$LAN_IP/g" -e "s/@WEB_PORT@/$WEB_PORT/g" "$1"
}

restore_prepare_web() (
    template=$DIR/lighttpd.conf.in
    current_lan=$LAN_IF
    DIR=$1/new
    load_router_config || exit 1
    [ "$LAN_IF" = "$current_lan" ] || exit 1
    [ -z "$ALIAS_IP$HOSTNAME_LAN" ] && [ "$CAPTIVE_STUB" = 0 ] || exit 1
    web_render "$template" > "$DIR/lighttpd.conf" || exit 1
    "${RZ_TEST_LIGHTTPD:-/usr/sbin/lighttpd}" -tt -f "$DIR/lighttpd.conf"
)

# procd вызывает эту команду и во время установки/restore под блокировкой.
# В неизменившейся сети повторных записей в /etc нет.
if [ "${1:-}" = web-config ]; then
    load_router_config || exit 1
    conf=$DIR/lighttpd.conf
    rendered=$(web_render "$conf.in") || exit 1
    if [ "$rendered" != "$(cat "$conf" 2>/dev/null)" ]; then
        tmp=$(mktemp "$DIR/.web.XXXXXX") || exit 1
        trap 'rm -f "$tmp"' EXIT
        printf '%s\n' "$rendered" > "$tmp" &&
            /usr/sbin/lighttpd -tt -f "$tmp" && mv -f "$tmp" "$conf" || exit 1
    fi
    exit 0
fi
