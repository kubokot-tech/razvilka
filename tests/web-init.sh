#!/bin/sh
# Exercise the installed init script without starting a listener or signalling a host process.
set -eu
cd "$(dirname "$0")/.."
T=$(mktemp -d)
export T
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/opt/razvilka" "$T/opt/var/run" "$T/opt/sbin" "$T/proc/42"
sed -e "s|/opt/|$T/opt/|g" -e "s|/proc/|$T/proc/|g" \
    -e 's/kill "$pid"/rm "$T\/proc\/42\/comm"/' src/init/S81razvilka-web > "$T/init"
sed -e 's/@LAN_IP@/192.168.1.1/g' -e 's/@ALIAS_IP@/192.168.1.254/g' \
    -e 's/@WEB_PORT@/98/g' -e 's/@STUB_PORT@/8081/g' src/lighttpd.conf > "$T/opt/razvilka/lighttpd.conf"
cat > "$T/opt/razvilka/razvilka.sh" <<'ROUTER'
#!/bin/sh
echo "${LOCK_QUIET_BUSY:-0}" > "$T/alias-quiet"
[ -f "$T/alias-up" ]
ROUTER
cat > "$T/opt/sbin/lighttpd" <<'WEB'
#!/bin/sh
set -eu
[ -z "${LOCK_HELD:-}" ]
[ -z "${LOCK_QUIET_BUSY:-}" ]
if ( : >&9 ) 2>/dev/null; then exit 1; fi
echo "$2" >> "$T/starts"
if grep -q '^#ALIAS_BEGIN' "$2"; then
    [ -f "$T/alias-up" ] && [ ! -f "$T/port-busy" ] || exit 1
fi
grep -Fq '192.168.1.1:98' "$2" && grep -q 'auth.require' "$2" || exit 1
echo 42 > "$T/opt/var/run/razvilka-web.pid"
echo lighttpd > "$T/proc/42/comm"
printf '%s\000' lighttpd -f "$2" > "$T/proc/42/cmdline"
WEB
chmod +x "$T/init" "$T/opt/razvilka/razvilka.sh" "$T/opt/sbin/lighttpd"
LOCK_HELD=1 LOCK_QUIET_BUSY=1 "$T/init" start 9>"$T/lock"
"$T/init" status >/dev/null
grep -Fxq '1' "$T/alias-quiet"
grep -Fq 'razvilka-web-lan.conf' "$T/starts"
"$T/init" start
[ "$(wc -l < "$T/starts")" -eq 2 ]
touch "$T/alias-up"
"$T/init" start
[ "$(tail -1 "$T/starts")" = "$T/opt/razvilka/lighttpd.conf" ]
"$T/init" status >/dev/null
"$T/init" stop
# Failed promotion must leave LAN available through subsequent cron runs.
rm "$T/alias-up"
"$T/init" start
touch "$T/alias-up" "$T/port-busy"
"$T/init" start
[ "$(tail -1 "$T/starts")" = "$T/opt/var/run/razvilka-web-lan.conf" ]
before=$(wc -l < "$T/starts")
"$T/init" start
[ "$(wc -l < "$T/starts")" = "$before" ]
rm "$T/port-busy"
"$T/init" restart
[ "$(tail -1 "$T/starts")" = "$T/opt/razvilka/lighttpd.conf" ]
echo "Web init handles missing alias, restores the full listener and releases the inherited lock"
