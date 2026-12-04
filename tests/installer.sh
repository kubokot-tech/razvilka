#!/bin/bash
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
trap 'exit 1' HUP INT TERM
export T
router=$T/opt/razvilka
bin=$T/opt/bin
mkdir -p "$router" "$bin" "$T/opt/etc/init.d" "$T/opt/tmp" "$T/opt/sbin" "$T/opt/root" "$T/sys/class/net/tun0" "$T/sys/class/net/eth0" "$T/proc/net"
touch "$T/proc/net/route"
awk -v helper="$ROOT/src/lib/lock.sh" '/^@LOCK_HELPERS@$/ {while ((getline line < helper) > 0) print line; next} {print}' "$ROOT/setup.sh" |
sed -e "s|/opt|$T/opt|g" -e "s|/sys/|$T/sys/|g" -e "s|/proc/|$T/proc/|g" \
    -e 's|^@PAYLOAD@$|payload() { COPYFILE_DISABLE=1 tar czf - -C "$T/package" . \| base64; }|' > "$T/setup.sh"
cp -R "$ROOT/src" "$T/package"
sed "s|/opt/|$T/opt/|g" "$T/package/razvilka.sh" > "$T/cache-runtime.sh"
# Все команды, читающие или меняющие состояние роутера, работают только с этим каталогом.
for cmd in id ip ip6tables ping ndmc flock nslookup sleep; do
    printf '#!/bin/sh\nexit 0\n' > "$bin/$cmd"
done
printf '#!/bin/sh\necho 0\n' > "$bin/id"
printf '#!/bin/sh\nexit 1\n' > "$bin/ip6tables"
printf '#!/bin/sh\necho "tcp 0 0 192.168.1.1:98 0.0.0.0:* LISTEN"\n' > "$bin/netstat"
printf '#!/bin/sh\nexit 0\n' > "$T/opt/sbin/lighttpd"
sed -n 's/^PKGS="\(.*\)"/\1/p' "$ROOT/setup.sh" | tr ' ' '\n' > "$T/pkgs"
echo conntrack >> "$T/pkgs"
cat > "$bin/opkg" <<'STUB'
#!/bin/sh
case "$1" in
    list-installed) sed 's/$/ - mock/' "$T/pkgs" ;;
    *) echo "$*" >> "$T/opkg-writes"; exit 1 ;;
esac
STUB
chmod +x "$bin/"* "$T/opt/sbin/lighttpd"
cat > "$T/package/razvilka.sh" <<'STUB'
#!/bin/sh
new_runtime=1
d=$T/opt/razvilka
apply_dns() {
    [ "$new_runtime" = 1 ] || return 0
    if [ -f "$d/dns_direct" ]; then rm -f "$T/kernel-dns"; else echo protected > "$T/kernel-dns"; fi
}
case "$1" in
    start)
        apply_dns
        if [ "$new_runtime" = 1 ] && [ -f "$T/fail-start" ]; then
            [ -n "${RZ_INSTALL_STEP_LOG:-}" ] || exit 1
            [ -f "$T/kernel-dns" ] || exit 1
            echo 'RTNETLINK answers: Operation not supported' >&2
            exit 23
        fi
        touch "$d/enabled" ;;
    stop) rm -f "$d/enabled" ;;
    dns-clear)
        [ "$new_runtime" = 1 ] || exit 1
        rm -f "$T/kernel-dns" ;;
    dns-apply)
        apply_dns ;;
    vpn-cache-migrate) exec sh "$T/cache-runtime.sh" "$@" ;;
    status-kv) echo 'rule=1' ;;
    stub) grep -Eq '^[0-9]+ install$' "$d/.lockf" || exit 1; echo stub > "$d/stub/index.html" ;;
    update)
        if [ -f "$T/fail-update" ]; then echo 'ошибка при построении маршрутов' >&2; exit 1; fi
        echo '192.0.2.0/24' > "$d/ru.cidr" ;;
esac
exit 0
STUB
printf '#!/bin/sh\nexit 0\n' > "$T/package/init/S81razvilka-web"
printf '#!/bin/sh\necho unrelated >> "$T/bird-actions"\n' > "$T/opt/etc/init.d/S70bird"
chmod +x "$T/opt/etc/init.d/S70bird"
echo unrelated > "$T/opt/etc/bird.conf"
install_router() { sh "$T/setup.sh" install --yes --vpn-if tun0 --isp-if eth0 "$@"; }

