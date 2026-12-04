# shellcheck shell=bash
# Загружается из routing.sh после определения run_test и сетевой фикстуры.
country_fixture_sources() {
    curl() {
        local out= url=
        while [ "$#" -gt 0 ]; do
            case "$1" in -o) out=$2; shift 2 ;; *) url=$1; shift ;; esac
        done
        case "$url" in
            *ru-aggregated.zone|*country/ru/*) cp "$T/source.ru" "$out" ;;
            *by-aggregated.zone|*country/by/*) cp "$T/source.by" "$out" ;;
            *) return 1 ;;
        esac
    }
    awk 'BEGIN {for (i=0;i<3005;i++) printf "81.%d.%d.0/24\n",int(i/256),i%256}' > "$T/source.ru"
    awk 'BEGIN {for (i=0;i<60;i++) print "93.84." i ".0/24"}' > "$T/source.by"
}

country_list_write_failure() {
    setup_router country-write-failure
    country_fixture_sources
    cp "$T/razvilka.conf" "$T/before.conf"
    cp "$T/ru.cidr" "$T/before.cidr"
    # Ошибка записи после частичного добавления второй страны.
    cat() {
        if [ "${1:-}" = "$T/country.clean" ] && grep -q '^93\.' "$1"; then head -1 "$1"; return 1; fi
        command cat "$@"
    }
    export -f cat
    source_router countries ru+by
    [ "$RC" != 0 ]
    cmp "$T/before.conf" "$T/razvilka.conf"
    cmp "$T/before.cidr" "$T/ru.cidr"
}

country_tables_follow_lists() {
    setup_router country-cache
    country_fixture_sources
    echo direct > "$T/failmode"
    touch "$T/vpn-present"
    echo '192.168.1.51|vpn|primary|PC' > "$T/devices.conf"
    # И старая, и новая версия списка видны кэшу устройств с одним mtime.
    date() {
        if [ "${1:-}" = -r ] && [ "${2:-}" = "$T/ru.cidr" ] && [ "${3:-}" = +%s ]; then echo 12345; else command date "$@"; fi
    }
    export -f date
    router start
    router countries by
    for table in 1022 1031; do
        grep -Fq '93.84.0.0/24 via' "$T/routes$table"
        refute grep -Fq '81.0.0.0/8 via' "$T/routes$table"
    done
    rm "$T/vpn-present"
    awk 'BEGIN {for (i=0;i<60;i++) print "93.85." i ".0/24"}' > "$T/source.by"
    router update
    refute grep -q '^30022:' "$T/rules"
    touch "$T/vpn-present"
    router watchdog
    for table in 1022 1031; do
        grep -Fq '93.85.0.0/24 via' "$T/routes$table"
        refute grep -Fq '93.84.0.0/24 via' "$T/routes$table"
    done
}

country_update_retry_and_rollback() {
    setup_router country-update-failure
    country_fixture_sources
    echo direct > "$T/failmode"
    touch "$T/vpn-present"
    router start
    cp "$T/ru.cidr" "$T/active.cidr"
    mock_batch() {
        if [ "${1##*/}" = batch ] && [ ! -f "$T/failed-once" ]; then
            touch "$T/failed-once"
            return 1
        fi
        awk -v root="$T" -f "$ROOT/tests/mock-routes.awk" "$1"
    }
    source_router update
    [ "$RC" != 0 ]
    cmp "$T/active.cidr" "$T/ru.cidr"
    grep -Fq '81.0.0.0/8 via' "$T/routes1022"
    refute grep -Fq '81.0.1.0/24 via' "$T/routes1022"

    # На новой установке можно повторить start с исправленными параметрами,
    # используя уже скачанный полный список для того же профиля.
    rm "$T/ru.cidr" "$T/failed-once"
    source_router update
    [ "$RC" != 0 ]
    grep -Fxq '81.0.1.0/24' "$T/ru.cidr"
    router start
    grep -Fq '81.0.1.0/24 via' "$T/routes1022"
}

country_by_captive() {
    setup_router country-by-captive
    country_fixture_sources
    echo 'CAPTIVE_STUB=1' >> "$T/razvilka.conf"
    iptables() {
        echo "$*" >> "$T/iptables.calls"
        case "$*" in *" -C "*) return 1 ;; esac
        return 0
    }
    router countries by
    router start
    grep -Fq -- '-j DNAT' "$T/iptables.calls"
    grep -Fq '93.84.0.0/24' "$T/ipset.restore"
}

country_config_rename_failure_restores_profile() {
    setup_router country-config-rename
    country_fixture_sources
    touch "$T/vpn-present"
    router start
    cp "$T/ru.cidr" "$T/old.cidr"
    cp "$T/razvilka.conf" "$T/old.conf"
    mv() {
        if [ "${3:-}" = "$T/razvilka.conf" ]; then
            cp "$T/routes1022" "$T/routes-at-rename"
            return 1
        fi
        command mv "$@"
    }
    export -f mv
    source_router countries by
    [ "$RC" -ne 0 ]
    grep -Fq '93.84.0.0/24 via' "$T/routes-at-rename"
    cmp "$T/old.cidr" "$T/ru.cidr"
    cmp "$T/old.conf" "$T/razvilka.conf"
    grep -Fq '81.0.0.0/8 via' "$T/routes1022"
    refute grep -Fq '93.84.0.0/24 via' "$T/routes1022"
}

run_test 'final country config rename failure restores the original list and routes' country_config_rename_failure_restores_profile
run_test 'partial disk write preserves the active country list' country_list_write_failure
run_test 'country changes refresh device routes and the main table after VPN recovery' country_tables_follow_lists
run_test 'daily update restores working country routes or caches the first verified list for a retry' country_update_retry_and_rollback
run_test 'a valid Belarus list enables the captive HTTP page' country_by_captive
