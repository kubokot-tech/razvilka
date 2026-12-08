# shellcheck shell=sh
# Два IPv4 резолверов самого роутера. Протокол помечает наши /32 внутри таблицы.
DNS_TABLE=1009
DNS_PRIO=30015
DNS_PROTO=242
DNS_UPSTREAMS="1.1.1.1 9.9.9.9"
DNS_DIRECT_FILE=$DIR/dns_direct
DNS_OWNER=$DIR/.dns-owned

dns_is_on() { [ ! -f "$DNS_DIRECT_FILE" ]; }

# Возвращает «адрес интерфейс» или «адрес prohibit». Неизвестную форму сохраняем
# как знак конфликта. ip-full может добавлять к корректной записи proto и scope.
dns_route_keys() {
    awk -v targets=" $DNS_UPSTREAMS " '
        NF {
            block=($1 == "prohibit"); addr=(block ? $2 : $1); sub(/\/32$/, "", addr)
            dev=""; metric=""; via=0
            for (i=1; i<NF; i++) {
                if ($i == "dev") dev=$(i+1)
                if ($i == "metric") metric=$(i+1)
                if ($i == "via" || $i == "nexthop") via=1
            }
            if (index(targets, " " addr " ") && !via && ((block && metric == 100) || (!block && dev != "" && metric == 10)))
                print addr, (block ? "prohibit" : dev)
            else print "conflict"
        }' | sort
}

dns_expected_keys() {
    for dns_ip in $DNS_UPSTREAMS; do
        echo "$dns_ip prohibit"
        [ -z "$1" ] || echo "$dns_ip $1"
    done | sort
}

# Оба приоритета и ссылки на таблицу проверяются до первой записи маршрутов.
dns_rules_ok() (
    count=0; prio=$DNS_PRIO
    for ipn in $DNS_UPSTREAMS; do
        if rule_status "$prio" "$DNS_TABLE" "to $ipn iif lo"; then
            [ "$1" != empty ] || exit 1
            count=$((count + 1))
        else
            [ "$?" = 1 ] && [ "$1" != active ] || exit 1
        fi
        prio=$((prio - 1))
    done
    # Ядро фильтрует по номеру таблицы, даже если iprule печатает имя из rt_tables.
    # Любая лишняя ссылка (включая чужой приоритет) исключает захват таблицы.
    rules=$(ip rule show) || exit 1
    selected=$(printf '%s\n' "$rules" | awk -v table="$DNS_TABLE" '$NF == table')
    [ "$(printf '%s\n' "$selected" | awk 'NF {n++} END {print n+0}')" = "$count" ]
)

# Первая тестовая сборка оставляла два ip-batch без proto. Принимаем таблицу
# только если обе команды, оба правила и все маршруты совпали с теми файлами.
dns_adopt_legacy() (
    [ -s "$DIR/dns.batch" ] && [ -s "$DIR/dns.fallback.batch" ] || exit 1
    guards=$(for ipn in $DNS_UPSTREAMS; do echo "route replace prohibit $ipn metric 100 table $DNS_TABLE"; done)
    [ "$(cat "$DIR/dns.fallback.batch")" = "$guards" ] || exit 1
    legacy_if=$(awk '$4=="dev"{print $5;exit}' "$DIR/dns.batch") || exit 1
    case "$legacy_if" in *[!A-Za-z0-9_.+-]*) exit 1 ;; esac
    legacy_batch=$(for ipn in $DNS_UPSTREAMS; do
        echo "route replace prohibit $ipn metric 100 table $DNS_TABLE"
        [ -z "$legacy_if" ] || echo "route replace $ipn dev $legacy_if metric 10 table $DNS_TABLE"
    done)
    [ "$(cat "$DIR/dns.batch")" = "$legacy_batch" ] || exit 1
    dns_rules_ok active || exit 1
    [ -n "$1" ] || exit 1
    boot=$(ip route show table "$DNS_TABLE" proto boot) && tagged=$(ip route show table "$DNS_TABLE" proto "$DNS_PROTO") || exit 1
    keys=$(printf '%s\n' "$1" | dns_route_keys)
    [ "$(printf '%s\n%s\n' "$boot" "$tagged" | dns_route_keys)" = "$keys" ] || exit 1
    # При исчезновении туннеля ядро уже могло снять обе записи через интерфейс.
    if [ "$keys" != "$(dns_expected_keys "$legacy_if")" ]; then
        [ "$keys" = "$(dns_expected_keys '')" ] || exit 1
        legacy_if=
    fi
    for ipn in $DNS_UPSTREAMS; do
        ip route replace prohibit "$ipn" proto "$DNS_PROTO" metric 100 table "$DNS_TABLE" || exit 1
        [ -z "$legacy_if" ] || ip route replace "$ipn" dev "$legacy_if" proto "$DNS_PROTO" metric 10 table "$DNS_TABLE" || exit 1
    done
    touch "$DNS_OWNER"
)