mkdir -p "$T/sys/class/net/ppp0"
cat > "$T/proc/net/route" <<'ROUTES'
Iface Destination Gateway Flags RefCnt Use Metric Mask MTU Window IRTT
eth0 00000000 010200C0 0003 0 0 0 00000080 0 0 0
ppp0 00000000 00000000 0001 0 0 1000 00000000 0 0 0
ROUTES
sh "$T/setup.sh" install --yes --vpn-if tun0 --no-hostname --web-pass sample > "$T/install.out"
grep -Fq 'ppp0 (маршрут без шлюза)' "$T/install.out"
grep -Fxq 'ISP_IF="ppp0"' "$router/razvilka.conf"
grep -Fxq 'DIRECT_COUNTRIES="ru"' "$router/razvilka.conf"
[ -f "$router/ipv6_block" ]
[ -s "$router/lighttpd.conf.in" ]
[ -x "$router/www/log.sh" ]
[ ! -s "$router/.lockf" ]
cmp "$ROOT/src/lib/lock.sh" "$router/lock.sh"
cmp "$ROOT/src/lib/journal.awk" "$router/journal.awk"
cmp "$ROOT/src/www/journal.css" "$router/www/journal.css"
[ -f "$router/enabled" ]
grep -qx unrelated "$T/opt/etc/bird.conf"
[ -x "$T/opt/etc/init.d/S70bird" ]
[ ! -e "$T/bird-actions" ]
[ ! -e "$T/opkg-writes" ]
rm -f "$router/ipv6_block"
mkdir -p "$router/backups"
echo history > "$router/backups/previous.tar.gz"
echo 'eth0 00000000 010200C0 0003 0 0 10 00000000 0 0 0' >> "$T/proc/net/route"
echo 'DIRECT_COUNTRIES="ru+by"' >> "$router/razvilka.conf"
install_router > "$T/reinstall.out"
grep -Fq 'eth0 (шлюз 192.0.2.1)' "$T/reinstall.out"
grep -Fxq 'DIRECT_COUNTRIES="ru+by"' "$router/razvilka.conf"
[ "$(grep -c '^DIRECT_COUNTRIES=' "$router/razvilka.conf")" -eq 1 ]
[ ! -e "$router/ipv6_block" ]
grep -qx 'HOSTNAME_LAN=""' "$router/razvilka.conf"
grep -qx 'LAN_IF="br+"' "$router/razvilka.conf"
cp "$router/razvilka.conf" "$T/old.conf"
sed 's/^new_runtime=1$/new_runtime=0/' "$router/razvilka.sh" > "$T/old.sh"
cp "$T/old.sh" "$router/razvilka.sh"
rm "$T/kernel-dns"
echo 203.0.113.8 > "$router/servers.last"
touch "$T/fail-start"
echo 'старая ошибка VPN-сервера: повторите с --vpn-server' >> "$T/opt/var/log/razvilka.log"
if install_router --web-port 99 > "$T/failure.out" 2>&1; then echo 'Failed upgrade reported success' >&2; exit 1; fi
grep -Fq 'не удалось запустить маршрутизацию (start, код 23)' "$T/failure.out"
awk '/RTNETLINK answers: Operation not supported/{cause=NR} /установка прервана/{rollback=NR} END{exit !(cause && rollback>cause)}' "$T/failure.out"
if grep -Fq -- '--vpn-server' "$T/failure.out"; then exit 1; fi
cmp "$T/old.sh" "$router/razvilka.sh"
cmp "$T/old.conf" "$router/razvilka.conf"
# start нового runtime успел добавить DNS до ошибки, прежняя версия про DNS не знает.
[ ! -e "$T/kernel-dns" ]
grep -Fxq 203.0.113.8 "$router/servers.last"
grep -Fxq 203.0.113.8 "$router/servers.tun0.last"
# После отката старый клиент увидел новый endpoint, пока кэш интерфейса остался прежним.
printf '%s\n' 203.0.113.9 203.0.113.9 > "$router/servers.last"
[ ! -e "$router/dns_direct" ]
[ -f "$router/enabled" ]
[ ! -e "$router/ipv6_block" ]
grep -qx history "$router/backups/previous.tar.gz"
mv "$router/ru.cidr" "$T/saved.cidr"
touch "$T/fail-update"
if install_router > "$T/update.out" 2>&1; then exit 1; fi
grep -Fq 'ошибка при построении маршрутов' "$T/update.out"
grep -Fq '(update, код 1)' "$T/update.out"
rm "$T/fail-update"
mv "$T/saved.cidr" "$router/ru.cidr"
# Сбой до остановки старого сервиса тоже не должен менять файлы.
rm "$T/fail-start" "$T/package/www/backup.sh"
if install_router > "$T/missing.out" 2>&1; then echo 'Incomplete payload was accepted' >&2; exit 1; fi
cmp "$T/old.sh" "$router/razvilka.sh"
cmp "$T/old.conf" "$router/razvilka.conf"
[ -f "$router/enabled" ]
cp "$ROOT/src/www/backup.sh" "$T/package/www/backup.sh"
# Ошибка последнего переименования конфига после миграции кэша.
cat > "$bin/mv" <<'STUB'
#!/bin/sh
if [ "${2##*/}" = new.conf ] && [ "${3:-}" = "$T/opt/razvilka/razvilka.conf" ]; then exit 1; fi
exec /bin/mv "$@"
STUB
chmod +x "$bin/mv"
if install_router --web-port 99 > "$T/config-mv.out" 2>&1; then exit 1; fi
grep -Fq 'не удалось установить настройки' "$T/config-mv.out"
cmp "$T/old.conf" "$router/razvilka.conf"
cmp "$T/old.sh" "$router/razvilka.sh"
[ -f "$router/enabled" ]
grep -Fxq 203.0.113.9 "$router/servers.last"
rm "$bin/mv"
mkdir -p "$T/opt/Bird4Static/lists"
echo example.org > "$T/opt/Bird4Static/lists/user-vpn.list"
install_router --vpn-server 203.0.113.7 > "$T/bird-migration.out"
[ ! -e "$router/servers.last" ]
printf '%s\n' 203.0.113.8 203.0.113.9 > "$T/expected-servers"
cmp "$T/expected-servers" "$router/servers.tun0.last"
grep -Fxq 'VPN_SERVERS_EXTRA="203.0.113.7"' "$router/razvilka.conf"
grep -qx example.org "$router/lists/vpn.list"
[ ! -d "$T/opt/Bird4Static" ]
grep -qx unrelated "$T/opt/etc/bird.conf"
[ -x "$T/opt/etc/init.d/S70bird" ]
[ ! -e "$T/bird-actions" ]
[ ! -e "$T/opkg-writes" ]

