# shellcheck shell=sh
# Установщику выводим только диагностику неудачных шагов текущего запуска.
routing_step() {
    routing_step_name=$1
    shift
    if [ -z "${RZ_INSTALL_STEP_LOG:-}" ]; then "$@"; return $?; fi
    "$@" 2>"$RZ_INSTALL_STEP_LOG" && return 0
    routing_step_rc=$?
    printf '%s\n' "$routing_step_name" >&2
    cat "$RZ_INSTALL_STEP_LOG" >&2
    return "$routing_step_rc"
}

start_main() {
    start_rc=0
    mkdir -p "$DIR" "$LISTS" "$(dirname "$LOG")" || return 1
    rm -f "$DIR/.service-stopped"
    touch "$ENABLED" || return 1
    echo 0 > "$FAILS"
    legacy_kill_off
    routing_step 'не удалось добавить правила для локальных сетей' guard_on || return 1
    if [ "$(failmode)" != direct ] && ! rule_is_on; then
        routing_step 'не удалось включить kill switch' kill_on || return 1
    fi
    routing_step 'не удалось настроить блокировку IPv6' ipv6_block_on || start_rc=1
    [ -f "$DIR/stub/index.html" ] || routing_step 'не удалось создать страницу заглушки' make_stub || start_rc=1
    routing_step 'не удалось применить ручные списки' build_force || start_rc=1
    routing_step 'не удалось применить правила устройств' device_apply || start_rc=1
    routing_step 'не удалось обновить адреса AI-защиты' ai_refresh || start_rc=1
    routing_step 'не удалось применить AI-защиту' ai_apply || start_rc=1
    routing_step 'не удалось применить DNS-защиту' dns_apply || start_rc=1
    if tunnel_ok; then
        if [ -f "$KILL_FLAG" ]; then
            routing_step 'не удалось восстановить маршруты после kill switch' kill_off || return 1
        else
            routing_step 'не удалось собрать основную таблицу маршрутов' build || return 1
            routing_step 'не удалось включить правило основной таблицы' rule_on || return 1
        fi
        routing_step 'не удалось собрать исключения для kill switch' build_allow || start_rc=1
        [ "$start_rc" != 0 ] || log "включено"
    elif [ "$(failmode)" != direct ]; then
        routing_step 'не удалось включить kill switch' kill_on || return 1
    else
        routing_step 'не удалось выключить kill switch' kill_off direct || return 1
        routing_step 'не удалось отключить правило основной таблицы' rule_off || return 1
        [ "$start_rc" != 0 ] || log "включено, жду туннель (сторож достроит)"
    fi
    return "$start_rc"
}
apply_country_routes() {
    # При смене списка за одну секунду mtime может остаться тем же. Сторожу
    # также придётся перестроить основную таблицу, если сейчас VPN недоступен.
    rm -f "$STATE" "$DIR/devices.state" || return 1
    if scheme_running; then
        if [ -f "$KILL_FLAG" ]; then routing_step 'не удалось включить kill switch' kill_on || return 1
        elif tunnel_ok; then
            routing_step 'не удалось собрать основную таблицу маршрутов' build || return 1
            routing_step 'не удалось включить правило основной таблицы' rule_on || return 1
        elif [ "$(failmode)" != direct ]; then routing_step 'не удалось включить kill switch' kill_on || return 1
        else routing_step 'не удалось отключить правило основной таблицы' rule_off || return 1; fi
    fi
    routing_step 'не удалось применить правила устройств' device_apply || return 1
}

stop_main() {
    stop_rc=0
    [ "${1:-}" = service ] || rm -f "$ENABLED"
    rm -f "$TEST_UNTIL"
    kill_off stop || stop_rc=1
    legacy_kill_off
    rule_off || stop_rc=1
    guard_off || stop_rc=1
    flush_table "$TABLE" || stop_rc=1
    force_off || stop_rc=1
    ipv6_block_on || stop_rc=1
    device_apply || stop_rc=1
    ai_apply || stop_rc=1
    if [ "${1:-}" != cleanup ]; then dns_apply || stop_rc=1; fi
    log "основная схема выключена; политики устройств и AI-защита сохраняют своё состояние"
    return "$stop_rc"
}

case "$1" in
    status|status-kv|lookup|why|presets|doctor|neighbors|netfilter|'') ;;
    *) lock_acquire "$1" || exit $? ;;
esac
# Параметры могли измениться, пока команда панели ждала flock.
load_router_config || exit 1

