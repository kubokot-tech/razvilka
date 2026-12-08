# shellcheck shell=bash
# Использует тот же изолированный CLI и модель FIB, что и tests/routing.sh.

dns_preserves_foreign_rules_and_routes() {
    set -e
    setup_router dns-conflicts
    touch "$T/vpn-present"
    echo '17000: from all lookup 1009' > "$T/rules"
    source_router dns-protect on
    [ "$RC" -ne 0 ]
    [ ! -s "$T/routes1009" ]
    [ ! -e "$T/.dns-owned" ]
    echo '30014: from all lookup 90' > "$T/rules"
    source_router dns-protect on
    [ "$RC" -ne 0 ]
    [ ! -s "$T/routes1009" ]
    : > "$T/rules"
    echo '203.0.113.0/24 via 192.0.2.253 dev eth3' > "$T/routes1009"
    source_router dns-protect on
    [ "$RC" -ne 0 ]
    source_router dns-protect off
    [ "$RC" -eq 0 ]
    [ ! -s "$T/rules" ]
    grep -Fxq '203.0.113.0/24 via 192.0.2.253 dev eth3' "$T/routes1009"

    : > "$T/routes1009"
    source_router dns-protect on
    [ "$RC" -eq 0 ]
    echo '17000: from all to 1.1.1.1 iif lo lookup 1009' >> "$T/rules"
    echo '203.0.113.0/24 via 192.0.2.253 dev eth3' >> "$T/routes1009"
    # Подменённую собственную /32 теперь обслуживает другой протокол.
    sed 's/^1\.1\.1\.1 dev opkgtun0 proto 242/1.1.1.1 dev wan0 proto static/' "$T/routes1009" > "$T/changed"
    mv "$T/changed" "$T/routes1009"
    cp "$T/routes1009" "$T/before"
    source_router dns-apply
    [ "$RC" -ne 0 ]
    cmp "$T/before" "$T/routes1009"
    source_router dns-protect off
    [ "$RC" -eq 0 ]
    source_router watchdog
    [ "$RC" -eq 0 ]
    grep -Fxq '17000: from all to 1.1.1.1 iif lo lookup 1009' "$T/rules"
    grep -Fxq '203.0.113.0/24 via 192.0.2.253 dev eth3' "$T/routes1009"
    grep -Fxq '1.1.1.1 dev wan0 proto static metric 10' "$T/routes1009"
    refute grep -q 'proto 242' "$T/routes1009"
    refute grep -Eq '^3001[45]:' "$T/rules"
}

dns_failed_switch_blocks_both_targets() {
    set -e
    setup_router dns-switch-failure
    touch "$T/vpn-present" "$T/vpn2-present"
    source_router dns-protect on
    [ "$RC" -eq 0 ]
    echo 'VPN_IF="nwg1"' >> "$T/razvilka.conf"
    echo dns.batch > "$T/fail-batch"
    echo 1 > "$T/fail-after"
    source_router dns-apply
    [ "$RC" -ne 0 ]
    refute grep -q ' dev ' "$T/routes1009"
    [ "$(grep -c '^prohibit .*proto 242 metric 100$' "$T/routes1009")" = 2 ]
    router status-kv > "$T/dns-status"
    grep -Fxq 'dns_active=0' "$T/dns-status"
    rm "$T/fail-batch"
    source_router dns-apply
    [ "$RC" -eq 0 ]
    [ "$(grep -c 'dev nwg1 proto 242 metric 10$' "$T/routes1009")" = 2 ]
    router status-kv > "$T/dns-status"
    grep -Fxq 'dns_active=1' "$T/dns-status"
}

dns_migrates_only_recognizable_legacy_routes() {
    set -e
    setup_router dns-migrate
    touch "$T/vpn-present"
    prio=30015
    for ipn in 1.1.1.1 9.9.9.9; do
        echo "$prio: from all to $ipn iif lo lookup 1009" >> "$T/rules"
        echo "prohibit $ipn metric 100" >> "$T/routes1009"
        echo "$ipn dev opkgtun0 scope link metric 10" >> "$T/routes1009"
        echo "route replace prohibit $ipn metric 100 table 1009" >> "$T/dns.batch"
        echo "route replace $ipn dev opkgtun0 metric 10 table 1009" >> "$T/dns.batch"
        prio=$((prio - 1))
    done
    cp "$T/routes1009" "$T/before"
    source_router dns-protect off
    [ "$RC" -eq 0 ]
    cmp "$T/before" "$T/routes1009"
    grep 'route replace prohibit' "$T/dns.batch" > "$T/dns.fallback.batch"
    source_router dns-protect on
    [ "$RC" -eq 0 ]
    [ -f "$T/.dns-owned" ]
    [ "$(grep -c 'proto 242' "$T/routes1009")" = 4 ]
    source_router dns-protect off
    [ "$RC" -eq 0 ]
    [ ! -s "$T/routes1009" ]
    [ ! -s "$T/rules" ]
}

