# shellcheck shell=sh
# ---------- fail-closed защита Claude Code / ChatGPT ----------

ai_is_on() { [ -f "$AI_ENABLED" ]; }
ai_domains() {
    cat <<'D'
api.openai.com
auth.openai.com
auth0.openai.com
chat.openai.com
ios.chat.openai.com
chatgpt.com
www.chatgpt.com
ws.chatgpt.com
ab.chatgpt.com
platform.openai.com
cdn.platform.openai.com
cdn.openaimerge.com
oaistatic.com
cdn.oaistatic.com
files.oaiusercontent.com
api.anthropic.com
claude.ai
www.claude.ai
claude.com
www.claude.com
platform.claude.com
sso.claude.com
mcp-proxy.anthropic.com
downloads.claude.ai
bridge.claudeusercontent.com
assets-proxy.anthropic.com
code.claude.com
D
}
ai_refresh() {
    ai_is_on || return 0
    now=$(date +%s)
    if [ ! -f "$AI_DNS_MAP" ]; then
        # Миграция со старого накопительного списка: даём адресам сутки на подтверждение.
        [ -f "$AI_RESOLVED" ] && awk -v now="$now" '{print "legacy|" $1 "|" now "|0"}' "$AI_RESOLVED" > "$AI_DNS_MAP" || : > "$AI_DNS_MAP"
    fi
    : > "$DIR/ai.failed.new"
    voice_ok=0
    for via in "--interface $VPN_IF" ""; do
        : > "$DIR/ai.voice.json"
        if curl -sf -m 20 $via "$AI_VOICE_URL" -o "$DIR/ai.voice.json" 2>/dev/null; then voice_ok=1; break; fi
    done
    if [ "$voice_ok" = 1 ] && [ -s "$DIR/ai.voice.json" ]; then
        grep -oE '"ipv4Prefix": ?"[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+"' "$DIR/ai.voice.json" | grep -oE '[0-9.]+/[0-9]+' | while read -r p; do
            valid_public_prefix "$p" && echo "${p%/32}"
        done | sort -u > "$DIR/ai.voice.new"
        [ -s "$DIR/ai.voice.new" ] && mv "$DIR/ai.voice.new" "$AI_VOICE_RESOLVED"
    fi
    rm -f "$DIR/ai.voice.json" "$DIR/ai.voice.new"
    for d in $(ai_domains); do
        resolve "$d" | while read -r ipn; do valid_public_ipv4 "$ipn" && echo "$ipn"; done | sort -u > "$DIR/ai.current"
        if [ ! -s "$DIR/ai.current" ]; then
            echo "$d" >> "$DIR/ai.failed.new"
            continue
        fi
        awk -F'|' -v d="$d" -v now="$now" -v ttl="$AI_DNS_TTL" -v maxmiss="$AI_DNS_MAX_MISSES" -v current="$DIR/ai.current" '
            BEGIN { while ((getline ipn < current) > 0) seen[ipn]=1 }
            $1 == d {
                if ($2 in seen) { print d "|" $2 "|" now "|0"; seen[$2]=0; next }
                miss=$4+1
                if (miss < maxmiss || now-$3 < ttl) print $1 "|" $2 "|" $3 "|" miss
                next
            }
            { print }
            END { for (ipn in seen) if (seen[ipn]) print d "|" ipn "|" now "|0" }
        ' "$AI_DNS_MAP" > "$DIR/ai.dns.new"
        mv "$DIR/ai.dns.new" "$AI_DNS_MAP"
    done
    if [ ! -s "$DIR/ai.failed.new" ]; then
        awk -F'|' -v now="$now" -v ttl="$AI_DNS_TTL" '$1 != "legacy" || now-$3 < ttl' "$AI_DNS_MAP" > "$DIR/ai.dns.new"
        mv "$DIR/ai.dns.new" "$AI_DNS_MAP"
    fi
    {
        echo '160.79.104.0/23 153.61.224.0/22' | tr ' ' '\n'
        [ -f "$AI_VOICE_RESOLVED" ] && cat "$AI_VOICE_RESOLVED"
        awk -F'|' '{print $2}' "$AI_DNS_MAP"
    } | sed 's|/32$||' | sort -u > "$DIR/ai.resolved.new"
    mv "$DIR/ai.resolved.new" "$AI_RESOLVED"
    mv "$DIR/ai.failed.new" "$AI_FAILED"
    date +%s > "$DIR/ai.refreshed"
}
ai_ok() (
    ai_is_on || return 1
    rule_status "$AI_PRIO" "$AI_TABLE" || return 1
    [ -s "$AI_RESOLVED" ] || return 1
    routes=$(table_routes "$AI_TABLE") || return 1
    printf '%s\n' "$routes" | awk -v mode="${1:-protected}" -v iface="$VPN_IF" '
        FILENAME == ARGV[1] {
            if (NF) { sub(/\/32$/, "", $1); required[$1]=1; count++ }
            next
        }
        NF {
            deny=($1 == "prohibit"); prefix=(deny ? $2 : $1); sub(/\/32$/, "", prefix)
            if (!(prefix in required)) next
            dev=""; metric=""
            for (i=2;i<NF;i++) {
                if ($i=="dev") dev=$(i+1)
                if ($i=="metric") metric=$(i+1)
            }
            if (deny && metric==100) blocked[prefix]=1
            else if (!deny && dev==iface && metric==10 && mode!="blocked") live[prefix]=1
            else invalid=1
        }
        END {
            if (!count || invalid) exit 1
            for (prefix in required)
                if (!(prefix in blocked) || (mode=="live" && !(prefix in live))) exit 1
        }
    ' "$AI_RESOLVED" -
)
ai_apply() {
    ai_is_on || return 0
    priority_available "$AI_PRIO" "$AI_TABLE" || return 1
    [ -s "$AI_RESOLVED" ] || ai_refresh
    [ -s "$AI_RESOLVED" ] || { log 'AI-защита: нет адресов для защиты'; return 1; }
    # Запреты устанавливаются до маршрутов туннеля и сохраняются при его удалении.
    awk '{print "route replace prohibit " $1 " metric 100 table '"$AI_TABLE"'"}' "$AI_RESOLVED" > "$DIR/ai.fallback.batch" || return 1
    cp "$DIR/ai.fallback.batch" "$DIR/ai.batch" || return 1
    ai_mode=blocked
    if ip link show "$VPN_IF" >/dev/null 2>&1; then
        ai_mode=live
        awk -v dev="$VPN_IF" -v t="$AI_TABLE" '{print "route replace " $1 " dev " dev " metric 10 table " t}' "$AI_RESOLVED" >> "$DIR/ai.batch" || return 1
    fi
    if ! reconcile_routes "$DIR/ai.batch" "$AI_TABLE" 'AI-защита: ошибка ip -batch; перехожу на prohibit' '10 100'; then
        # После частичного batch в таблице могут оставаться маршруты через прежний VPN.
        reconcile_routes "$DIR/ai.fallback.batch" "$AI_TABLE" 'AI-защита: не удалось оставить только prohibit' '10 100' || return 1
        ai_mode=blocked
    fi
    rule_ensure "$AI_PRIO" "$AI_TABLE" || { log 'AI-защита: не удалось добавить ip rule'; return 1; }
    flush_cache
    ai_ok "$ai_mode" || { log 'AI-защита: маршруты не прошли проверку'; return 1; }
    [ "${1:-}" != live ] || [ "$ai_mode" = live ]
}
ai_off() {
    rc=0
    rule_remove $AI_PRIO $AI_TABLE || rc=1
    flush_table "$AI_TABLE" || rc=1
    flush_cache
    return "$rc"
}