# Обновление при выключенной схеме сразу применяет отдельную настройку DNS.
rm "$router/enabled" "$T/kernel-dns"
install_router > "$T/disabled-protected.out"
[ ! -f "$router/enabled" ]
[ ! -f "$router/dns_direct" ]
grep -Fxq protected "$T/kernel-dns"
touch "$router/dns_direct"
install_router > "$T/disabled-direct.out"
[ ! -f "$router/enabled" ]
[ -f "$router/dns_direct" ]
[ ! -f "$T/kernel-dns" ]

# Сохранённые команды следуют за интерфейсом при перестановке ролей и повторной установке.
assert_restart_roles() (
    . "$router/razvilka.conf"
    [ "$VPN_IF" = "$1" ] && [ "$VPN_RESTART" = "$2" ] &&
        [ "$VPN2_IF" = "$3" ] && [ "$VPN2_RESTART" = "$4" ]
)
mkdir -p "$T/sys/class/net/nwg1"
restart_tun='/opt/etc/init.d/S80vpn restart'
restart_nwg='/opt/etc/init.d/S90awg restart'
install_router --vpn2-if nwg1 --vpn-restart "$restart_tun" --vpn2-restart "$restart_nwg" > "$T/roles.out"
assert_restart_roles tun0 "$restart_tun" nwg1 "$restart_nwg"
sh "$T/setup.sh" install --yes --vpn-if nwg1 --vpn2-if tun0 > "$T/swap.out"
assert_restart_roles nwg1 "$restart_nwg" tun0 "$restart_tun"
sh "$T/setup.sh" install --yes > "$T/repeat-swap.out"
assert_restart_roles nwg1 "$restart_nwg" tun0 "$restart_tun"
touch "$router/enabled"
# Старая тестовая сборка не умеет снимать только свои DNS-маршруты.
# При удалении должен сработать обработчик из пакета, даже если его исходник имеет режим 644.
chmod 644 "$T/package/razvilka.sh"
cat > "$router/razvilka.sh" <<'LEGACY'
#!/bin/sh
case "$1" in
    dns-protect) exit 0 ;;
    stop) touch "$T/unsafe-legacy-stop"; exit 1 ;;
esac
LEGACY
echo protected > "$T/kernel-dns"
sh "$T/setup.sh" uninstall > "$T/uninstall.out"
[ ! -e "$T/unsafe-legacy-stop" ] && [ ! -e "$T/kernel-dns" ]
grep -q 'удалено; списки и настройки оставлены' "$T/uninstall.out"
grep -qx history "$router/backups/previous.tar.gz"
[ -f "$router/enabled" ]
[ ! -e "$router/razvilka.sh" ]
[ -f "$router/dns_direct" ]
sh "$T/setup.sh" uninstall --purge > "$T/purge.out"
[ ! -e "$router" ]
echo 'Installer upgrade, rollback, preservation and purge checks passed'
