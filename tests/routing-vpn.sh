# shellcheck shell=bash
# Вызывается из tests/routing.sh с моделью ядра и изолированной конфигурацией.
vpn_switch_uses_interface_identity() {
    set -e
    setup_router vpn-switch-identity
    printf '%s\n' 'VPN2_IF="nwg1"' 'VPN_RESTART="restart-primary"' > "$T/razvilka.conf"
    echo '198.51.100.1' > "$T/servers.last"
    echo '198.51.100.2' > "$T/servers.nwg1.last"
    touch "$T/enabled" "$T/vpn-present" "$T/vpn2-present"
    router start
    router status-kv >/dev/null
    [ -f "$T/servers.last" ]
    source_router vpn-cache-migrate nwg1
    [ "$RC" -ne 0 ]
    [ -f "$T/servers.last" ]
    source_router vpn-cache-migrate '../invalid'
    [ "$RC" -ne 0 ]
    [ -f "$T/servers.last" ]
    router vpn-select interface nwg1
    grep -Fxq '198.51.100.2 via 192.0.2.1 dev eth3' "$T/routes1022"
    refute grep -Fq '198.51.100.1 via ' "$T/routes1022"
    grep -Fxq 'VPN_RESTART=""' "$T/razvilka.conf"
    grep -Fxq 'VPN2_RESTART="restart-primary"' "$T/razvilka.conf"
    [ ! -e "$T/servers.last" ]
    grep -Fxq '198.51.100.1' "$T/servers.opkgtun0.last"
    cp "$T/razvilka.conf" "$T/after-swap"
    router vpn-select interface nwg1
    cmp "$T/after-swap" "$T/razvilka.conf"
    source_router vpn-select interface nwg9
    [ "$RC" -ne 0 ]
    cmp "$T/after-swap" "$T/razvilka.conf"
    router vpn-select secondary
    grep -Fxq '198.51.100.1 via 192.0.2.1 dev eth3' "$T/routes1022"
    grep -Fxq 'VPN_RESTART="restart-primary"' "$T/razvilka.conf"
    source_router vpn-restart nwg1
    [ "$RC" -ne 0 ]
    grep -Fq 'перезапуск отменён: основной VPN сменился на opkgtun0' "$T/razvilka.log"
}

vpn_switch_keeps_active_killtest() {
    set -e
    setup_router vpn-switch-killtest
    printf '%s\n' 'VPN2_IF="nwg1"' 'VPN2_SERVERS_EXTRA="198.51.100.2"' >> "$T/razvilka.conf"
    touch "$T/enabled" "$T/vpn-present" "$T/vpn2-present"
    router start
    router killtest 3
    router vpn-select interface nwg1
    router status-kv > "$T/status"
    grep -Fxq 'kill=1' "$T/status"
    grep -Fxq 'killtest=1' "$T/status"
    refute grep -q '^default dev ' "$T/routes1022"
    router killtest off
    grep -Fxq 'default dev nwg1 metric 10' "$T/routes1022"
}

vpn_switch_rejects_blocked_ai_routes() {
    set -e
    setup_router vpn-switch-ai-fallback
    printf '%s\n' 'VPN2_IF="nwg1"' 'VPN2_SERVERS_EXTRA="198.51.100.2"' >> "$T/razvilka.conf"
    touch "$T/enabled" "$T/vpn-present" "$T/vpn2-present"
    router start
    router ai-on
    echo '198.51.100.91 dev other metric 42' >> "$T/routes1019"
    cp "$T/razvilka.conf" "$T/before-swap"
    mock_batch() {
        if [ "${1##*/}" = ai.batch ] && grep -q ' dev nwg1 ' "$1"; then
            local first_new_route
            first_new_route=$(awk '/ dev nwg1 / {print NR; exit}' "$1")
            awk -v root="$T" -v fail_after="$first_new_route" -f "$ROOT/tests/mock-routes.awk" "$1"
            return 1
        fi
        awk -v root="$T" -f "$ROOT/tests/mock-routes.awk" "$1" || return 1
        if [ "${1##*/}" = ai.fallback.batch ]; then cp "$T/routes1019" "$T/fallback-routes"; fi
    }
    source_router vpn-select secondary
    [ "$RC" -ne 0 ]
    grep -Fxq 'prohibit 203.0.113.10 metric 100' "$T/fallback-routes"
    refute grep -q 'metric 10$' "$T/fallback-routes"
    grep -Fxq '198.51.100.91 dev other metric 42' "$T/fallback-routes"
    cmp "$T/before-swap" "$T/razvilka.conf"
    grep -Fxq '203.0.113.10 dev opkgtun0 metric 10' "$T/routes1019"
    grep -Fxq 'default dev opkgtun0 metric 10' "$T/routes1022"
}