dns_failed_install_rolls_back_kernel_rules() (
    set -e
    setup_router dns-install-rollback
    echo 'VPN_IF=nwg0' > "$T/razvilka.conf"
    touch "$T/vpn-present"
    echo direct > "$T/failmode"
    export RZ_INSTALL_STEP_LOG="$T/step.log"
    source_router start
    [ "$RC" -ne 0 ]
    grep -Fq -- '--vpn-server' "$T/cli.err"
    [ "$(grep -c '^3001[45]:' "$T/rules")" -eq 2 ]
    [ -s "$T/routes1009" ]
    echo '203.0.113.9 dev other metric 40' >> "$T/routes1009"
    # Выполняем обработчик отката установщика с настоящим CLI и той же моделью ядра.
    # Пустая копия в original означает первую установку: runtime будет удалён.
    SRC=$T/transaction; DIR=$T; NEW_RUNTIME=1; BIRD_TABLE=0; LEGACY_MIGRATION=0
    mkdir -p "$SRC/original"
    chmod +x "$T/razvilka.sh"
    printf '%s\n' "$T/razvilka.sh" > "$SRC/targets"
    c_warn() { :; }
    run_router() { router "$@"; }
    sed -n '/^rollback_install() {/,/^}/p' "$ROOT/setup.sh" | sed "s|/opt/|$T/opt/|g" > "$SRC/rollback.sh"
    . "$SRC/rollback.sh"
    rollback_install
    [ ! -e "$T/razvilka.sh" ]
    refute grep -Eq '^3001[45]:' "$T/rules"
    [ "$(cat "$T/routes1009")" = '203.0.113.9 dev other metric 40' ]
)

dns_failed_vpn_selection_restores_primary() {
    set -e
    setup_router dns-select-rollback
    printf '%s\n' 'VPN2_IF="nwg1"' 'VPN2_SERVERS_EXTRA="198.51.100.2"' >> "$T/razvilka.conf"
    touch "$T/vpn-present" "$T/vpn2-present"
    router start
    cp "$T/razvilka.conf" "$T/before"
    mock_batch() {
        local count=0
        if [ "${1##*/}" = dns.batch ] && grep -Fq 'dev nwg1 ' "$1"; then count=1; fi
        awk -v root="$T" -v fail_after="$count" -f "$ROOT/tests/mock-routes.awk" "$1"
    }
    source_router vpn-select interface nwg1
    [ "$RC" -ne 0 ]
    cmp "$T/before" "$T/razvilka.conf"
    grep -Fxq 'default dev opkgtun0 metric 10' "$T/routes1022"
    [ "$(grep -c 'dev opkgtun0 proto 242 metric 10' "$T/routes1009")" -eq 2 ]
    refute grep -q nwg1 "$T/routes1009"
}

dns_busybox_rule_listing() {
    set -e
    setup_router dns-busybox-rules
    touch "$T/vpn-present"
    RZ_TEST_BUSYBOX_IP_RULE=1; export RZ_TEST_BUSYBOX_IP_RULE
    source_router dns-protect on
    [ "$RC" -eq 0 ]
    source_router dns-protect off
    [ "$RC" -eq 0 ]
}

run_test 'BusyBox ip rule show needs no table argument' dns_busybox_rule_listing
run_test 'failed installation without a VPN endpoint releases only its own DNS routes' dns_failed_install_rolls_back_kernel_rules
run_test 'VPN selection rolls back on a partial DNS route update' dns_failed_vpn_selection_restores_primary
run_test 'DNS protection preserves foreign policy rules and routes' dns_preserves_foreign_rules_and_routes
run_test 'a partial DNS route switch removes every stale live route' dns_failed_switch_blocks_both_targets
run_test 'only recognizable legacy DNS state is adopted' dns_migrates_only_recognizable_legacy_routes
