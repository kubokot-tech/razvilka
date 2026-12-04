# shellcheck shell=sh

swap_vpn_config() (
    staged=$(mktemp "$DIR/.vpn-conf.XXXXXXXX") || exit 1
    trap 'rm -f "$staged"' EXIT
    cp -p "$DIR/razvilka.conf" "$staged" || exit 1
    # Сохраняем исходное shell-экранирование команд перезапуска.
    awk -v primary="$VPN_IF" -v secondary="$VPN2_IF" '
        BEGIN {
            count=split("IF SERVERS_EXTRA PROCESS RESTART", fields, " ")
            for (i=1;i<=count;i++) {
                values["VPN_" fields[i]]="\"\""; values["VPN2_" fields[i]]="\"\""
            }
            values["VPN_IF"]="\"" primary "\""; values["VPN2_IF"]="\"" secondary "\""
        }
        /^VPN2?_(IF|SERVERS_EXTRA|PROCESS|RESTART)=/ {
            pos=index($0,"="); values[substr($0,1,pos-1)]=substr($0,pos+1); next
        }
        {print}
        END {
            for (i=1;i<=count;i++) {
                p="VPN_" fields[i]; s="VPN2_" fields[i]
                print p "=" values[s]; print s "=" values[p]
            }
        }
    ' "$DIR/razvilka.conf" > "$staged" && mv -f "$staged" "$DIR/razvilka.conf"
)

apply_vpn_roles() {
    # При откате пробуем восстановить каждую независимую таблицу даже при ошибке соседней.
    vpn_roles_rc=0
    ai_apply "${1:-}" || vpn_roles_rc=1
    dns_apply "${1:-}" || vpn_roles_rc=1
    device_apply || vpn_roles_rc=1
    if scheme_running; then
        build_force || vpn_roles_rc=1
        if killtest_active; then
            kill_on || vpn_roles_rc=1
        elif tunnel_ok; then
            if [ -f "$KILL_FLAG" ]; then
                kill_off live || vpn_roles_rc=1
            else
                build && rule_on || vpn_roles_rc=1
            fi
        elif [ "${1:-}" = live ]; then
            vpn_roles_rc=1
        elif [ "$(failmode)" != direct ]; then
            kill_on || vpn_roles_rc=1
        else
            rule_off || vpn_roles_rc=1
        fi
    fi
    return "$vpn_roles_rc"
}

vpn_select() (
    case "$1" in
        primary) exit 0 ;;
        secondary) [ -n "$VPN2_IF" ] || { echo 'дополнительный VPN не настроен' >&2; exit 1; } ;;
        interface)
            [ -n "${2:-}" ] || exit 1
            [ "$2" != "$VPN_IF" ] || exit 0
            [ "$2" = "$VPN2_IF" ] || { echo 'интерфейс больше не настроен как VPN' >&2; exit 1; } ;;
        *) echo "usage: $0 vpn-select primary|secondary|interface IF" >&2; exit 1 ;;
    esac
    if ! tunnel_ok "$VPN2_IF"; then
        log "не удалось переключить основной VPN: $VPN2_IF не отвечает"
        exit 1
    fi
    migrate_vpn_cache "$VPN_IF" || exit 1
    if (
        prev=$VPN_IF; VPN_IF=$VPN2_IF; VPN2_IF=$prev
        prev=$VPN_SERVERS_EXTRA; VPN_SERVERS_EXTRA=$VPN2_SERVERS_EXTRA; VPN2_SERVERS_EXTRA=$prev
        prev=$VPN_PROCESS; VPN_PROCESS=$VPN2_PROCESS; VPN2_PROCESS=$prev
        apply_vpn_roles live
    ) && swap_vpn_config; then
        flush_flows
        log "основной VPN: $VPN2_IF; дополнительный: $VPN_IF"
        exit 0
    fi
    if apply_vpn_roles; then
        flush_flows
        log 'переключение VPN отменено, прежние маршруты восстановлены'
    else
        log 'не удалось восстановить все маршруты после сбоя переключения VPN'
    fi
    exit 1
)