vpn_cache_retry_preserves_offline_endpoints() {
    setup_router vpn-cache-retry
    : > "$T/razvilka.conf"
    echo '203.0.113.10' > "$T/servers.opkgtun0.last"
    printf '%s\n' 203.0.113.11 203.0.113.10 > "$T/servers.last"
    echo '198.51.100.12' > "$T/servers.nwg1.last"
    cp "$T/servers.last" "$T/old-legacy"
    cp "$T/servers.opkgtun0.last" "$T/old-primary"
    mv() {
        if [ "${3:-}" = "$T/servers.opkgtun0.last" ]; then return 1; fi
        command mv "$@"
    }
    export -f mv
    source_router vpn-cache-migrate opkgtun0
    [ "$RC" -ne 0 ]
    cmp "$T/old-legacy" "$T/servers.last"
    cmp "$T/old-primary" "$T/servers.opkgtun0.last"
    unset -f mv
    router vpn-cache-migrate opkgtun0
    router vpn-cache-migrate opkgtun0
    [ ! -e "$T/servers.last" ]
    # Туннель отключён. Оба адреса должны получить маршрут для переподключения.
    router start
    for ipn in 203.0.113.10 203.0.113.11; do
        grep -Fxq "$ipn via 192.0.2.1 dev eth3" "$T/routes1022"
    done
    refute grep -Fq '198.51.100.12' "$T/routes1022"
}

vpn_config_rename_failure_restores_routes() {
    setup_router vpn-config-rename
    printf '%s\n' 'VPN2_IF="nwg1"' 'VPN2_SERVERS_EXTRA="198.51.100.2"' >> "$T/razvilka.conf"
    touch "$T/vpn-present" "$T/vpn2-present"
    router start
    router ai-on
    cp "$T/razvilka.conf" "$T/old.conf"
    mv() {
        if [ "${3:-}" = "$T/razvilka.conf" ]; then
            cp "$T/routes1022" "$T/routes-at-rename"
            return 1
        fi
        command mv "$@"
    }
    export -f mv
    source_router vpn-select interface nwg1
    [ "$RC" -ne 0 ]
    grep -Fxq 'default dev nwg1 metric 10' "$T/routes-at-rename"
    cmp "$T/old.conf" "$T/razvilka.conf"
    grep -Fxq 'default dev opkgtun0 metric 10' "$T/routes1022"
    grep -Fxq '203.0.113.10 dev opkgtun0 metric 10' "$T/routes1019"
    [ "$(grep -c 'dev opkgtun0 proto 242 metric 10' "$T/routes1009")" -eq 2 ]
}

run_test 'interrupted cache migration can be retried with both VPN endpoints offline' vpn_cache_retry_preserves_offline_endpoints
run_test 'final VPN config rename failure restores the original routes' vpn_config_rename_failure_restores_routes
run_test 'VPN endpoints and restart commands follow the selected interface across swaps and retries' vpn_switch_uses_interface_identity
run_test 'switching VPN preserves the manual kill switch test' vpn_switch_keeps_active_killtest
run_test 'VPN switch rolls back and fail-closes AI routes on partial batch failure' vpn_switch_rejects_blocked_ai_routes