case "$1" in
    neighbors)
        neighbors
        ;;
    backup)
        backup_settings
        ;;
    restore)
        restore_settings "$2"
        ;;
    ipv6-block)
        case "$2" in
            on) touch "$IPV6_BLOCK_FILE"; ipv6_block_on && log 'внешний IPv6 заблокирован' ;;
            off) rm -f "$IPV6_BLOCK_FILE"; ipv6_block_off && log 'внешний IPv6 разрешён' ;;
            *) echo "usage: $0 ipv6-block on|off"; exit 1 ;;
        esac
        ;;
    vpn-select)
        vpn_select "${2:-}" "${3:-}"
        ;;
    vpn-cache-migrate)
        migrate_vpn_cache "${2:-}"
        ;;
    dns-protect)
        case "$2" in
            on) rm -f "$DNS_DIRECT_FILE" && dns_apply && log 'Включена защита маршрутов роутера к 1.1.1.1 и 9.9.9.9' ;;
            off)
                if dns_is_on; then
                    touch "$DNS_DIRECT_FILE" || exit 1
                    dns_off || { rm -f "$DNS_DIRECT_FILE" && dns_apply; exit 1; }
                else
                    dns_off || exit 1
                fi
                log 'Выключена защита маршрутов роутера к 1.1.1.1 и 9.9.9.9' ;;
            *) echo "usage: $0 dns-protect on|off"; exit 1 ;;
        esac
        ;;
    dns-apply)
        dns_apply
        ;;
    dns-clear)
        dns_off
        ;;
    device-set)
        device_set "$2" "$3" "${4:-}" "${5:-}" "${6:-}"
        ;;
    device-del)
        device_del "$2"
        ;;
    device-apply)
        device_apply
        ;;
    device-clear-rules)
        device_clear
        ;;
    ai-on)
        mkdir -p "$DIR" "$LISTS" "$(dirname "$LOG")"; touch "$AI_ENABLED"
        ai_refresh
        if ai_apply; then flush_flows; log 'AI-защита включена: Claude Code и ChatGPT не пойдут напрямую'; else exit 1; fi
        ;;
    ai-off)
        rm -f "$AI_ENABLED"; ai_off || exit 1; flush_flows; log 'AI-защита выключена'
        ;;
    ai-refresh)
        ai_refresh || exit 1; ai_apply
        ;;
    ai-apply)
        ai_apply
        ;;
    service-start)
        rm -f "$DIR/.service-stopped"
        if [ -f "$ENABLED" ]; then start_main; else watchdog; fi
        ;;
    service-stop)
        touch "$DIR/.service-stopped" && stop_main service
        ;;
    start)
        start_main
        ;;
    stop)
        if [ "${2:-}" = cleanup ]; then stop_main cleanup; else stop_main; fi
        ;;
    update)
        countries_set "$DIRECT_COUNTRIES"
        ;;
    countries)
        countries_set "${2:-}"
        ;;
    lists)
        rc=0
        [ "${2:-}" = refresh ] && ASN_REFRESH=1
        if scheme_running; then build_force || rc=1
        elif device_entries | grep -Fq '|vpn-list|'; then refresh_vpn_list || rc=1; fi
        if tunnel_ok; then build_allow || rc=1; fi
        device_apply || rc=1
        ai_refresh || rc=1; ai_apply || rc=1
        [ "$rc" = 0 ]
        ;;
    why)
        why "$2"
        ;;
    lookup)
        lookup "$2" "${3:-}" "${4:-}"
        ;;
    alias-on)
        alias_on
        ;;
    alias-off)
        alias_off
        ;;
    presets)
        on=" $(presets_on | tr '\n' ' ') "
        presets | while IFS='|' read -r k n e; do case "$on" in *" $k "*) c=1 ;; *) c=0 ;; esac; echo "$k|$c|$n|$e"; done
        ;;
    allow)
        build_allow || exit 1; echo "разрешено при падении туннеля: $(wc -l < "$DIR/allow.resolved") адресов/подсетей"
        ;;
    watchdog)
        watchdog
        ;;
    mode)
        case "$2" in
            kill|soft|direct)
                echo "$2" > "$MODE_FILE"; log "режим при падении VPN: $2"; watchdog ;;
            *) echo "usage: $0 mode direct|soft|kill"; exit 1 ;;
        esac
        ;;
    killtest)
        if [ "$2" = off ]; then
            if ! scheme_running; then stop_main service || exit 1
            else rm -f "$TEST_UNTIL"; watchdog || exit 1; fi
            log "тест kill switch остановлен"
        else
            scheme_running || { log "для теста kill switch включите основную схему"; exit 1; }
            min=${2:-3}; case "$min" in ''|*[!0-9]*) min=3 ;; esac; [ "$min" -gt 30 ] && min=30
            echo $(( $(date +%s) + min * 60 )) > "$TEST_UNTIL"
            log "тест kill switch на $min мин"
            kill_on
        fi
        ;;
    stub)
        make_stub
        ;;
    netfilter)
        :   # хук netfilter.d больше не используется (см. блок kill switch)
        ;;
    vpn-restart)
        [ -z "${2:-}" ] || [ "$2" = "$VPN_IF" ] || { log "перезапуск отменён: основной VPN сменился на $VPN_IF"; exit 1; }
        [ -n "$VPN_RESTART" ] || { log "VPN_RESTART не задан в razvilka.conf"; exit 1; }
        log "перезапуск VPN: $VPN_IF"
        sh -c "$VPN_RESTART" </dev/null >/dev/null 2>&1 || exit 1; sleep 5; watchdog
        ;;
    doctor)
        doctor
        ;;
    status-kv)
        status_kv
        ;;
    status)
        status_kv
        tail -n 8 "$LOG" 2>/dev/null
        ;;
    *)
        echo "usage: $0 --version|start|stop|update|countries ru\|ru+by\|by|vpn-select primary\|secondary\|interface IF|dns-protect on\|off|lists [refresh]|ai-on|ai-off|ai-refresh|ai-apply|backup|restore FILE|neighbors|ipv6-block on\|off|device-set IP default\|direct\|vpn\|vpn-all\|vpn-list [primary\|secondary] [NAME]|device-del IP|device-apply|doctor|why IP|watchdog|mode direct|soft|kill|killtest N|off|stub|netfilter|vpn-restart|status"; exit 1
        ;;
esac