dns_claim() (
    rows=$(table_routes "$DNS_TABLE") || exit 1
    if [ ! -f "$DNS_OWNER" ]; then
        if [ -z "$rows" ]; then
            dns_rules_ok empty && touch "$DNS_OWNER" && exit 0
        else
            dns_adopt_legacy "$rows" && exit 0
        fi
    elif dns_rules_ok partial; then
        [ -n "$rows" ] || exit 0
        # Фильтр proto принимает число даже при именованном протоколе в rt_protos.
        ours=$(ip route show table "$DNS_TABLE" proto "$DNS_PROTO") || exit 1
        keys=$(printf '%s\n' "$rows" | dns_route_keys)
        if [ "$(printf '%s\n' "$ours" | dns_route_keys)" = "$keys" ] && ! printf '%s\n' "$keys" | grep -qx conflict; then exit 0; fi
    fi
    log "DNS-защита: таблица $DNS_TABLE или приоритеты 30014/30015 заняты чужими правилами или маршрутами"
    exit 1
)

dns_ok() (
    dns_is_on && [ -f "$DNS_OWNER" ] && dns_rules_ok active || exit 1
    rows=$(table_routes "$DNS_TABLE") && [ -n "$rows" ] || exit 1
    ours=$(ip route show table "$DNS_TABLE" proto "$DNS_PROTO") || exit 1
    iface=
    if ip link show "$VPN_IF" >/dev/null 2>&1; then iface=$VPN_IF; fi
    [ "${1:-}" != live ] || [ -n "$iface" ] || exit 1
    expected=$(dns_expected_keys "$iface")
    [ "$(printf '%s\n' "$rows" | dns_route_keys)" = "$expected" ] &&
        [ "$(printf '%s\n' "$ours" | dns_route_keys)" = "$expected" ]
)

# Удаляем только принадлежащие нам записи нужного типа. При сбое переключения
# рабочие /32 прежнего VPN снимаются сначала, а запреты всё время остаются в ядре.
dns_remove_routes() (
    rows=$(table_routes "$DNS_TABLE") || exit 1
    [ -n "$rows" ] || exit 0
    ours=$(ip route show table "$DNS_TABLE" proto "$DNS_PROTO") || exit 1
    printf '%s\n' "$ours" | dns_route_keys | while read -r ipn dev; do
        case "$dev" in
            '') continue ;;
            prohibit) [ "$1" = all ] || continue
                ip route del prohibit "$ipn" proto "$DNS_PROTO" metric 100 table "$DNS_TABLE" || exit 1 ;;
            *) ip route del "$ipn" dev "$dev" proto "$DNS_PROTO" metric 10 table "$DNS_TABLE" || exit 1 ;;
        esac
    done
)

dns_apply() (
    if ! dns_is_on; then dns_off; exit $?; fi
    dns_ok "${1:-}" && exit 0
    dns_claim || exit 1
    for ipn in $DNS_UPSTREAMS; do
        ip route replace prohibit "$ipn" proto "$DNS_PROTO" metric 100 table "$DNS_TABLE" || exit 1
    done
    dns_remove_routes live || exit 1
    prio=$DNS_PRIO
    for ipn in $DNS_UPSTREAMS; do
        rule_ensure "$prio" "$DNS_TABLE" "to $ipn iif lo" || exit 1
        prio=$((prio - 1))
    done
    if ! ip link show "$VPN_IF" >/dev/null 2>&1; then
        flush_cache && dns_ok "${1:-}"
        exit $?
    fi
    for ipn in $DNS_UPSTREAMS; do echo "route replace $ipn dev $VPN_IF proto $DNS_PROTO metric 10 table $DNS_TABLE"; done > "$DIR/dns.batch" || exit 1
    if batch_apply "$DIR/dns.batch" 'DNS-защита: не удалось направить запросы через VPN'; then
        flush_cache && dns_ok "${1:-}" && exit 0
    fi
    dns_remove_routes live && flush_cache || log 'DNS-защита: не удалось снять прежние маршруты через VPN'
    log 'DNS-защита: не удалось применить маршруты выбранного VPN'
    exit 1
)

dns_off() (
    if [ ! -f "$DNS_OWNER" ]; then
        # Без признаков предыдущей сборки таблица и правила нам не принадлежат.
        [ -f "$DIR/dns.fallback.batch" ] || exit 0
        rows=$(table_routes "$DNS_TABLE") || exit 1
        if ! dns_adopt_legacy "$rows"; then
            dns_rules_ok active || exit 0
            log "DNS-защита: не удалось подтвердить владельца таблицы $DNS_TABLE"
            exit 1
        fi
    fi
    prio=$DNS_PRIO
    for ipn in $DNS_UPSTREAMS; do
        rule_remove "$prio" "$DNS_TABLE" "to $ipn iif lo" || exit 1
        prio=$((prio - 1))
    done
    dns_remove_routes all && flush_cache && rm -f "$DNS_OWNER" "$DIR/dns.fallback.batch"
)
